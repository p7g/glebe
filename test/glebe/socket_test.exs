defmodule Glebe.SocketTest do
  use ExUnit.Case, async: true

  # The TLS tests make :ssl log refused handshakes.
  @moduletag :capture_log

  alias Glebe.{Actor, Code, Cost, Runtime, Socket}
  alias Glebe.Test.SocketServer

  # Every test server listens on 127.0.0.1, which only a policy naming
  # it reaches.
  @loopback ["127.0.0.0/8"]

  @client """
  import "glebe/socket"

  actor Client {
    conn = nil
    chunks = []
    closed = nil

    on open(net, host, port, opts) {
      this.conn = Socket.connect(net, host, port, this, opts)
      return nil
    }

    on try_open(net, host, port, opts) {
      try {
        Socket.connect(net, host, port, this, opts)
        return "ok"
      } catch err {
        return (err["kind"], Map.get(err, "reason"))
      }
    }

    on scope(net, host, port) {
      return Socket.scope(net, host, port)
    }

    on try_scope(net, host, port) {
      try {
        Socket.scope(net, host, port)
        return "ok"
      } catch err {
        return (err["kind"], Map.get(err, "reason"))
      }
    }

    on write(data) {
      return Socket.write(this.conn, data)
    }

    on try_write(data) {
      try {
        Socket.write(this.conn, data)
        return "ok"
      } catch err {
        return (err["kind"], Map.get(err, "reason"))
      }
    }

    on send_write(data) {
      send(this.conn, (:write, data), (:failed,))
    }

    on failed(err) {
      this.closed = err["kind"]
    }

    on next() {
      return Socket.next(this.conn)
    }

    on close() {
      return Socket.close(this.conn)
    }

    on socket_data(conn, bytes) {
      if conn == this.conn {
        List.push(this.chunks, bytes)
      }
    }

    on socket_closed(conn, reason) {
      this.closed = reason
    }

    on state() {
      return (this.chunks, this.closed)
    }

    on stop() {
      exit()
    }
  }
  """

  setup do
    {:ok, rt} = Runtime.start_link()
    {:ok, _} = Code.load(rt, %{"client" => @client})
    %{rt: rt}
  end

  defp start(rt, opts \\ []) do
    {:ok, net} = Socket.start(rt, opts)
    net
  end

  defp client(rt) do
    {:ok, client, _control} = Runtime.spawn_root(rt, "client.Client")
    client
  end

  defp try_open(rt, client, net, host, port, opts \\ %{}),
    do: Runtime.call(rt, client, {:try_open, net, host, port, opts}, timeout: 10_000)

  defp open!(rt, client, net, host, port, opts \\ %{}) do
    assert {:ok, nil} = Runtime.call(rt, client, {:open, net, host, port, opts}, timeout: 10_000)
  end

  defp state(rt, client) do
    {:ok, {chunks, closed}} = Runtime.call(rt, client, {:state})
    {Enum.map_join(chunks, & &1.data), Enum.map(chunks, &byte_size(&1.data)), closed}
  end

  # Polls the client until `check` holds for its state.
  defp eventually(rt, client, check, tries \\ 200) do
    state = state(rt, client)

    cond do
      check.(state) ->
        state

      tries == 0 ->
        flunk("the client's state never passed the check: #{inspect(state)}")

      true ->
        Process.sleep(10)
        eventually(rt, client, check, tries - 1)
    end
  end

  describe "addresses" do
    test "the default policy refuses loopback, private and link-local addresses", %{rt: rt} do
      server = SocketServer.start()
      net = start(rt)
      client = client(rt)

      for host <- [
            "127.0.0.1",
            "localhost",
            "10.1.2.3",
            "172.16.0.1",
            "192.168.1.1",
            "100.64.0.1",
            "169.254.169.254",
            "0.0.0.0",
            "::1",
            "[::1]",
            "fe80::1",
            "fd00::1",
            "::ffff:127.0.0.1",
            "64:ff9b::7f00:1"
          ] do
        assert {:ok, {"socket", "forbidden"}} == try_open(rt, client, net, host, server.port),
               "#{host} was not refused"
      end

      refute_received {:accepted, _}
    end

    test "a name that resolves to a private address is refused", %{rt: rt} do
      server = SocketServer.start()

      resolver = fn
        ~c"internal.example", :inet, _ -> {:ok, [{10, 0, 0, 5}]}
        ~c"metadata.example", :inet6, _ -> {:ok, [{0xFE80, 0, 0, 0, 0, 0, 0, 1}]}
        ~c"mixed.example", :inet, _ -> {:ok, [{10, 0, 0, 5}, {127, 0, 0, 1}]}
        ~c"loopback.example", :inet, _ -> {:ok, [{127, 0, 0, 1}]}
        _, _, _ -> {:error, :nxdomain}
      end

      public = start(rt, resolver: resolver)
      loopback = start(rt, resolver: resolver, addresses: @loopback)
      client = client(rt)

      for host <- ["internal.example", "metadata.example", "loopback.example", "mixed.example"] do
        assert {:ok, {"socket", "forbidden"}} == try_open(rt, client, public, host, server.port)
      end

      assert {:ok, {"socket", "resolve"}} ==
               try_open(rt, client, public, "nowhere.example", server.port)

      # Only the address the policy allows is tried.
      assert {:ok, {"socket", "forbidden"}} ==
               try_open(rt, client, loopback, "internal.example", server.port)

      assert {:ok, "ok"} == try_open(rt, client, loopback, "mixed.example", server.port)
      assert_receive {:accepted, _}
    end

    test "a policy that names loopback reaches the server", %{rt: rt} do
      server = SocketServer.start()
      net = start(rt, addresses: @loopback)
      client = client(rt)

      open!(rt, client, net, "127.0.0.1", server.port)
      peer = SocketServer.accepted()

      assert {:ok, nil} = Runtime.call(rt, client, {:write, "hello"})
      assert SocketServer.read(peer, 5) == "hello"

      SocketServer.write(peer, "world")
      assert {:ok, nil} = Runtime.call(rt, client, {:next})
      assert {"world", _, nil} = eventually(rt, client, &(elem(&1, 0) == "world"))
    end
  end

  describe "scopes" do
    test "a scoped reference reaches only its host and port, and can't widen", %{rt: rt} do
      server = SocketServer.start()
      other = SocketServer.start()
      net = start(rt, addresses: @loopback)
      client = client(rt)

      {:ok, host_only} = Runtime.call(rt, client, {:scope, net, "127.0.0.1", nil})
      {:ok, one_port} = Runtime.call(rt, client, {:scope, host_only, "127.0.0.1", server.port})

      assert {:ok, "ok"} == try_open(rt, client, host_only, "127.0.0.1", other.port)
      assert {:ok, "ok"} == try_open(rt, client, one_port, "127.0.0.1", server.port)

      assert {:ok, {"socket", "forbidden"}} ==
               try_open(rt, client, one_port, "127.0.0.1", other.port)

      assert {:ok, {"socket", "forbidden"}} ==
               try_open(rt, client, host_only, "localhost", server.port)

      # Scoping again within the scope works; widening doesn't.
      assert {:ok, "ok"} ==
               Runtime.call(rt, client, {:try_scope, one_port, "127.0.0.1", server.port})

      assert {:ok, {"socket", "forbidden"}} ==
               Runtime.call(rt, client, {:try_scope, one_port, "127.0.0.1", nil})

      assert {:ok, {"socket", "forbidden"}} ==
               Runtime.call(rt, client, {:try_scope, one_port, "127.0.0.1", other.port})

      assert {:ok, {"socket", "forbidden"}} ==
               Runtime.call(rt, client, {:try_scope, host_only, "127.0.0.2", nil})
    end

    test "a scope doesn't widen the address policy", %{rt: rt} do
      server = SocketServer.start()
      net = start(rt)
      client = client(rt)

      {:ok, scoped} = Runtime.call(rt, client, {:scope, net, "127.0.0.1", server.port})

      assert {:ok, {"socket", "forbidden"}} ==
               try_open(rt, client, scoped, "127.0.0.1", server.port)
    end
  end

  describe "TLS" do
    test "verifies the server's chain and name", %{rt: rt} do
      tls = tls_config()
      server = SocketServer.start(tls: tls.server)
      net = start(rt, addresses: @loopback, cacerts: tls.cacerts)
      client = client(rt)

      resolver = fn
        ~c"localhost", :inet, _ -> {:ok, [{127, 0, 0, 1}]}
        _, _, _ -> {:error, :nxdomain}
      end

      named = start(rt, addresses: @loopback, cacerts: tls.cacerts, resolver: resolver)
      open!(rt, client, named, "localhost", server.port, %{"tls" => true})
      peer = SocketServer.accepted()

      assert {:ok, nil} = Runtime.call(rt, client, {:write, "secret"})
      assert SocketServer.read(peer, 6) == "secret"
      SocketServer.write(peer, "reply")
      Runtime.call(rt, client, {:next})
      assert {"reply", _, nil} = eventually(rt, client, &(elem(&1, 0) == "reply"))

      # The certificate names localhost, not 127.0.0.1.
      assert {:ok, {"socket", "tls"}} ==
               try_open(rt, client, net, "127.0.0.1", server.port, %{"tls" => true})

      # A chain from a CA the client doesn't trust fails.
      untrusted =
        start(rt, addresses: @loopback, cacerts: tls_config().cacerts, resolver: resolver)

      assert {:ok, {"socket", "tls"}} ==
               try_open(rt, client, untrusted, "localhost", server.port, %{"tls" => true})

      # So does one checked against the system's CAs.
      system = start(rt, addresses: @loopback, resolver: resolver)

      assert {:ok, {"socket", "tls"}} ==
               try_open(rt, client, system, "localhost", server.port, %{"tls" => true})
    end
  end

  describe "CA certificates" do
    test "a connection without TLS never loads them", %{rt: rt} do
      server = SocketServer.start()
      me = self()

      load = fn ->
        send(me, :loaded)
        {:error, "should not load"}
      end

      net = start(rt, addresses: @loopback, cacerts: load)
      client = client(rt)

      open!(rt, client, net, "127.0.0.1", server.port)
      SocketServer.accepted()
      refute_received :loaded
    end

    test "that fail to load fail the connection with reason tls", %{rt: rt} do
      server = SocketServer.start(tls: tls_config().server)
      net = start(rt, addresses: @loopback, cacerts: fn -> {:error, "no certificates"} end)
      client = client(rt)

      assert {:ok, {"socket", "tls"}} ==
               try_open(rt, client, net, "127.0.0.1", server.port, %{"tls" => true})
    end
  end

  describe "reading" do
    test "each chunk holds at most read_size bytes, and only after next", %{rt: rt} do
      server = SocketServer.start()
      net = start(rt, addresses: @loopback)
      client = client(rt)

      open!(rt, client, net, "127.0.0.1", server.port, %{"read_size" => 1000})
      peer = SocketServer.accepted()
      data = :binary.copy("0123456789", 1000)
      SocketServer.write(peer, data)

      # Nothing arrives before the owner asks.
      Process.sleep(50)
      assert {"", [], nil} = state(rt, client)

      Runtime.call(rt, client, {:next})
      assert {_, [1000], nil} = eventually(rt, client, &(elem(&1, 1) != []))

      # One ask brings one chunk.
      Process.sleep(50)
      assert {_, [1000], nil} = state(rt, client)

      for _ <- 2..10 do
        n = length(elem(state(rt, client), 1))
        Runtime.call(rt, client, {:next})
        eventually(rt, client, &(length(elem(&1, 1)) == n + 1))
      end

      {got, sizes, nil} = state(rt, client)
      assert got == data
      assert Enum.all?(sizes, &(&1 <= 1000))
    end

    test "a slow owner holds back the server's writes", %{rt: rt} do
      server = SocketServer.start()
      net = start(rt, addresses: @loopback)
      client = client(rt)

      open!(rt, client, net, "127.0.0.1", server.port, %{"read_size" => 1000})
      peer = SocketServer.accepted()

      # The server writes until the network pushes back. Without the
      # connection's backpressure, it would write all 64 MB.
      writer =
        Task.async(fn ->
          chunk = :binary.copy("x", 65_536)

          Enum.reduce_while(1..1024, 0, fn _, sent ->
            case :gen_tcp.send(peer, chunk) do
              :ok -> {:cont, sent + byte_size(chunk)}
              {:error, _} -> {:halt, sent}
            end
          end)
        end)

      assert Task.yield(writer, 500) == nil
      Task.shutdown(writer, :brutal_kill)
    end

    test "the server's close arrives after its last bytes", %{rt: rt} do
      server = SocketServer.start()
      net = start(rt, addresses: @loopback)
      client = client(rt)

      open!(rt, client, net, "127.0.0.1", server.port)
      peer = SocketServer.accepted()
      SocketServer.write(peer, "last words")
      :gen_tcp.close(peer)

      Runtime.call(rt, client, {:next})
      assert {"last words", _, nil} = eventually(rt, client, &(elem(&1, 0) != ""))

      Runtime.call(rt, client, {:next})
      assert {"last words", _, "closed"} = eventually(rt, client, &(elem(&1, 2) != nil))

      # The connection has ended.
      assert {:error, %{"kind" => "stopped"}} = Runtime.call(rt, client, {:write, "more"})
    end
  end

  describe "limits" do
    test "a connect past its timeout fails", %{rt: rt} do
      # The server accepts the connection but never answers the TLS
      # handshake.
      server = SocketServer.start()
      net = start(rt, addresses: @loopback)
      client = client(rt)

      started = System.monotonic_time(:millisecond)

      assert {:ok, {"socket", "timeout"}} ==
               try_open(rt, client, net, "127.0.0.1", server.port, %{
                 "tls" => true,
                 "timeout" => 0.3
               })

      assert System.monotonic_time(:millisecond) - started < 2000
    end

    test "options are checked against the host's maximums", %{rt: rt} do
      server = SocketServer.start()
      net = start(rt, addresses: @loopback, max_read: 4096, max_connect_timeout: 5)
      client = client(rt)

      for opts <- [
            %{"read_size" => 4097},
            %{"read_size" => 0},
            %{"timeout" => 6},
            %{"timeout" => 0},
            %{"tls" => "yes"},
            %{"retries" => 3}
          ] do
        assert {:ok, {"type", nil}} == try_open(rt, client, net, "127.0.0.1", server.port, opts),
               "#{inspect(opts)} was accepted"
      end

      for {host, port} <- [{"127.0.0.1", 0}, {"127.0.0.1", 65_536}, {"a b", 80}, {"", 80}] do
        assert {:ok, {"type", nil}} == try_open(rt, client, net, host, port)
      end
    end

    test "at most max_connections are open at once", %{rt: rt} do
      server = SocketServer.start()
      net = start(rt, addresses: @loopback, max_connections: 2)
      [a, b, c] = for _ <- 1..3, do: client(rt)

      open!(rt, a, net, "127.0.0.1", server.port)
      open!(rt, b, net, "127.0.0.1", server.port)
      assert {:ok, {"socket", "busy"}} == try_open(rt, c, net, "127.0.0.1", server.port)

      Runtime.call(rt, a, {:close})
      Process.sleep(50)
      open!(rt, c, net, "127.0.0.1", server.port)
    end

    test "a write over max_write is refused, and writes must be called", %{rt: rt} do
      server = SocketServer.start()
      net = start(rt, addresses: @loopback, max_write: 10)
      client = client(rt)

      open!(rt, client, net, "127.0.0.1", server.port)
      _peer = SocketServer.accepted()

      assert {:ok, {"socket", "too_large"}} ==
               Runtime.call(rt, client, {:try_write, "12345678901"})

      assert {:ok, "ok"} == Runtime.call(rt, client, {:try_write, "1234567890"})
      assert {:ok, {"type", nil}} == Runtime.call(rt, client, {:try_write, 5})

      Runtime.call(rt, client, {:send_write, "x"})
      assert {_, _, "type"} = eventually(rt, client, &(elem(&1, 2) != nil))
    end
  end

  describe "the owner" do
    test "the connection closes when its owner ends", %{rt: rt} do
      server = SocketServer.start()
      net = start(rt, addresses: @loopback)
      client = client(rt)

      open!(rt, client, net, "127.0.0.1", server.port)
      peer = SocketServer.accepted()
      :ok = :inet.setopts(peer, active: true)

      Runtime.call(rt, client, {:stop})
      assert_receive {:tcp_closed, ^peer}, 2000
    end

    test "a close ends the connection, and nothing more arrives", %{rt: rt} do
      server = SocketServer.start()
      net = start(rt, addresses: @loopback)
      client = client(rt)

      open!(rt, client, net, "127.0.0.1", server.port)
      peer = SocketServer.accepted()
      :ok = :inet.setopts(peer, active: true)

      assert {:ok, nil} = Runtime.call(rt, client, {:close})
      assert_receive {:tcp_closed, ^peer}, 2000
      assert {:error, %{"kind" => "stopped"}} = Runtime.call(rt, client, {:next})
    end
  end

  describe "fuel" do
    test "writes and reads are charged per byte", %{rt: rt} do
      server = SocketServer.start()
      net = start(rt, addresses: @loopback)
      client = client(rt)

      open!(rt, client, net, "127.0.0.1", server.port)
      peer = SocketServer.accepted()

      big = :binary.copy("x", 65_536)
      {:ok, nil} = Runtime.call(rt, client, {:write, ""})
      empty = Actor.last_fuel(client.pid)
      {:ok, nil} = Runtime.call(rt, client, {:write, big})
      full = Actor.last_fuel(client.pid)
      assert full - empty == Cost.price("socket", 65_536)
      assert SocketServer.read(peer, 65_536) == big

      # The ask after a chunk pays for it. Measure asks that no delivery
      # follows, so the actor's last turn is the ask.
      {:ok, nil} = Runtime.call(rt, client, {:next})
      unpaid = Actor.last_fuel(client.pid)
      SocketServer.write(peer, :binary.copy("y", 5000))
      {_, [5000], nil} = eventually(rt, client, &(elem(&1, 1) != []))
      {:ok, nil} = Runtime.call(rt, client, {:next})
      assert Actor.last_fuel(client.pid) - unpaid == Cost.price("socket", 5000)
    end
  end

  # Returns a server's TLS options for "localhost" and the CA
  # certificates a client needs to trust it.
  defp tls_config do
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

    %{server: data.server_config, cacerts: data.client_config[:cacerts]}
  end
end
