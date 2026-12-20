defmodule Glebe.ListenerTest do
  use ExUnit.Case, async: true

  alias Glebe.{Clock, Code, Listener, Runtime}

  @router """
  import "glebe/listener"
  import "glebe/clock"

  actor Router {
    slow = nil
    count = 0
    twice = nil

    on initialize(slow) {
      this.slow = slow
      return nil
    }

    on count() {
      return this.count
    }

    on twice() {
      return this.twice
    }

    on request(req, respond) {
      this.count += 1
      let path = req["path"]
      if path == "/echo" {
        let headers = {"x-method": req["method"], "x-query": req["query"], "content-type": "application/octet-stream"}
        return (200, headers, req["body"])
      }
      if path == "/headers" {
        return (200, [("x-a", "1"), ("x-a", "2")], Listener.header(req["headers"], "x-test") || "none")
      }
      if path == "/slow" {
        send(this.slow, (:later, respond), nil)
        return nil
      }
      if path == "/never" {
        return nil
      }
      if path == "/raise" {
        raise {"kind": "boom", "message": "the handler failed"}
      }
      if path == "/spin" {
        while true {}
      }
      if path == "/grow" {
        let xs = []
        while true {
          List.push(xs, [1, 2, 3, 4, 5, 6, 7, 8])
        }
      }
      if path == "/framing" {
        return (200, {"content-length": "3"}, "abc")
      }
      if path == "/status" {
        return (99, {}, "")
      }
      if path == "/twice" {
        Listener.respond(respond, 201, {}, "first")
        try {
          Listener.respond(respond, 202, {}, "second")
        } catch err {
          this.twice = err["kind"]
        }
        return (203, {}, "third")
      }
      if path == "/bad-respond" {
        try {
          Listener.respond(respond, 200, {"connection": "close"}, "")
        } catch err {
          return (200, {}, err["kind"])
        }
      }
      if path == "/serve-through-respond" {
        try {
          Listener.serve(respond, nil, {})
        } catch err {
          return (200, {}, err["kind"])
        }
      }
      if path == "/head" {
        return (200, {}, "twelve bytes")
      }
      if path == "/no-content" {
        return (204, {}, nil)
      }
      return (404, {"content-type": "text/plain"}, "not found: " + URL.decode(path))
    }
  }

  actor Slow {
    clock = nil

    on initialize(clock) {
      this.clock = clock
      return nil
    }

    on later(respond) {
      Clock.after(this.clock, 0.3, this, (:answer, respond), nil)
      return nil
    }

    on answer(respond) {
      Listener.respond(respond, 200, {}, "slow")
      return nil
    }
  }

  actor Server {
    on serve(listener, handler, options) {
      return Listener.serve(listener, handler, options)
    }

    on address(listener) {
      return Listener.address(listener)
    }
  }
  """

  setup context do
    test = self()
    {:ok, rt} = Runtime.start_link(on_error: fn event -> send(test, {:event, event}) end)
    {:ok, _} = Code.load(rt, %{"router" => @router})
    {:ok, clock} = Clock.start(rt)
    {:ok, slow, _} = Runtime.spawn_root(rt, "router.Slow")
    {:ok, nil} = Runtime.call(rt, slow, {:initialize, clock})

    limits = Map.get(context, :limits, [])
    {:ok, router, control} = Runtime.spawn_root(rt, "router.Router", limits: limits)
    {:ok, nil} = Runtime.call(rt, router, {:initialize, slow})

    opts = Map.get(context, :listener, [])
    {:ok, listener} = Listener.start(rt, opts)
    {:ok, server, _} = Runtime.spawn_root(rt, "router.Server")
    serve = Map.get(context, :serve, %{})
    {:ok, nil} = Runtime.call(rt, server, {:serve, listener, router, serve})
    {_ip, port} = Listener.address(listener)

    %{rt: rt, listener: listener, router: router, control: control, server: server, port: port}
  end

  # ---------------------------------------------------------------------
  # A client

  defp connect(c) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, c.port, [:binary, active: false])
    socket
  end

  defp request(method, path, headers \\ [], body \\ "") do
    fields = Enum.map(headers, fn {name, value} -> [name, ": ", value, "\r\n"] end)
    length = if body == "", do: [], else: ["content-length: ", "#{byte_size(body)}", "\r\n"]
    [method, " ", path, " HTTP/1.1\r\nhost: localhost\r\n", fields, length, "\r\n", body]
  end

  # Sends raw `data` on a new connection and returns the response.
  defp exchange(c, data) do
    socket = connect(c)
    :ok = :gen_tcp.send(socket, data)
    response = read_response(socket)
    :gen_tcp.close(socket)
    response
  end

  defp get(c, path, headers \\ []), do: exchange(c, request("GET", path, headers))

  # Returns `{status, headers, body}`, reading the body by its length.
  defp read_response(socket, method \\ "GET", buffer \\ "") do
    {head, rest} = read_head(socket, buffer)
    [status_line | lines] = String.split(head, "\r\n")
    ["HTTP/1.1", status | _] = String.split(status_line, " ", parts: 3)

    headers =
      Enum.map(lines, fn line ->
        [name, value] = String.split(line, ":", parts: 2)
        {String.downcase(name), String.trim(value)}
      end)

    length =
      case List.keyfind(headers, "content-length", 0) do
        {_, n} when method != "HEAD" -> String.to_integer(n)
        _ -> 0
      end

    body = read_exact(socket, rest, length)
    {String.to_integer(status), headers, body}
  end

  defp read_head(socket, buffer) do
    case :binary.split(buffer, "\r\n\r\n") do
      [head, rest] ->
        {head, rest}

      [_] ->
        {:ok, data} = :gen_tcp.recv(socket, 0, 5000)
        read_head(socket, buffer <> data)
    end
  end

  defp read_exact(_socket, buffer, n) when byte_size(buffer) >= n, do: binary_part(buffer, 0, n)

  defp read_exact(socket, buffer, n) do
    {:ok, data} = :gen_tcp.recv(socket, 0, 5000)
    read_exact(socket, buffer <> data, n)
  end

  defp header(headers, name), do: for({^name, v} <- headers, do: v)

  # ---------------------------------------------------------------------
  # Requests and responses

  test "a request reaches the handler with its body as bytes", c do
    body = <<0, 255, 1, 2>>
    {200, headers, ^body} = exchange(c, request("POST", "/echo?a=1&b=%20", [], body))
    assert header(headers, "x-method") == ["POST"]
    assert header(headers, "x-query") == ["a=1&b=%20"]
    assert header(headers, "content-length") == ["4"]
    assert [_date] = header(headers, "date")
  end

  test "headers arrive lowercase, and a response may repeat a header", c do
    {200, headers, "yes"} = get(c, "/headers", [{"X-Test", "yes"}])
    assert header(headers, "x-a") == ["1", "2"]
    assert {404, _, "not found: /a b"} = get(c, "/a%20b")
  end

  test "a connection carries one request after another", c do
    socket = connect(c)
    :ok = :gen_tcp.send(socket, request("GET", "/headers", [{"x-test", "one"}]))
    assert {200, _, "one"} = read_response(socket)
    :ok = :gen_tcp.send(socket, request("POST", "/echo", [], "two"))
    assert {200, _, "two"} = read_response(socket)
    :gen_tcp.close(socket)
  end

  test "a HEAD response has a length and no body, and a 204 neither", c do
    socket = connect(c)
    :ok = :gen_tcp.send(socket, request("HEAD", "/head"))
    assert {200, headers, ""} = read_response(socket, "HEAD")
    assert header(headers, "content-length") == ["12"]
    :ok = :gen_tcp.send(socket, request("GET", "/no-content"))
    assert {204, headers, ""} = read_response(socket)
    assert header(headers, "content-length") == []
    :gen_tcp.close(socket)
  end

  test "a chunked body is joined", c do
    data =
      "POST /echo HTTP/1.1\r\nhost: x\r\ntransfer-encoding: chunked\r\n\r\n" <>
        "3\r\nabc\r\n2;ext=1\r\nde\r\n0\r\ntrailer: t\r\n\r\n"

    assert {200, _, "abcde"} = exchange(c, data)
  end

  test "a client that expects 100-continue gets it before sending its body", c do
    socket = connect(c)
    head = "POST /echo HTTP/1.1\r\nhost: x\r\ncontent-length: 2\r\nexpect: 100-continue\r\n\r\n"
    :ok = :gen_tcp.send(socket, head)
    assert {:ok, "HTTP/1.1 100 Continue\r\n\r\n"} = :gen_tcp.recv(socket, 0, 5000)
    :ok = :gen_tcp.send(socket, "hi")
    assert {200, _, "hi"} = read_response(socket)
  end

  test "the first response counts, and a second raises request_ended", c do
    assert {201, _, "first"} = get(c, "/twice")
    assert {:ok, "request_ended"} = Runtime.call(c.rt, c.router, {:twice})
  end

  test "a malformed response raises type in the actor that responds", c do
    assert {200, _, "type"} = get(c, "/bad-respond")
  end

  test "a respond reference reaches only its request", c do
    assert {200, _, "no_handler"} = get(c, "/serve-through-respond")
  end

  test "a malformed returned response gets 500 and is reported", c do
    assert {500, _, _} = get(c, "/framing")
    assert_receive {:event, %{reason: :request_failed, error: %{"kind" => "type"}}}
    assert {500, _, _} = get(c, "/status")
  end

  # ---------------------------------------------------------------------
  # Concurrency and deadlines

  test "requests a handler passes on don't hold up the next", c do
    parent = self()

    for i <- 1..8 do
      spawn_link(fn -> send(parent, {:slow, i, get(c, "/slow"), now()}) end)
    end

    Process.sleep(50)
    started = now()
    assert {200, _, "fast"} = exchange(c, request("POST", "/echo", [], "fast"))
    fast = now()
    assert fast - started < 250

    for i <- 1..8 do
      assert_receive {:slow, ^i, {200, _, "slow"}, done}, 5000
      assert done > fast
      # The eight waited at the same time, not one after another.
      assert done - started < 1000
    end
  end

  @tag serve: %{"deadline" => 0.2}
  test "a request without a response in time gets 504", c do
    started = now()
    assert {504, _, _} = get(c, "/never")
    assert (now() - started) in 150..1500
    refute_receive {:event, _}
  end

  @tag serve: %{"deadline" => 0.2}
  test "a response after the deadline raises request_ended", c do
    assert {504, _, _} = get(c, "/slow")
    assert_receive {:event, %{error: %{"kind" => "request_ended"}, definition: "Slow"}}, 2000
  end

  test "a handler that raises gets 500, and the error is reported", c do
    assert {500, _, "the server failed to answer"} = get(c, "/raise")

    assert_receive {:event,
                    %{
                      reason: :request_failed,
                      error: %{"kind" => "boom"},
                      message: {:request, %{"method" => "GET", "path" => "/raise"}}
                    }}

    assert {500, _, _} = get(c, "/spin")
    assert_receive {:event, %{error: %{"kind" => "fuel"}}}
  end

  # ---------------------------------------------------------------------
  # Actor death

  test "a handler that has ended gets 503", c do
    {:ok, nil} = Runtime.call(c.rt, c.control, {:stop})
    assert {503, _, _} = get(c, "/echo")
  end

  @tag limits: [memory: 2_000_000, fuel: 100_000_000]
  test "a handler killed during a request gets 503, and so do later requests", c do
    assert {503, _, _} = get(c, "/grow")
    assert_receive {:event, %{error: %{"kind" => "memory"}}}
    assert {503, _, _} = get(c, "/echo")
  end

  test "no handler gets 503", c do
    {:ok, nil} = Runtime.call(c.rt, c.server, {:serve, c.listener, nil, %{}})
    assert {503, _, _} = get(c, "/echo")
  end

  # ---------------------------------------------------------------------
  # Limits

  @tag serve: %{"limit" => 10}
  test "a body over the limit gets 413 without reaching the handler", c do
    assert {200, _, "0123456789"} = exchange(c, request("POST", "/echo", [], "0123456789"))
    assert {413, headers, _} = exchange(c, request("POST", "/echo", [], "0123456789a"))
    assert header(headers, "connection") == ["close"]

    # A large body the listener never reads still lets the client read
    # the response.
    big = :binary.copy("x", 2_000_000)
    assert {413, _, _} = exchange(c, request("POST", "/echo", [], big))

    chunked =
      "POST /echo HTTP/1.1\r\nhost: x\r\ntransfer-encoding: chunked\r\n\r\n" <>
        "6\r\nabcdef\r\n6\r\nghijkl\r\n0\r\n\r\n"

    assert {413, _, _} = exchange(c, chunked)
    assert {:ok, 1} = Runtime.call(c.rt, c.router, {:count})
  end

  @tag serve: %{"limit" => 10}
  test "an over-limit body with 100-continue gets 413 at once", c do
    socket = connect(c)
    head = "POST /echo HTTP/1.1\r\nhost: x\r\ncontent-length: 50\r\nexpect: 100-continue\r\n\r\n"
    :ok = :gen_tcp.send(socket, head)
    assert {413, _, _} = read_response(socket)
  end

  @tag listener: [read_timeout: 0.2]
  test "a request that doesn't arrive in time gets 408", c do
    socket = connect(c)
    :ok = :gen_tcp.send(socket, "GET /echo HTTP/1.1\r\nhost: x\r\n")
    assert {408, _, _} = read_response(socket)

    socket = connect(c)
    :ok = :gen_tcp.send(socket, "POST /echo HTTP/1.1\r\nhost: x\r\ncontent-length: 5\r\n\r\nab")
    assert {408, _, _} = read_response(socket)
    assert {:ok, 0} = Runtime.call(c.rt, c.router, {:count})
  end

  @tag listener: [idle: 0.2]
  test "an idle connection closes without a response", c do
    socket = connect(c)
    assert {:error, :closed} = :gen_tcp.recv(socket, 0, 2000)
  end

  @tag listener: [max_connections: 2]
  test "connections past the limit get 503", c do
    a = connect(c)
    b = connect(c)
    Process.sleep(50)
    assert {503, _, _} = get(c, "/echo")
    :gen_tcp.close(a)
    :gen_tcp.close(b)
    Process.sleep(50)
    assert {404, _, _} = get(c, "/")
  end

  test "serve refuses options outside the host's maximums", c do
    for options <- [
          %{"limit" => 2_000_000},
          %{"deadline" => 0},
          %{"deadline" => 61},
          %{"port" => 1}
        ] do
      assert {:error, %{"kind" => "type"}} =
               Runtime.call(c.rt, c.server, {:serve, c.listener, c.router, options})
    end

    assert {:ok, {"127.0.0.1", port}} = Runtime.call(c.rt, c.server, {:address, c.listener})
    assert port == c.port
  end

  test "a new runtime can bind the port of one that just stopped" do
    {:ok, rt} = Runtime.start_link()
    {:ok, listener} = Listener.start(rt)
    {_, port} = Listener.address(listener)
    Runtime.stop(rt)

    {:ok, rt} = Runtime.start_link()
    assert {:ok, listener} = Listener.start(rt, port: port)
    assert {_, ^port} = Listener.address(listener)
  end

  test "the listener binds only the address the host gives" do
    {:ok, rt} = Runtime.start_link()
    {:ok, listener} = Listener.start(rt, port: 0)
    assert {{127, 0, 0, 1}, port} = Listener.address(listener)

    assert {:error, %{"kind" => "listen"}} = Listener.start(rt, port: port)
    assert {:error, %{"kind" => "type"}} = Listener.start(rt, ip: "0.0.0.0")
    assert {:error, %{"kind" => "type"}} = Listener.start(rt, ip: {1, 2, 3})
  end

  # ---------------------------------------------------------------------
  # Malformed requests

  test "malformed requests get 400 and never reach the handler", c do
    for data <- [
          "GARBAGE\r\n\r\n",
          "GET /echo HTTP/1.1\r\n\r\n",
          "GET /echo HTTP/1.1\r\nhost: a\r\nhost: b\r\n\r\n",
          "GET echo HTTP/1.1\r\nhost: x\r\n\r\n",
          "GET http://x/echo HTTP/1.1\r\nhost: x\r\n\r\n",
          "GET /echo HTTP/1.1\r\nhost: x\r\nbad header\r\n\r\n",
          "GET /echo HTTP/1.1\r\nhost: x\r\n folded\r\n\r\n",
          "GET /echo HTTP/1.1\r\nhost: x\r\nx: a\rb\r\n\r\n",
          "GET /echo HTTP/1.1\r\nhost: x\r\nx: \xff\r\n\r\n",
          "POST /echo HTTP/1.1\r\nhost: x\r\ncontent-length: 2\r\ncontent-length: 3\r\n\r\nab",
          "POST /echo HTTP/1.1\r\nhost: x\r\ncontent-length: -1\r\n\r\n",
          "POST /echo HTTP/1.1\r\nhost: x\r\ncontent-length: 2\r\ntransfer-encoding: chunked\r\n\r\n",
          "POST /echo HTTP/1.1\r\nhost: x\r\ntransfer-encoding: chunked\r\n\r\nzz\r\n",
          "POST /echo HTTP/1.1\r\nhost: x\r\ntransfer-encoding: chunked\r\n\r\n2\r\nabc\r\n0\r\n\r\n"
        ] do
      assert {400, headers, _} = exchange(c, data), "expected 400 for #{inspect(data)}"
      assert header(headers, "connection") == ["close"]
    end

    assert {:ok, 0} = Runtime.call(c.rt, c.router, {:count})
  end

  test "other refusals have their own status", c do
    assert {505, _, _} = exchange(c, "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n")
    assert {505, _, _} = exchange(c, "GET /echo HTTP/2.0\r\nhost: x\r\n\r\n")

    assert {501, _, _} =
             exchange(c, "POST /echo HTTP/1.1\r\nhost: x\r\ntransfer-encoding: gzip\r\n\r\n")

    assert {417, _, _} = exchange(c, "GET /echo HTTP/1.1\r\nhost: x\r\nexpect: other\r\n\r\n")

    long = "GET /echo HTTP/1.1\r\nhost: x\r\nx: " <> :binary.copy("a", 70_000) <> "\r\n\r\n"
    assert {431, _, _} = exchange(c, long)

    many = Enum.map_join(1..101, fn i -> "x#{i}: y\r\n" end)
    assert {431, _, _} = exchange(c, "GET /echo HTTP/1.1\r\nhost: x\r\n" <> many <> "\r\n")
    assert {:ok, 0} = Runtime.call(c.rt, c.router, {:count})
  end

  test "an HTTP/1.0 request needs no host and closes after its response", c do
    socket = connect(c)
    :ok = :gen_tcp.send(socket, "GET /headers HTTP/1.0\r\nx-test: old\r\n\r\n")
    assert {200, headers, "old"} = read_response(socket)
    assert header(headers, "connection") == ["close"]
    assert {:error, :closed} = :gen_tcp.recv(socket, 0, 2000)
  end

  defp now, do: System.monotonic_time(:millisecond)
end
