defmodule Glebe.Test.HTTPServer do
  @moduledoc false
  # A small HTTP/1.1 server on 127.0.0.1 for the HTTP client's tests,
  # written on :gen_tcp so a test can make it misbehave.
  #
  #     server = HTTPServer.start(fn req, conn -> HTTPServer.respond(conn, 200, [], "hi") end)
  #     server.url  # "http://127.0.0.1:54321"
  #
  # The handler runs in a process per connection, with the request as a
  # map (`:method`, `:target`, `:headers` as lowercase-name pairs,
  # `:body`). Every request is also sent to the process that started the
  # server as `{:http_request, port, req}`. With `tls: opts`, the server
  # speaks TLS with those `:ssl` options. With `unix: path`, it listens on
  # a Unix socket at `path` instead, and its port is the path.

  def start(handler, opts \\ []) do
    owner = self()

    address =
      case Keyword.get(opts, :unix) do
        nil -> [reuseaddr: true, ip: {127, 0, 0, 1}]
        path -> [ifaddr: {:local, path}]
      end

    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, packet: :raw] ++ address)

    {:ok, port} = :inet.port(listen)
    tls = Keyword.get(opts, :tls)

    pid =
      spawn_link(fn ->
        accept(listen, handler, owner, port, tls)
      end)

    :ok = :gen_tcp.controlling_process(listen, pid)
    scheme = if tls, do: "https", else: "http"
    host = Keyword.get(opts, :host, "127.0.0.1")

    %{
      pid: pid,
      port: port,
      url: "#{scheme}://#{host}:#{port}",
      origin: "#{scheme}://#{host}:#{port}"
    }
  end

  defp accept(listen, handler, owner, port, tls) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        child = spawn(fn -> serve(socket, handler, owner, port, tls) end)
        :gen_tcp.controlling_process(socket, child)
        send(child, :go)
        accept(listen, handler, owner, port, tls)

      {:error, _} ->
        :ok
    end
  end

  defp serve(socket, handler, owner, port, tls) do
    receive do
      :go -> :ok
    end

    conn =
      if tls do
        {:ok, s} = :ssl.handshake(socket, tls, 5_000)
        {:ssl, s}
      else
        {:gen_tcp, socket}
      end

    case read_request(conn, "") do
      {:ok, req} ->
        send(owner, {:http_request, port, req})
        handler.(req, conn)

      _ ->
        :ok
    end

    close(conn)
  rescue
    _ -> :ok
  end

  defp read_request(conn, buffer) do
    case :binary.split(buffer, "\r\n\r\n") do
      [head, rest] ->
        [line | fields] = String.split(head, "\r\n")
        [method, target, _version] = String.split(line, " ")

        headers =
          for field <- fields do
            [name, value] = String.split(field, ":", parts: 2)
            {String.downcase(name), String.trim(value)}
          end

        length =
          case List.keyfind(headers, "content-length", 0) do
            {_, n} -> String.to_integer(n)
            nil -> 0
          end

        body = read_more(conn, rest, length)
        {:ok, %{method: method, target: target, headers: headers, body: body}}

      [_] ->
        case recv(conn) do
          {:ok, data} -> read_request(conn, buffer <> data)
          error -> error
        end
    end
  end

  defp read_more(_conn, buffer, length) when byte_size(buffer) >= length, do: buffer

  defp read_more(conn, buffer, length) do
    {:ok, data} = recv(conn)
    read_more(conn, buffer <> data, length)
  end

  defp recv({transport, socket}), do: transport.recv(socket, 0, 5_000)

  @doc false
  def write({transport, socket}, data), do: transport.send(socket, data)

  @doc false
  def close({transport, socket}), do: transport.close(socket)

  @doc false
  # Writes a whole response with a Content-Length.
  def respond(conn, status, headers, body) do
    head =
      ["HTTP/1.1 #{status} X\r\n"] ++
        Enum.map(headers, fn {k, v} -> "#{k}: #{v}\r\n" end) ++
        ["content-length: #{byte_size(body)}\r\n\r\n"]

    write(conn, [head, body])
  end

  @doc false
  # Returns the value of `name` in a recorded request, or nil.
  def header(req, name) do
    case List.keyfind(req.headers, name, 0) do
      {_, value} -> value
      nil -> nil
    end
  end

  @doc false
  # Returns a server's TLS options for "localhost" and the CA
  # certificates a client needs to trust it.
  def tls_config do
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
