defmodule Glebe.Test.SocketServer do
  @moduledoc false
  # A TCP server on 127.0.0.1 for the socket native's tests. It accepts
  # every connection and hands it to the process that started it, as
  # `{:accepted, socket}`, for the test to read and write itself.
  #
  #     server = SocketServer.start()
  #     # ... connect to server.port ...
  #     peer = SocketServer.accepted()
  #     SocketServer.write(peer, "hello")
  #
  # With `tls: opts`, the server runs a TLS handshake with those `:ssl`
  # options first, and hands over the `:ssl` socket. A failed handshake
  # hands over nothing.

  def start(opts \\ []) do
    owner = self()

    {:ok, listen} =
      :gen_tcp.listen(0, [
        :binary,
        active: false,
        packet: :raw,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    {:ok, port} = :inet.port(listen)
    tls = Keyword.get(opts, :tls)
    pid = spawn_link(fn -> accept(listen, owner, tls) end)
    :ok = :gen_tcp.controlling_process(listen, pid)
    %{pid: pid, port: port}
  end

  defp accept(listen, owner, tls) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        if tls do
          child = spawn(fn -> handshake(owner, tls) end)
          :ok = :gen_tcp.controlling_process(socket, child)
          send(child, {:go, socket})
        else
          :ok = :gen_tcp.controlling_process(socket, owner)
          send(owner, {:accepted, socket})
        end

        accept(listen, owner, tls)

      {:error, _} ->
        :ok
    end
  end

  defp handshake(owner, tls) do
    receive do
      {:go, socket} ->
        case :ssl.handshake(socket, [active: false] ++ tls, 5_000) do
          {:ok, s} ->
            :ok = :ssl.controlling_process(s, owner)
            send(owner, {:accepted, s})

          {:error, _} ->
            :gen_tcp.close(socket)
        end
    end
  end

  @doc false
  # Returns the next connection the server accepted.
  def accepted(timeout \\ 5_000) do
    receive do
      {:accepted, socket} -> socket
    after
      timeout -> raise "no connection arrived"
    end
  end

  @doc false
  # Returns exactly `n` bytes read from `socket`.
  def read(socket, n), do: read(socket, n, [])

  defp read(_socket, 0, acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  defp read(socket, n, acc) do
    {:ok, data} = transport(socket).recv(socket, 0, 5_000)

    if byte_size(data) > n,
      do: raise("read #{byte_size(data) - n} bytes more than expected"),
      else: read(socket, n - byte_size(data), [data | acc])
  end

  @doc false
  def write(socket, data), do: :ok = transport(socket).send(socket, data)

  defp transport(socket) when is_port(socket), do: :gen_tcp
  defp transport(_socket), do: :ssl
end
