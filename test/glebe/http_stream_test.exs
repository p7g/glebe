defmodule Glebe.HTTPStreamTest do
  use ExUnit.Case, async: true

  @moduletag :capture_log

  alias Glebe.{Actor, Code, Cost, HTTP, Runtime, Secrets}
  alias Glebe.Test.HTTPServer

  @loopback ["127.0.0.0/8"]
  @chunked "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n"

  # Records what a stream sends it, and asks for the next part only when
  # told to, or after each part when `auto` is set.
  @reader """
  import "glebe/http"

  actor Reader {
    stream = nil
    auto = false
    fail_on = nil
    events = []

    on open(http, req) {
      let status, headers, stream = Http.stream(http, req, this)
      this.stream = stream
      return status
    }

    on open_for(http, req, target) {
      return Http.stream(http, req, target)[2]
    }

    on open_and_fail(http, req) {
      Http.stream(http, req, this)
      raise {"kind": "mine", "message": "after opening"}
    }

    on open_narrowed(http, req) {
      return Http.stream(http, req, narrow(this, [:http_data]))
    }

    on only_request(http, req) {
      return Http.stream(narrow(http, [:request]), req, this)
    }

    on scoped(http, origin, req) {
      return Http.stream(Http.scope(http, origin), req, this)[0]
    }

    on auto(fail_on) {
      this.auto = true
      this.fail_on = fail_on
      Http.next(this.stream)
    }

    on next() { Http.next(this.stream) }
    on rest(limit) { return Http.rest(this.stream, limit) }
    on close() { return Http.close(this.stream) }
    on events() { return this.events }
    on end() { exit() }

    on http_data(stream, data) {
      List.push(this.events, ("data", data))
      if stream != this.stream {
        raise {"kind": "mine", "message": "another stream"}
      }
      if data == this.fail_on {
        raise {"kind": "mine", "message": "bad part"}
      }
      if this.fail_on == "fuel" {
        while true {}
      }
      if this.auto {
        Http.next(stream)
      }
    }

    on http_end(stream) {
      List.push(this.events, ("end", stream == this.stream))
    }

    on http_failed(stream, error) {
      List.push(this.events, ("failed", error["kind"], Map.get(error, "reason")))
    }
  }
  """

  setup do
    {:ok, rt} = Runtime.start_link()
    {:ok, _} = Code.load(rt, %{"reader" => @reader})
    {:ok, reader, _} = Runtime.spawn_root(rt, "reader.Reader")
    %{rt: rt, reader: reader}
  end

  defp start(rt, opts \\ []) do
    {:ok, http} = HTTP.start(rt, [addresses: @loopback] ++ opts)
    http
  end

  # Starts a server that hands its connection to the test: the test gets
  # `{:conn, pid}`, and `write/2` and `drop/1` act through that process.
  defp server(opts \\ []) do
    test = self()

    HTTPServer.start(
      fn _req, conn ->
        send(test, {:conn, self()})
        serve(conn, test)
      end,
      opts
    )
  end

  defp serve({_, socket} = conn, test) do
    receive do
      {:write, data} ->
        send(test, {:wrote, HTTPServer.write(conn, data)})
        serve(conn, test)

      {:watch, tag} ->
        result = elem(conn, 0).recv(socket, 0, 5_000)
        send(test, {tag, result})

      :drop ->
        :ok
    end
  end

  defp conn do
    assert_receive {:conn, pid}, 2_000
    pid
  end

  defp write(conn, data) do
    send(conn, {:write, data})
    assert_receive {:wrote, :ok}, 2_000
  end

  defp piece(data), do: Integer.to_string(byte_size(data), 16) <> "\r\n" <> data <> "\r\n"

  # Opens a stream on a new server, which answers with `head`, and returns
  # the server's side of the connection.
  defp open(rt, reader, http, req \\ %{}, head \\ @chunked) do
    server = server()
    req = Map.merge(%{"url" => server.url, "limit" => 1_000_000, "deadline" => 10}, req)
    task = Task.async(fn -> call(rt, reader, {:open, http, req}) end)
    conn = conn()
    write(conn, head)
    assert {:ok, 200} = Task.await(task)
    conn
  end

  defp call(rt, ref, msg), do: Runtime.call(rt, ref, msg, timeout: 15_000)

  defp events(rt, reader) do
    {:ok, events} = call(rt, reader, {:events})
    events
  end

  # Returns the reader's events once there are `n` of them.
  defp await(rt, reader, n, tries \\ 300) do
    events = events(rt, reader)

    cond do
      length(events) >= n -> events
      tries == 0 -> flunk("only #{inspect(events)}")
      true -> Process.sleep(10) && await(rt, reader, n, tries - 1)
    end
  end

  defp eventually(fun, tries \\ 300) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("never became true")
      true -> Process.sleep(10) && eventually(fun, tries - 1)
    end
  end

  # Waits until the server sees the client close the connection.
  defp assert_closed(conn) do
    send(conn, {:watch, :closed})
    assert_receive {:closed, {:error, _}}, 3_000
  end

  describe "parts" do
    test "arrive one per ask, before the response ends", %{rt: rt, reader: reader} do
      conn = open(rt, reader, start(rt))
      write(conn, piece("one"))
      Process.sleep(50)
      assert events(rt, reader) == []

      {:ok, _} = call(rt, reader, {:next})
      assert await(rt, reader, 1) == [{"data", "one"}]

      write(conn, piece("two"))
      Process.sleep(50)
      assert length(events(rt, reader)) == 1

      {:ok, _} = call(rt, reader, {:next})
      {:ok, _} = call(rt, reader, {:next})
      assert await(rt, reader, 2) == [{"data", "one"}, {"data", "two"}]

      write(conn, "0\r\n\r\n")
      assert await(rt, reader, 3) |> List.last() == {"end", true}
      assert {:error, %{"kind" => "stopped"}} = call(rt, reader, {:next})
      assert {:ok, nil} = call(rt, reader, {:close})
    end

    test "are paid for by the ask after them", %{rt: rt, reader: reader} do
      conn = open(rt, reader, start(rt))
      {:ok, _} = call(rt, reader, {:next})
      free = Actor.last_fuel(reader.pid)
      write(conn, piece(String.duplicate("x", 5000)))
      await(rt, reader, 1)
      {:ok, _} = call(rt, reader, {:next})
      assert Actor.last_fuel(reader.pid) - free == Cost.price("socket", 5000)
    end

    test "never cut a character", %{rt: rt, reader: reader} do
      conn = open(rt, reader, start(rt))
      {:ok, _} = call(rt, reader, {:auto, nil})
      <<a, b, c, d>> = "🦃"

      write(conn, piece("x" <> <<a>>))
      assert await(rt, reader, 1) == [{"data", "x"}]
      write(conn, piece(<<b, c>>))
      Process.sleep(50)
      assert length(events(rt, reader)) == 1
      write(conn, piece(<<d>> <> "y") <> "0\r\n\r\n")
      assert await(rt, reader, 3) == [{"data", "x"}, {"data", "🦃y"}, {"end", true}]
    end

    test "that aren't UTF-8 fail a text stream after the text before them", ctx do
      for {bytes, text} <- [{"ok" <> <<0xFF>> <> "no", "ok"}, {"ok" <> <<0xF0, 0x9F>>, "ok"}] do
        {:ok, reader, _} = Runtime.spawn_root(ctx.rt, "reader.Reader")
        conn = open(ctx.rt, reader, start(ctx.rt))
        write(conn, piece(bytes) <> "0\r\n\r\n")
        {:ok, _} = call(ctx.rt, reader, {:auto, nil})

        assert await(ctx.rt, reader, 2) == [{"data", text}, {"failed", "http", "not_text"}]
      end
    end

    test "are bytes when the request asks", %{rt: rt, reader: reader} do
      conn = open(rt, reader, start(rt), %{"bytes" => true})
      write(conn, piece(<<0xFF, 0>>) <> "0\r\n\r\n")
      {:ok, _} = call(rt, reader, {:auto, nil})
      assert [{"data", %Glebe.Bytes{data: <<0xFF, 0>>}}, {"end", true}] = await(rt, reader, 2)
    end

    test "arrive over TLS", %{rt: rt, reader: reader} do
      tls = HTTPServer.tls_config()

      server =
        HTTPServer.start(
          fn _req, conn ->
            HTTPServer.write(conn, @chunked <> piece("se"))
            Process.sleep(50)
            HTTPServer.write(conn, piece("cure"))
            HTTPServer.write(conn, "0\r\n\r\n")
          end,
          tls: tls.server,
          host: "localhost"
        )

      cut =
        HTTPServer.start(fn _req, conn -> HTTPServer.write(conn, @chunked <> piece("se")) end,
          tls: tls.server,
          host: "localhost"
        )

      http = start(rt, cacerts: tls.cacerts)
      {:ok, 200} = call(rt, reader, {:open, http, %{"url" => server.url, "limit" => 100}})
      # Let the server close while nobody reads.
      Process.sleep(100)
      {:ok, _} = call(rt, reader, {:auto, nil})
      eventually(fn -> List.last(events(rt, reader)) == {"end", true} end)

      assert Enum.map_join(events(rt, reader), fn {_, v} -> if is_binary(v), do: v, else: "" end) ==
               "secure"

      {:ok, reader, _} = Runtime.spawn_root(rt, "reader.Reader")
      {:ok, 200} = call(rt, reader, {:open, http, %{"url" => cut.url, "limit" => 100}})
      {:ok, _} = call(rt, reader, {:auto, nil})
      assert await(rt, reader, 2) == [{"data", "se"}, {"failed", "http", "truncated"}]
    end

    test "a slow reader holds the server back", %{rt: rt, reader: reader} do
      piece = String.duplicate("x", 100_000)
      total = 400 * byte_size(piece)
      sent = :counters.new(1, [])

      # Write in pieces, because Erlang queues one large write whole.
      server =
        HTTPServer.start(fn _req, conn ->
          HTTPServer.write(conn, "HTTP/1.1 200 OK\r\ncontent-length: #{total}\r\n\r\n")

          for _ <- 1..400 do
            if HTTPServer.write(conn, piece) == :ok, do: :counters.add(sent, 1, 1)
          end
        end)

      http = start(rt, max_body: total)
      req = %{"url" => server.url, "limit" => total, "stall" => 0.5, "deadline" => 20}
      {:ok, 200} = call(rt, reader, {:open, http, req})
      {:ok, _} = call(rt, reader, {:next})
      assert [{"data", first}] = await(rt, reader, 1)
      assert byte_size(first) <= 65_536

      # Wait past the stall limit: waiting for the reader isn't a stall.
      Process.sleep(1_000)
      before = :counters.get(sent, 1)
      assert before < 200
      Process.sleep(200)
      assert :counters.get(sent, 1) == before

      {:ok, _} = call(rt, reader, {:next})
      assert [_, {"data", _}] = await(rt, reader, 2)
      {:ok, nil} = call(rt, reader, {:close})
    end
  end

  describe "limits" do
    test "a body over its limit fails after the parts within it", %{rt: rt, reader: reader} do
      conn = open(rt, reader, start(rt), %{"limit" => 5})
      {:ok, _} = call(rt, reader, {:auto, nil})
      write(conn, piece("four"))
      await(rt, reader, 1)
      write(conn, piece("more"))
      assert await(rt, reader, 2) == [{"data", "four"}, {"failed", "http", "too_large"}]
      assert_closed(conn)
    end

    test "a declared length over the limit, and an unmarked end, raise", ctx do
      http = start(ctx.rt)

      for {head, reason} <- [{"content-length: 6\r\n", "too_large"}, {"", "unmarked_end"}] do
        server =
          HTTPServer.start(fn _req, conn ->
            HTTPServer.write(conn, "HTTP/1.1 200 OK\r\n#{head}\r\nsecret")
          end)

        assert {:error, %{"kind" => "http", "sent" => "bad_response", "reason" => ^reason}} =
                 call(ctx.rt, ctx.reader, {:open, http, %{"url" => server.url, "limit" => 5}})
      end
    end

    test "an unmarked end is accepted when the request allows it", %{rt: rt, reader: reader} do
      conn =
        open(rt, reader, start(rt), %{"allow_unmarked_end" => true}, "HTTP/1.1 200 OK\r\n\r\nhi")

      send(conn, :drop)
      {:ok, _} = call(rt, reader, {:auto, nil})
      assert await(rt, reader, 2) == [{"data", "hi"}, {"end", true}]
    end

    test "a body cut short fails", %{rt: rt, reader: reader} do
      conn = open(rt, reader, start(rt))
      write(conn, piece("part"))
      send(conn, :drop)
      {:ok, _} = call(rt, reader, {:auto, nil})
      assert await(rt, reader, 2) == [{"data", "part"}, {"failed", "http", "truncated"}]
    end

    test "the deadline ends a stream that keeps moving", %{rt: rt, reader: reader} do
      conn = open(rt, reader, start(rt), %{"deadline" => 0.6})
      {:ok, _} = call(rt, reader, {:auto, nil})

      for _ <- 1..3 do
        write(conn, piece("x"))
        Process.sleep(100)
      end

      eventually(fn -> List.last(events(rt, reader)) == {"failed", "http", "timeout"} end)
      assert_closed(conn)
    end

    test "the deadline covers the time the owner takes, and reports at the next ask", ctx do
      conn = open(ctx.rt, ctx.reader, start(ctx.rt), %{"deadline" => 0.5})
      write(conn, piece("a"))
      {:ok, _} = call(ctx.rt, ctx.reader, {:next})
      await(ctx.rt, ctx.reader, 1)
      write(conn, piece("undelivered"))
      assert_closed(conn)
      assert length(events(ctx.rt, ctx.reader)) == 1
      {:ok, _} = call(ctx.rt, ctx.reader, {:next})
      assert await(ctx.rt, ctx.reader, 2) == [{"data", "a"}, {"failed", "http", "timeout"}]
    end

    test "a silent server stalls", %{rt: rt, reader: reader} do
      conn = open(rt, reader, start(rt), %{"stall" => 0.3})
      {:ok, _} = call(rt, reader, {:auto, nil})

      # Each part starts the wait again.
      for _ <- 1..3 do
        Process.sleep(150)
        write(conn, piece("x"))
      end

      assert List.last(await(rt, reader, 4)) == {"failed", "http", "stall"}
      assert_closed(conn)
    end

    test "a stream nobody asks for closes", %{rt: rt, reader: reader} do
      conn = open(rt, reader, start(rt), %{"stall" => 0.3})

      writer =
        Task.async(fn ->
          for _ <- 1..8, do: Process.sleep(50) && send(conn, {:write, piece("x")})
        end)

      Task.await(writer)
      eventually(fn -> not is_nil(flush_error()) end)
      {:ok, _} = call(rt, reader, {:next})
      assert await(rt, reader, 1) == [{"failed", "http", "stall"}]
    end

    # Returns a failed write's result, or nil when none has arrived.
    defp flush_error do
      receive do
        {:wrote, {:error, _} = error} -> error
        {:wrote, :ok} -> flush_error()
      after
        0 -> nil
      end
    end

    test "an open stream counts as a request in flight", %{rt: rt, reader: reader} do
      http = start(rt, max_requests: 1)
      _conn = open(rt, reader, http)
      other = HTTPServer.start(fn _req, conn -> HTTPServer.respond(conn, 200, [], "ok") end)
      req = %{"url" => other.url, "limit" => 10}

      assert {:error, %{"reason" => "busy"}} = call(rt, http, {:request, req})
      assert {:error, %{"reason" => "busy"}} = call(rt, http, {:stream, req, reader})
      {:ok, nil} = call(rt, reader, {:close})
      eventually(fn -> match?({:ok, {200, _, "ok"}}, call(rt, http, {:request, req})) end)
    end
  end

  describe "rest" do
    test "returns what is left, whole", %{rt: rt, reader: reader} do
      conn = open(rt, reader, start(rt))
      write(conn, piece("one"))
      {:ok, _} = call(rt, reader, {:next})
      await(rt, reader, 1)

      task = Task.async(fn -> call(rt, reader, {:rest, 100}) end)
      write(conn, piece("two"))
      write(conn, piece("three") <> "0\r\n\r\n")
      assert Task.await(task) == {:ok, "twothree"}
      assert events(rt, reader) == [{"data", "one"}]
      assert {:error, %{"kind" => "stopped"}} = call(rt, reader, {:rest, 100})
    end

    test "has a limit of its own", %{rt: rt, reader: reader} do
      conn = open(rt, reader, start(rt))
      write(conn, piece("toolong"))
      assert {:error, %{"kind" => "http", "reason" => "too_large"}} = call(rt, reader, {:rest, 6})
      assert_closed(conn)

      {:ok, reader, _} = Runtime.spawn_root(rt, "reader.Reader")
      head = "HTTP/1.1 200 OK\r\ncontent-length: 7\r\n\r\n"
      conn = open(rt, reader, start(rt), %{}, head)
      # The declared length is enough to refuse it.
      assert {:error, %{"reason" => "too_large"}} = call(rt, reader, {:rest, 6})
      assert_closed(conn)
    end

    test "is the only one to take the body", %{rt: rt, reader: reader} do
      http = start(rt)
      server = server()
      req = %{"url" => server.url, "limit" => 100}
      task = Task.async(fn -> call(rt, reader, {:open_for, http, req, reader}) end)
      conn = conn()
      write(conn, @chunked)
      {:ok, stream} = Task.await(task)

      rest = Task.async(fn -> call(rt, stream, {:rest, 100}) end)
      Process.sleep(50)
      assert {:error, %{"reason" => "taken"}} = call(rt, stream, {:rest, 100})
      assert {:error, %{"reason" => "taken"}} = call(rt, stream, {:next})
      write(conn, piece("all") <> "0\r\n\r\n")
      assert Task.await(rest) == {:ok, "all"}
    end

    test "is refused while a part is on its way, and fails as a body does", ctx do
      conn = open(ctx.rt, ctx.reader, start(ctx.rt))
      {:ok, _} = call(ctx.rt, ctx.reader, {:next})
      assert {:error, %{"kind" => "type"}} = call(ctx.rt, ctx.reader, {:rest, 10})
      write(conn, piece("a"))
      await(ctx.rt, ctx.reader, 1)
      send(conn, :drop)
      assert {:error, %{"reason" => "truncated"}} = call(ctx.rt, ctx.reader, {:rest, 10})
    end
  end

  describe "ending" do
    test "close cancels the response", %{rt: rt, reader: reader} do
      conn = open(rt, reader, start(rt))
      {:ok, _} = call(rt, reader, {:next})
      assert {:ok, nil} = call(rt, reader, {:close})
      assert {:ok, nil} = call(rt, reader, {:close})
      assert_closed(conn)
      assert events(rt, reader) == []
    end

    test "the connection closes when the owner ends", %{rt: rt, reader: reader} do
      conn = open(rt, reader, start(rt))
      Runtime.call(rt, reader, {:end})
      assert_closed(conn)
    end

    test "a handler that fails closes the stream, and its actor hears of it", ctx do
      conn = open(ctx.rt, ctx.reader, start(ctx.rt))
      {:ok, _} = call(ctx.rt, ctx.reader, {:auto, "bad"})
      write(conn, piece("good"))
      await(ctx.rt, ctx.reader, 1)
      write(conn, piece("bad"))
      # The failed turn's own change is undone.
      assert await(ctx.rt, ctx.reader, 2) == [{"data", "good"}, {"failed", "mine", nil}]
      assert_closed(conn)
    end

    test "running out of fuel counts as failing", %{rt: rt, reader: reader} do
      conn = open(rt, reader, start(rt))
      {:ok, _} = call(rt, reader, {:auto, "fuel"})
      write(conn, piece("x"))
      assert await(rt, reader, 1) == [{"failed", "fuel", nil}]
      assert_closed(conn)
    end

    test "a stream whose opening turn failed closes on its own", %{rt: rt, reader: reader} do
      http = start(rt)
      server = server()
      req = %{"url" => server.url, "limit" => 10, "stall" => 0.3}
      task = Task.async(fn -> call(rt, reader, {:open_and_fail, http, req}) end)
      conn = conn()
      write(conn, @chunked)
      assert {:error, %{"kind" => "mine"}} = Task.await(task)
      assert_closed(conn)
    end
  end

  describe "a reference's limits" do
    test "a target must reach every message, and a stream must be called", ctx do
      http = start(ctx.rt)
      server = server()
      req = %{"url" => server.url, "limit" => 10}

      assert {:error, %{"kind" => "type"}} = call(ctx.rt, ctx.reader, {:open_narrowed, http, req})
      assert {:error, %{"kind" => "type"}} = call(ctx.rt, http, {:stream, req, "me"})
      Runtime.send(ctx.rt, http, {:stream, req, ctx.reader})
      refute_receive {:conn, _}, 100
    end

    test "narrowing to request refuses streams", %{rt: rt, reader: reader} do
      server = server()

      assert {:error, %{"kind" => "no_handler"}} =
               call(rt, reader, {:only_request, start(rt), %{"url" => server.url, "limit" => 1}})
    end

    test "scopes and the address policy hold, on redirects too", %{rt: rt, reader: reader} do
      http = start(rt)
      outside = HTTPServer.start(fn _req, conn -> HTTPServer.respond(conn, 200, [], "out") end)

      inside =
        HTTPServer.start(fn _req, conn ->
          HTTPServer.respond(conn, 302, [{"location", outside.url}], "")
        end)

      refused = fn url, sent ->
        req = %{"url" => url, "limit" => 10, "redirects" => 1}

        assert {:error, %{"kind" => "http", "reason" => "forbidden", "sent" => ^sent}} =
                 call(rt, reader, {:scoped, http, inside.origin, req})
      end

      refused.(outside.url, "not_sent")
      refused.(inside.url, "bad_response")
      outside_port = outside.port
      refute_received {:http_request, ^outside_port, _}

      {:ok, public} = HTTP.start(rt)

      assert {:error, %{"reason" => "forbidden"}} =
               call(rt, reader, {:open, public, %{"url" => outside.url, "limit" => 10}})
    end

    test "secrets and bound fields go only to their origin", %{rt: rt, reader: reader} do
      home = HTTPServer.start(fn _req, conn -> HTTPServer.respond(conn, 200, [], "ok") end)

      away =
        HTTPServer.start(fn _req, conn ->
          HTTPServer.respond(conn, 302, [{"location", home.url}], "")
        end)

      {:ok, secrets} =
        Secrets.start(rt,
          secrets: %{"key" => %{"value" => "sk-hidden", "origins" => [away.origin]}}
        )

      {:ok, key} = call(rt, secrets, {:get, "key"})
      http = start(rt, credentials: %{away.origin => %{"x-bound" => "b-hidden"}})
      req = %{"limit" => 10, "redirects" => 1, "headers" => %{"x-key" => key}}

      assert {:error, %{"reason" => "forbidden", "sent" => "not_sent"}} =
               call(rt, reader, {:open, http, Map.put(req, "url", home.url)})

      assert {:ok, 200} = call(rt, reader, {:open, http, Map.put(req, "url", away.url)})
      {away_port, home_port} = {away.port, home.port}
      assert_received {:http_request, ^away_port, first}
      assert HTTPServer.header(first, "x-key") == "sk-hidden"
      assert HTTPServer.header(first, "x-bound") == "b-hidden"
      assert_received {:http_request, ^home_port, second}
      assert HTTPServer.header(second, "x-key") == nil
      assert HTTPServer.header(second, "x-bound") == nil
    end

    test "a stream's state holds no credentials", %{rt: rt, reader: reader} do
      server = server()
      http = start(rt, credentials: %{server.origin => %{"x-bound" => "b-hidden"}})
      req = %{"url" => server.url, "limit" => 10}
      task = Task.async(fn -> call(rt, reader, {:open_for, http, req, reader}) end)
      write(conn(), @chunked)
      {:ok, stream} = Task.await(task)

      # Trace the state that the actor's loop passes its callback.
      :erlang.trace(stream.pid, true, [:call])
      :erlang.trace_pattern({HTTP.Stream, :handle_message, 3}, true, [])
      call(rt, stream, {:next})
      assert_receive {:trace, _, :call, {_, :handle_message, [_, _, state]}}, 1_000
      refute inspect(state, limit: :infinity, printable_limit: :infinity) =~ "hidden"
    end
  end
end
