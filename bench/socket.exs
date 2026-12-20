# Measures the socket native and the WebSocket client of glebe/websocket,
# over loopback:
#
#     heavy --budget 10m -- mix run bench/socket.exs
#
# "price" times writes of 1 byte and 1 MiB through a connection, over
# TCP and over TLS, from a host call to its reply. The difference per
# byte, divided by 10 ns, is what the price "socket" in Glebe.Cost should
# be, as for the built-ins (see Glebe.Cost).
#
# "websocket" sends a masked 64 KiB binary message to a local server that
# echoes it, and reports the fuel of every turn from the owner's write to
# its handling of the echo, and the wall time between the two.
#
# Each timing is the median of several runs after a warm-up run.

Code.require_file("../test/support/websocket_server.ex", __DIR__)

defmodule SocketBench do
  alias Glebe.{Code, Runtime, Socket}
  alias Glebe.Test.WebSocketServer

  @runs 9

  @owner """
  import "glebe/websocket"

  actor Owner {
    ws = nil

    on open(net, random, url) {
      this.ws = Websocket.open(net, random, url, this, {})
      return nil
    }

    on write(data) {
      return Websocket.write(this.ws, data)
    }

    on ws_open(ws) {}
    on ws_message(ws, data) {}
    on ws_pong(ws, data) {}
    on ws_closed(ws, code, reason) {}
    on socket_data(conn, bytes) {}
    on socket_closed(conn, reason) {}
  }
  """

  def median(values), do: values |> Enum.sort() |> Enum.at(div(length(values), 2))

  def time(fun) do
    fun.()
    median(for _ <- 1..@runs, do: elem(:timer.tc(fun), 0))
  end

  def price do
    for tls <- [false, true] do
      {:ok, rt} = Runtime.start_link()
      {:ok, _} = Code.load(rt, %{"owner" => @owner})
      {:ok, owner, _} = Runtime.spawn_root(rt, "owner.Owner")
      {port, cacerts} = drain_server(tls)

      {:ok, net} =
        Socket.start(rt,
          addresses: ["127.0.0.0/8"],
          cacerts: cacerts,
          resolver: fn
            _, :inet, _ -> {:ok, [{127, 0, 0, 1}]}
            _, _, _ -> {:error, :nxdomain}
          end
        )

      {:ok, conn} =
        Runtime.call(rt, net, {:connect, "localhost", port, owner, %{"tls" => tls}},
          timeout: 10_000
        )

      small = %Glebe.Bytes{data: "x"}
      big = %Glebe.Bytes{data: :crypto.strong_rand_bytes(1024 * 1024)}
      t1 = time(fn -> {:ok, nil} = Runtime.call(rt, conn, {:write, small}) end)
      t2 = time(fn -> {:ok, nil} = Runtime.call(rt, conn, {:write, big}) end)
      ns = (t2 - t1) * 1000 / (1024 * 1024 - 1)

      IO.puts(
        "#{if tls, do: "TLS", else: "TCP"} write: 1 byte #{t1} us, 1 MiB #{t2} us, " <>
          "#{Float.round(ns, 3)} ns/byte, price #{Float.round(ns / 10, 3)} fuel/byte"
      )

      GenServer.stop(rt)
    end
  end

  # Returns the port of a server on 127.0.0.1 that reads and drops
  # everything, and the CA certificates that trust it as "localhost".
  defp drain_server(tls) do
    san = {:Extension, {2, 5, 29, 17}, false, [{:dNSName, ~c"localhost"}]}
    key = {:namedCurve, :secp256r1}

    data =
      :public_key.pkix_test_data(%{
        server_chain: %{
          root: [key: key, digest: :sha256],
          intermediates: [],
          peer: [key: key, digest: :sha256, extensions: [san]]
        },
        client_chain: %{
          root: [key: key, digest: :sha256],
          intermediates: [],
          peer: [key: key, digest: :sha256]
        }
      })

    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listen)

    spawn(fn ->
      {:ok, socket} = :gen_tcp.accept(listen)

      if tls do
        {:ok, s} = :ssl.handshake(socket, [active: false] ++ data.server_config, 5_000)
        drain(:ssl, s)
      else
        drain(:gen_tcp, socket)
      end
    end)

    {port, data.client_config[:cacerts]}
  end

  defp drain(transport, socket) do
    case transport.recv(socket, 0) do
      {:ok, _} -> drain(transport, socket)
      _ -> :ok
    end
  end

  def websocket do
    {:ok, rt} = Runtime.start_link(turns: self())
    {:ok, _} = Code.load(rt, %{"owner" => @owner})
    {:ok, net} = Socket.start(rt, addresses: ["127.0.0.0/8"])
    {:ok, random} = Glebe.Random.start(rt)
    {:ok, owner, _} = Runtime.spawn_root(rt, "owner.Owner")
    server = WebSocketServer.start()
    {:ok, nil} = Runtime.call(rt, owner, {:open, net, random, server.url})
    await("ws_open")
    payload = %Glebe.Bytes{data: :crypto.strong_rand_bytes(65_536)}

    runs =
      for _ <- 0..@runs do
        flush()
        started = System.monotonic_time(:microsecond)
        {:ok, nil} = Runtime.call(rt, owner, {:write, payload})
        turns = await("ws_message")
        elapsed = System.monotonic_time(:microsecond) - started
        {elapsed, turns}
      end

    # Drop the warm-up run.
    [_ | runs] = runs
    {_, turns} = hd(runs)
    fuel = turns |> Enum.map(& &1.fuel) |> Enum.sum()

    IO.puts(
      "WebSocket 64 KiB masked round trip: #{fuel} fuel in #{length(turns)} turns " <>
        "(#{Enum.map_join(turns, ", ", &"#{&1.definition}.#{&1.handler} #{&1.fuel}")}), " <>
        "median #{median(Enum.map(runs, &elem(&1, 0)))} us"
    )

    GenServer.stop(rt)
  end

  # Returns the turns reported until one runs `handler`, inclusive.
  defp await(handler, acc \\ []) do
    receive do
      {:glebe_turn, %{handler: ^handler} = t} -> Enum.reverse([t | acc])
      {:glebe_turn, t} -> await(handler, [t | acc])
    after
      5_000 -> raise "no #{handler} turn"
    end
  end

  defp flush do
    receive do
      {:glebe_turn, _} -> flush()
    after
      0 -> :ok
    end
  end
end

case System.argv() do
  ["price"] -> SocketBench.price()
  ["websocket"] -> SocketBench.websocket()
  _ -> SocketBench.price() && SocketBench.websocket()
end
