defmodule Glebe.Socket.Connection do
  @moduledoc false
  # One open connection of `Glebe.Socket`, as a native actor of its own,
  # so a write that waits on a slow server delays only this connection.
  # `Glebe.Socket` documents the messages it takes and the ones it sends
  # to its owner.
  #
  # The process owns the socket in active-once mode. It reads ahead into
  # a buffer until the buffer holds `read_size` bytes, and then stops
  # asking the socket for more, so the server's writes wait in the
  # network until the owner asks for the next chunk.

  @behaviour Glebe.Native

  alias Glebe.{Actor, Cost, Native, Net, Ref}

  import Glebe.Socket, only: [socket: 2]

  @impl Native
  def init(opts) do
    opts = Map.new(opts)
    target = opts.target
    # Monitor the owner first, so an owner that ended while we connected
    # ends the connection at once.
    owner = Process.monitor(target.pid)

    net = %{deadline: opts.deadline, cacerts: opts.cacerts, ssl: [active: false]}
    net = if opts.resolver, do: Map.put(net, :resolver, opts.resolver), else: net

    tcp = [
      active: false,
      nodelay: true,
      send_timeout: opts.send_timeout,
      send_timeout_close: true
    ]

    with {:ok, ips} <- Net.resolve(opts.host, opts.policy, net),
         {:ok, socket} <- Net.connect(ips, opts.port, tcp, net),
         {:ok, transport, socket} <- secure(socket, opts, net) do
      state = %{
        transport: transport,
        socket: socket,
        target: target,
        owner: owner,
        ref: %Ref{pid: self(), gates: []},
        read_size: opts.read_size,
        max_write: opts.max_write,
        max: opts.max,
        buffer: <<>>,
        # The owner has asked for a chunk that hasn't been sent yet.
        wanted: false,
        # The socket will send one more message.
        reading: false,
        # Nil while open; then the reason the server's side ended.
        ended: nil,
        # Bytes delivered since the owner last asked, which its next ask
        # pays for.
        unpaid: 0
      }

      {:ok, read_ahead(state)}
    else
      {:error, reason, message} -> {:error, socket(reason, message)}
    end
  end

  defp secure(socket, %{tls: true, host: host}, net) do
    with {:ok, tls} <- Net.tls(socket, host, net), do: {:ok, :ssl, tls}
  end

  defp secure(socket, _opts, _net), do: {:ok, :gen_tcp, socket}

  # Holds no guest values but the owner's reference.
  @impl Native
  def references(state), do: state.target

  @impl Native
  def describe do
    %{
      "name" => "Connection",
      "doc" =>
        "An open TCP or TLS connection. Bytes arrive at its owner as " <>
          "(:socket_data, conn, bytes), one chunk after each (:next,).",
      "handlers" => [
        %{
          "name" => "write",
          "params" => ["data"],
          "doc" => "Writes `data`, a string, bytes or a list of them, and returns nil."
        },
        %{
          "name" => "next",
          "params" => [],
          "doc" =>
            "Asks for the next chunk, which arrives at the owner as (:socket_data, conn, " <>
              "bytes), or (:socket_closed, conn, reason) once the server has closed."
        },
        %{"name" => "close", "params" => [], "doc" => "Closes the connection."}
      ]
    }
  end

  @impl Native
  def handle_message({:write, data}, from, state) do
    bytes = iodata(data)
    size = if bytes, do: IO.iodata_length(bytes), else: 0

    cond do
      not Native.call?(from) ->
        {:error, type("write must be called, not sent, since it charges the caller"), state}

      bytes == nil ->
        {:error,
         type("write takes a string, bytes or a list of them, not #{inspect(data, limit: 5)}"),
         state}

      size > state.max_write ->
        {:error,
         socket("too_large", "a write takes at most #{state.max_write} bytes, not #{size}"),
         state}

      state.ended != nil ->
        {:error, socket("closed", "the server has closed the connection"), state}

      true ->
        case state.transport.send(state.socket, bytes) do
          :ok ->
            Native.reply(from, nil, Cost.price("socket", size))
            {:noreply, state}

          {:error, reason} ->
            # Writes stop here: a partial write leaves the stream at an
            # unknown point, so the connection can't go on.
            state.transport.close(state.socket)
            Native.reply_error(from, write_failed(reason))
            send(self(), :glebe_socket_stop)
            {:noreply, state}
        end
    end
  end

  def handle_message({:next}, from, state) do
    if Native.call?(from) do
      Native.reply(from, nil, Cost.price("socket", state.unpaid))
      {:noreply, deliver(%{state | wanted: true, unpaid: 0})}
    else
      {:error, type("next must be called, not sent, since it charges the caller"), state}
    end
  end

  def handle_message({:close}, _from, state) do
    state.transport.close(state.socket)
    send(self(), :glebe_socket_stop)
    {:reply, nil, state}
  end

  def handle_message(_message, _from, state) do
    {:error,
     %{
       "kind" => "no_handler",
       "message" => "a connection takes (:write, data), (:next,) and (:close,)"
     }, state}
  end

  # Returns `data` as iodata, or nil when it is neither a string, bytes,
  # nor a list of them.
  defp iodata(%Glebe.Bytes{data: bytes}), do: bytes
  defp iodata(text) when is_binary(text), do: text

  defp iodata(parts) when is_list(parts) do
    Enum.reduce_while(parts, [], fn
      %Glebe.Bytes{data: bytes}, acc -> {:cont, [acc | bytes]}
      text, acc when is_binary(text) -> {:cont, [acc | text]}
      _, _ -> {:halt, nil}
    end)
  end

  defp iodata(_), do: nil

  @impl Native
  def handle_info({kind, socket, data}, %{socket: socket} = state) when kind in [:tcp, :ssl] do
    {:noreply, deliver(%{state | buffer: state.buffer <> data, reading: false})}
  end

  def handle_info({kind, socket}, %{socket: socket} = state)
      when kind in [:tcp_closed, :ssl_closed] do
    {:noreply, deliver(%{state | ended: "closed", reading: false})}
  end

  def handle_info({kind, socket, _reason}, %{socket: socket} = state)
      when kind in [:tcp_error, :ssl_error] do
    state.transport.close(state.socket)
    {:noreply, deliver(%{state | ended: "error", reading: false})}
  end

  def handle_info({:DOWN, owner, :process, _pid, _reason}, %{owner: owner} = state) do
    state.transport.close(state.socket)
    {:stop, state}
  end

  def handle_info(:glebe_socket_stop, state), do: {:stop, state}

  def handle_info(_message, state), do: {:noreply, state}

  # Sends the owner a chunk, or the end of the stream, if it has asked
  # for one, and reads ahead.
  defp deliver(%{wanted: true, buffer: buffer} = state) when buffer != <<>> do
    size = min(byte_size(buffer), state.read_size)
    <<chunk::binary-size(size), rest::binary>> = buffer
    # Copy the chunk, so the owner holds only its own bytes rather than a
    # view that keeps the whole buffer alive.
    chunk = :binary.copy(chunk)
    tell(state, {:socket_data, state.ref, %Glebe.Bytes{data: chunk}})
    read_ahead(%{state | buffer: rest, wanted: false, unpaid: state.unpaid + size})
  end

  defp deliver(%{wanted: true, ended: ended} = state) when ended != nil do
    tell(state, {:socket_closed, state.ref, ended})
    send(self(), :glebe_socket_stop)
    %{state | wanted: false}
  end

  defp deliver(state), do: read_ahead(state)

  # Asks the socket for one more message while the buffer holds less than
  # a chunk.
  defp read_ahead(state) do
    if state.ended == nil and not state.reading and byte_size(state.buffer) < state.read_size do
      case setopts(state) do
        :ok -> %{state | reading: true}
        # The socket has failed; its closed or error message is on the way.
        {:error, _} -> state
      end
    else
      state
    end
  end

  defp setopts(%{transport: :gen_tcp, socket: socket}), do: :inet.setopts(socket, active: :once)
  defp setopts(%{transport: :ssl, socket: socket}), do: :ssl.setopts(socket, active: :once)

  # Sends `msg` to the owner as if it had sent it to itself.
  defp tell(state, msg) do
    Actor.send_message(state.target, msg, from: state.target.pid, max: state.max)
  end

  defp write_failed(:timeout),
    do: socket("stall", "the server stopped reading, so the write timed out")

  defp write_failed(reason), do: socket("closed", "the write failed: #{inspect(reason)}")

  defp type(message), do: %{"kind" => "type", "message" => message}
end
