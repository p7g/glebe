defmodule Glebe.WebSocketTest do
  use ExUnit.Case, async: true

  alias Glebe.{Code, Runtime, Socket}
  alias Glebe.Test.WebSocketServer

  @owner """
  import "glebe/websocket"

  actor Owner {
    ws = nil
    events = []

    on open(net, random, url, opts) {
      this.ws = Websocket.open(net, random, url, this, opts)
      return nil
    }

    on try_open(net, random, url) {
      try {
        Websocket.open(net, random, url, this, {})
        return "ok"
      } catch err {
        return (err["kind"], Map.get(err, "reason"))
      }
    }

    on write(data) {
      return Websocket.write(this.ws, data)
    }

    on try_write(data) {
      try {
        Websocket.write(this.ws, data)
        return "ok"
      } catch err {
        return err["kind"]
      }
    }

    on ping(data) {
      return Websocket.ping(this.ws, data)
    }

    on close(code, reason) {
      return Websocket.close(this.ws, code, reason)
    }

    on ws_open(ws) {
      List.push(this.events, ("open", ws == this.ws))
    }

    on ws_message(ws, data) {
      List.push(this.events, ("message", data))
    }

    on ws_pong(ws, data) {
      List.push(this.events, ("pong", data))
    }

    on ws_closed(ws, code, reason) {
      List.push(this.events, ("closed", code, reason))
    }

    on events() {
      return this.events
    }
  }
  """

  setup do
    {:ok, rt} = Runtime.start_link(turns: self())
    {:ok, _} = Code.load(rt, %{"owner" => @owner})
    {:ok, net} = Socket.start(rt, addresses: ["127.0.0.0/8"])
    {:ok, random} = Glebe.Random.start(rt)
    {:ok, owner, _control} = Runtime.spawn_root(rt, "owner.Owner")
    %{rt: rt, net: net, random: random, owner: owner}
  end

  defp open(ctx, url, opts \\ %{}) do
    assert {:ok, nil} =
             Runtime.call(ctx.rt, ctx.owner, {:open, ctx.net, ctx.random, url, opts},
               timeout: 10_000
             )

    wait_for(ctx, &match?([{"open", true} | _], &1))
  end

  defp events(ctx) do
    {:ok, events} = Runtime.call(ctx.rt, ctx.owner, {:events})
    Enum.map(events, &normalize/1)
  end

  defp normalize(event) do
    event
    |> Tuple.to_list()
    |> Enum.map(fn
      %Glebe.Bytes{data: data} -> {:bytes, data}
      other -> other
    end)
    |> List.to_tuple()
  end

  # Polls the owner's events until `check` holds for them.
  defp wait_for(ctx, check, tries \\ 300) do
    events = events(ctx)

    cond do
      check.(events) ->
        events

      tries == 0 ->
        flunk("the owner's events never passed the check: #{inspect(events, limit: 20)}")

      true ->
        Process.sleep(10)
        wait_for(ctx, check, tries - 1)
    end
  end

  defp count(n), do: &(length(&1) >= n)

  test "the handshake sends a key and checks the server's accept", ctx do
    server = WebSocketServer.start()
    open(ctx, server.url <> "/chat?room=1", %{"headers" => %{"origin" => "http://example"}})

    assert_received {:ws_upgrade, headers}
    assert {"upgrade", "websocket"} in headers
    assert {"sec-websocket-version", "13"} in headers
    assert {"origin", "http://example"} in headers
    assert {"host", "127.0.0.1:#{server.port}"} in headers
    {_, key} = List.keyfind(headers, "sec-websocket-key", 0)
    assert byte_size(Base.decode64!(key)) == 16

    wrong = WebSocketServer.start(accept: :wrong)
    {:ok, other, _} = Runtime.spawn_root(ctx.rt, "owner.Owner")
    ctx = %{ctx | owner: other}

    assert {:ok, nil} =
             Runtime.call(ctx.rt, other, {:open, ctx.net, ctx.random, wrong.url, %{}})

    assert [{"closed", 1002, "the response's Sec-WebSocket-Accept is wrong"}] =
             wait_for(ctx, count(1))
  end

  test "text and binary messages go both ways, masked from the client", ctx do
    server = WebSocketServer.start()
    open(ctx, server.url)

    Runtime.call(ctx.rt, ctx.owner, {:write, "héllo"})
    Runtime.call(ctx.rt, ctx.owner, {:write, %Glebe.Bytes{data: <<0, 255, 1>>}})
    medium = :binary.copy("m", 300)
    Runtime.call(ctx.rt, ctx.owner, {:write, medium})

    assert_receive {:ws_frame, 1, "héllo", true}
    assert_receive {:ws_frame, 2, <<0, 255, 1>>, true}
    assert_receive {:ws_frame, 1, ^medium, true}

    assert [_, {"message", "héllo"}, {"message", {:bytes, <<0, 255, 1>>}}, {"message", ^medium}] =
             wait_for(ctx, count(4))
  end

  test "pings are answered both ways", ctx do
    server = WebSocketServer.start()
    open(ctx, server.url)

    Runtime.call(ctx.rt, ctx.owner, {:ping, "anyone?"})
    assert_receive {:ws_frame, 9, "anyone?", true}
    assert [_, {"pong", {:bytes, "anyone?"}}] = wait_for(ctx, count(2))

    Runtime.call(ctx.rt, ctx.owner, {:write, "ping me"})
    assert_receive {:ws_frame, 10, "are you there", true}
  end

  test "a fragmented message arrives whole, with a ping between its fragments", ctx do
    server = WebSocketServer.start()
    open(ctx, server.url)

    Runtime.call(ctx.rt, ctx.owner, {:write, "fragments"})
    assert_receive {:ws_frame, 10, "hi", true}
    assert [_, {"message", "fragmented"}] = wait_for(ctx, count(2))
  end

  test "the client starts the closing handshake", ctx do
    server = WebSocketServer.start()
    open(ctx, server.url)

    assert {:ok, nil} = Runtime.call(ctx.rt, ctx.owner, {:close, 1000, "done"})
    assert_receive {:ws_frame, 8, <<1000::16, "done">>, true}
    assert [_, {"closed", 1000, ""}] = wait_for(ctx, count(2))

    # The client has ended.
    assert {:ok, "stopped"} = Runtime.call(ctx.rt, ctx.owner, {:try_write, "late"})
  end

  test "the server starts the closing handshake", ctx do
    server = WebSocketServer.start()
    open(ctx, server.url)

    Runtime.call(ctx.rt, ctx.owner, {:write, "close me"})
    assert_receive {:ws_frame, 8, <<4000::16>>, true}
    assert [_, {"closed", 4000, "asked to"}] = wait_for(ctx, count(2))
  end

  test "a dropped connection and a masked server frame end the client", ctx do
    server = WebSocketServer.start()
    open(ctx, server.url)
    Runtime.call(ctx.rt, ctx.owner, {:write, "drop"})

    assert [_, {"closed", 1006, "the connection ended without a close frame"}] =
             wait_for(ctx, count(2))

    {:ok, other, _} = Runtime.spawn_root(ctx.rt, "owner.Owner")
    ctx = %{ctx | owner: other}
    open(ctx, server.url)
    Runtime.call(ctx.rt, other, {:write, "masked"})
    assert [_, {"closed", 1002, "the server masked a frame"}] = wait_for(ctx, count(2))
    assert_receive {:ws_frame, 8, <<1002::16, "the server masked a frame">>, true}
  end

  test "a message over max_message closes with 1009", ctx do
    server = WebSocketServer.start()
    open(ctx, server.url, %{"max_message" => 100})

    Runtime.call(ctx.rt, ctx.owner, {:write, :binary.copy("x", 101)})
    assert [_, {"closed", 1009, _}] = wait_for(ctx, count(2))
  end

  test "the address rules apply", ctx do
    {:ok, public} = Socket.start(ctx.rt)
    server = WebSocketServer.start()

    assert {:ok, {"socket", "forbidden"}} =
             Runtime.call(ctx.rt, ctx.owner, {:try_open, public, ctx.random, server.url})
  end

  test "a masked 64 KB frame goes to the server and back", ctx do
    server = WebSocketServer.start()
    open(ctx, server.url)
    flush_turns()

    payload = :crypto.strong_rand_bytes(65_536)
    {:ok, nil} = Runtime.call(ctx.rt, ctx.owner, {:write, %Glebe.Bytes{data: payload}})
    assert_receive {:ws_frame, 2, ^payload, true}, 5_000
    assert [_, {"message", {:bytes, ^payload}}] = wait_for(ctx, count(2))

    # The turns from the owner's write to its handling of the echo cost
    # about 26,000 fuel (bench/socket.exs measures them), most of it
    # masking and the per-byte price of the socket.
    turns = collect_turns([])
    handled = Enum.find_index(turns, &(&1.handler == "ws_message"))
    fuel = turns |> Enum.take(handled + 1) |> Enum.map(& &1.fuel) |> Enum.sum()
    assert fuel < 50_000
  end

  defp flush_turns do
    receive do
      {:glebe_turn, _} -> flush_turns()
    after
      0 -> :ok
    end
  end

  defp collect_turns(acc) do
    receive do
      {:glebe_turn, %{handler: handler} = report} when handler != "events" ->
        collect_turns([report | acc])

      {:glebe_turn, _} ->
        collect_turns(acc)
    after
      0 -> Enum.reverse(acc)
    end
  end
end
