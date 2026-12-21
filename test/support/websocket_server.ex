defmodule Glebe.Test.WebSocketServer do
  @moduledoc false
  # A WebSocket server (RFC 6455) on 127.0.0.1 for the tests of
  # glebe/websocket, written on :gen_tcp.
  #
  # It answers the upgrade, then echoes every text and binary message
  # back in one unmasked frame, answers a ping with a pong, and answers a
  # close with a close carrying the same code before it closes the TCP
  # connection. A few text messages are commands:
  #
  #   "ping me"       - the server sends a ping carrying "are you there"
  #   "close me"      - the server closes with 4000 and "asked to"
  #   "fragments"     - the server sends the text "fragmented" in three
  #                     frames, with a ping between two of them
  #   "masked"        - the server sends a masked frame, which a client
  #                     must refuse
  #   "drop"          - the server closes the TCP connection at once
  #
  # Every frame the server reads is sent to the process that started it
  # as `{:ws_frame, opcode, payload, masked}`, and the upgrade request as
  # `{:ws_upgrade, headers}`. With `accept: :wrong`, the server answers
  # the upgrade with a wrong Sec-WebSocket-Accept.

  import Bitwise

  @guid "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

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
    pid = spawn_link(fn -> accept(listen, owner, opts) end)
    :ok = :gen_tcp.controlling_process(listen, pid)
    %{pid: pid, port: port, url: "ws://127.0.0.1:#{port}"}
  end

  defp accept(listen, owner, opts) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        child = spawn(fn -> serve(owner, opts) end)
        :ok = :gen_tcp.controlling_process(socket, child)
        send(child, {:go, socket})
        accept(listen, owner, opts)

      {:error, _} ->
        :ok
    end
  end

  defp serve(owner, opts) do
    receive do
      {:go, socket} ->
        {:ok, head, rest} = read_head(socket, "")
        [_request | lines] = String.split(head, "\r\n")

        headers =
          for line <- lines do
            [name, value] = String.split(line, ":", parts: 2)
            {String.downcase(name), String.trim(value)}
          end

        send(owner, {:ws_upgrade, headers})
        {_, key} = List.keyfind(headers, "sec-websocket-key", 0)

        accept =
          if opts[:accept] == :wrong,
            do: "d3Jvbmc=",
            else: Base.encode64(:crypto.hash(:sha, key <> @guid))

        :ok =
          :gen_tcp.send(socket, [
            "HTTP/1.1 101 Switching Protocols\r\n",
            "Upgrade: websocket\r\nConnection: Upgrade\r\n",
            "Sec-WebSocket-Accept: #{accept}\r\n\r\n"
          ])

        loop(socket, owner, rest)
    end
  end

  defp read_head(socket, buffer) do
    case :binary.split(buffer, "\r\n\r\n") do
      [head, rest] ->
        {:ok, head, rest}

      [_] ->
        {:ok, data} = :gen_tcp.recv(socket, 0, 5_000)
        read_head(socket, buffer <> data)
    end
  end

  defp loop(socket, owner, buffer) do
    case frame(buffer) do
      {:ok, opcode, payload, masked, rest} ->
        send(owner, {:ws_frame, opcode, payload, masked})

        if handle(socket, opcode, payload) == :closed,
          do: :gen_tcp.close(socket),
          else: loop(socket, owner, rest)

      :more ->
        case :gen_tcp.recv(socket, 0, 30_000) do
          {:ok, data} -> loop(socket, owner, buffer <> data)
          {:error, _} -> :ok
        end
    end
  end

  defp handle(socket, 1, "ping me"), do: write(socket, 9, "are you there")
  defp handle(socket, 1, "close me"), do: write(socket, 8, <<4000::16, "asked to">>)

  defp handle(socket, 1, "fragments") do
    :ok = :gen_tcp.send(socket, [header(0x01, 4), "frag", header(0x89, 2), "hi"])
    :ok = :gen_tcp.send(socket, [header(0x00, 3), "men", header(0x80, 3), "ted"])
  end

  defp handle(socket, 1, "masked") do
    :ok =
      :gen_tcp.send(socket, [<<0x81, 0x80 ||| 2>>, <<1, 2, 3, 4>>, mask("no", <<1, 2, 3, 4>>)])
  end

  defp handle(_socket, 1, "drop"), do: :closed
  defp handle(socket, opcode, payload) when opcode in [1, 2], do: write(socket, opcode, payload)
  defp handle(socket, 9, payload), do: write(socket, 10, payload)
  defp handle(_socket, 10, _payload), do: :ok

  defp handle(socket, 8, payload) do
    code = if byte_size(payload) >= 2, do: binary_part(payload, 0, 2), else: ""
    write(socket, 8, code)
    :closed
  end

  defp write(socket, opcode, payload) do
    :ok = :gen_tcp.send(socket, [header(0x80 ||| opcode, byte_size(payload)), payload])
  end

  defp header(b0, n) when n < 126, do: <<b0, n>>
  defp header(b0, n) when n < 65_536, do: <<b0, 126, n::16>>
  defp header(b0, n), do: <<b0, 127, n::64>>

  # Returns the first frame of `buffer`, unmasked, or :more.
  defp frame(<<b0, b1, rest::binary>>) do
    masked = (b1 &&& 0x80) != 0

    {len, rest} =
      case b1 &&& 0x7F do
        126 -> with <<n::16, r::binary>> <- rest, do: {n, r}, else: (_ -> {nil, rest})
        127 -> with <<n::64, r::binary>> <- rest, do: {n, r}, else: (_ -> {nil, rest})
        n -> {n, rest}
      end

    key_size = if masked, do: 4, else: 0

    if len != nil and byte_size(rest) >= key_size + len do
      <<key::binary-size(^key_size), payload::binary-size(^len), rest::binary>> = rest
      payload = if masked, do: mask(payload, key), else: payload
      {:ok, b0 &&& 0x0F, payload, masked, rest}
    else
      :more
    end
  end

  defp frame(_buffer), do: :more

  defp mask(payload, key) do
    keys = :binary.copy(key, div(byte_size(payload), 4) + 1)
    :crypto.exor(payload, binary_part(keys, 0, byte_size(payload)))
  end
end
