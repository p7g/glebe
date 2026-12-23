defmodule Glebe.HTTP.Client do
  @moduledoc false
  # Sends one request for `Glebe.HTTP`, following redirects, over HTTP/1.1
  # on `:gen_tcp` and `:ssl`.
  #
  # We resolve each host ourselves with `Glebe.Net`, which checks every
  # address against the policy and connects only to the addresses that
  # pass, so a name can't resolve one way for the check and another for
  # the connection.
  # `:httpc` resolves on its own when it connects, which is why we don't
  # use it.
  #
  # Each request gets its own connection, closed after the response, so
  # there is no pool and no stale connection to retry. A request is never
  # sent twice.

  alias Glebe.HTTP.{Body, Request}
  alias Glebe.Net

  @line_bytes 8 * 1024
  @head_bytes 64 * 1024
  @fields 100
  @interim 16

  # Returns `{:ok, {status, headers, body}}` for `req`, a checked
  # `Glebe.HTTP.Request`, or `{:error, error}` with a `Glebe.HTTP` error
  # map. `ctx` holds `:policy`, `:origins` (nil for any), `:credentials`,
  # `:unix_sockets`, `:stall` in milliseconds and `:cacerts`.
  def run(%Request{} = req, ctx) do
    with {:ok, response} <- open(req, ctx) do
      %{status: status, headers: headers, conn: conn} = response

      try do
        case collect(conn, response.body, response) do
          {:ok, data} when req.bytes ->
            {:ok, {status, headers, %Glebe.Bytes{data: data}}}

          {:ok, data} ->
            if String.valid?(data), do: {:ok, {status, headers, data}}, else: not_text()

          {:error, reason, message} ->
            {:error, error("bad_response", reason, message)}
        end
      after
        close(conn)
      end
    end
  end

  # Sends `req` as `run/2` does, and returns once the final response's
  # head has arrived: `{:ok, response}` or `{:error, error}`. `response`
  # is a map with the `:status`, the `:headers`, the `:conn`, the `:body`
  # (a `Glebe.HTTP.Body`), and the `:deadline` and `:stall` that hold for
  # reading it. The body's first bytes may already be in `conn.buffer`.
  # The calling process owns the connection and closes it with `close/1`.
  def open(%Request{} = req, ctx) do
    opts = Map.put(ctx, :deadline, now() + req.deadline)
    hop(req, opts, req.redirects, false)
  end

  # Returns the error for a body that isn't UTF-8.
  def not_text,
    do: {:error, error("bad_response", "not_text", "the response body isn't UTF-8 text")}

  # Sends `req` and follows up to `left` redirects. `answered` is true
  # once some server has responded to the guest's request, after which
  # every failure is `bad_response`.
  defp hop(req, opts, left, answered) do
    # Open the secrets on each hop, for that hop's origin only. `follow/3`
    # works from `req`, whose fields still hold them unopened.
    result = with {:ok, opened} <- open_secrets(req), do: exchange(opened, opts)

    case result do
      {:ok, status, headers, conn} ->
        next = if left > 0, do: follow(req, status, headers), else: :stop

        case next do
          {:ok, next} ->
            # Leave the redirect's body unread: each hop has a connection
            # of its own.
            close(conn)
            hop(next, opts, left - 1, true)

          {:error, message} ->
            close(conn)
            {:error, error("bad_response", "redirect", message)}

          :stop ->
            respond(req, status, headers, conn, opts)
        end

      {:error, sent, reason, message} ->
        sent = if answered, do: "bad_response", else: sent
        {:error, error(sent, reason, message)}
    end
  end

  defp respond(req, status, headers, conn, opts) do
    case Body.new(req, status, headers) do
      {:ok, body} ->
        {:ok,
         %{
           status: status,
           headers: Enum.map(headers, &shown/1),
           conn: conn,
           body: body,
           deadline: opts.deadline,
           stall: opts.stall
         }}

      {:error, reason, message} ->
        close(conn)
        {:error, error("bad_response", reason, message)}
    end
  end

  # Returns `{:ok, req}` with the secrets in `req`'s fields opened for
  # its origin, or the error `exchange/2` returns for a request it
  # didn't send.
  defp open_secrets(req) do
    case Request.open(req.headers, req.url.origin) do
      {:ok, headers} -> {:ok, %{req | headers: headers}}
      {:error, message} -> {:error, "not_sent", "forbidden", message}
    end
  end

  # Returns the request that follows a redirect, as RFC 9110 §15.4 and
  # turkey's client do, `{:error, message}` when it can't be followed
  # safely, or `:stop` when the response isn't a redirect or names nowhere
  # to go.
  defp follow(_req, status, _headers) when status not in [301, 302, 303, 307, 308], do: :stop

  defp follow(req, status, headers) do
    case for({"location", v} <- headers, do: v) do
      [] ->
        :stop

      [location] ->
        with {:ok, url} <- target(req.url, location),
             :ok <- no_downgrade(req.url, url) do
          {method, body, headers} =
            if status in [301, 302, 303] and req.method not in ["GET", "HEAD"],
              do: {"GET", nil, Enum.reject(req.headers, &match?({"content-type", _, _}, &1))},
              else: {req.method, req.body, req.headers}

          headers =
            if url.origin == req.url.origin,
              do: headers,
              else:
                headers
                |> Enum.reject(fn {lower, _, _} -> lower in Request.origin_bound() end)
                |> Request.drop_unbound(url.origin)

          {:ok, %{req | url: url, method: method, body: body, headers: headers}}
        end

      _ ->
        {:error, "the redirect has more than one Location"}
    end
  end

  # Resolves `location` against the URL it came from (RFC 3986 §5.2), and
  # checks the result as any request's URL is checked.
  defp target(url, location) do
    base = URI.parse(Request.origin_text(url.origin) <> url.target)

    with {:ok, ref} <- URI.new(location),
         {:ok, url} <- Request.url(URI.to_string(%{URI.merge(base, ref) | fragment: nil})) do
      {:ok, url}
    else
      {:error, message} when is_binary(message) and message != "" ->
        {:error, "the redirect's target is refused: " <> message}

      _ ->
        {:error, "the redirect's Location doesn't parse"}
    end
  rescue
    _ -> {:error, "the redirect's Location doesn't parse"}
  end

  defp no_downgrade(%{scheme: "https"}, %{scheme: "http"}),
    do: {:error, "the redirect goes from https to http"}

  defp no_downgrade(_, _), do: :ok

  # ---------------------------------------------------------------------
  # One request on one connection

  # Returns `{:ok, status, headers, conn}` with the connection open after
  # the final response's head, or `{:error, sent, reason, message}`.
  defp exchange(req, opts) do
    with :ok <- in_scope(req.url, opts),
         {:ok, conn} <- open_conn(req.url, opts) do
      case send_and_read(conn, req, opts) do
        {:ok, _status, _headers, _conn} = answered ->
          answered

        failure ->
          close(conn)
          failure
      end
    end
  end

  defp in_scope(_url, %{origins: nil}), do: :ok

  defp in_scope(url, %{origins: origins}) do
    if MapSet.member?(origins, url.origin),
      do: :ok,
      else:
        {:error, "not_sent", "forbidden",
         "#{Request.origin_text(url.origin)} is outside this reference's scope"}
  end

  # Connect an origin the host sent to a Unix socket there, and any other
  # through the address policy.
  defp open_conn(url, opts) do
    case Map.get(Map.get(opts, :unix_sockets, %{}), url.origin) do
      nil ->
        with {:ok, addresses} <- resolve(url, opts), do: connect(addresses, url, opts)

      path ->
        connect_local(path, opts)
    end
  end

  defp connect_local(path, opts) do
    with {:ok, left} <- left(opts) do
      tcp = [
        :binary,
        packet: :raw,
        active: false,
        send_timeout: opts.stall,
        send_timeout_close: true
      ]

      case :gen_tcp.connect({:local, path}, 0, tcp, min(left, opts.stall)) do
        {:ok, socket} ->
          {:ok, conn(:gen_tcp, socket)}

        {:error, :timeout} ->
          {:error, "not_sent", "timeout", "the connection to the origin's socket timed out"}

        {:error, reason} ->
          {:error, "not_sent", "connect", "the origin's socket refused the connection: #{reason}"}
      end
    end
  end

  defp resolve(url, opts) do
    case Net.resolve(url.host, opts.policy, opts) do
      {:ok, ips} ->
        {:ok, ips}

      {:error, "forbidden", _message} ->
        {:error, "not_sent", "forbidden",
         "#{Request.origin_text(url.origin)} resolves only to addresses this reference may not reach"}

      {:error, reason, message} ->
        {:error, "not_sent", reason, message}
    end
  end

  defp connect(ips, url, opts) do
    tcp = [active: false, nodelay: true, send_timeout: opts.stall, send_timeout_close: true]

    with {:ok, socket} <- Net.connect(ips, url.port, tcp, opts) |> not_sent(),
         {:ok, socket} <- maybe_tls(socket, url, opts) do
      transport = if url.scheme == "https", do: :ssl, else: :gen_tcp
      {:ok, conn(transport, socket)}
    end
  end

  defp maybe_tls(socket, %{scheme: "https", host: host}, opts),
    do: Net.tls(socket, host, Map.put(opts, :alpn, ["http/1.1"])) |> not_sent()

  defp maybe_tls(socket, _url, _opts), do: {:ok, socket}

  defp not_sent({:error, reason, message}), do: {:error, "not_sent", reason, message}
  defp not_sent(ok), do: ok

  defp conn(transport, socket), do: %{transport: transport, socket: socket, buffer: <<>>}

  def close(%{transport: transport, socket: socket}), do: transport.close(socket)

  defp send_and_read(conn, req, opts) do
    case write(conn, encode(req, opts)) do
      :ok ->
        read_response(conn, opts)

      {:error, :timeout} ->
        {:error, "maybe_sent", "stall", "the server stopped reading the request"}

      {:error, reason} ->
        {:error, "maybe_sent", "closed",
         "the connection failed while sending: #{inspect(reason)}"}
    end
  end

  defp write(%{transport: transport, socket: socket}, data), do: transport.send(socket, data)

  # Returns the request as iodata: the request line, Host, the guest's
  # fields, the fields bound to this origin, and the framing.
  defp encode(req, opts) do
    bound = Map.get(opts.credentials, req.url.origin, [])
    bound_names = MapSet.new(bound, fn {lower, _, _} -> lower end)
    guest = Enum.reject(req.headers, fn {lower, _, _} -> MapSet.member?(bound_names, lower) end)

    length =
      cond do
        req.body != nil ->
          [{"content-length", "Content-Length", Integer.to_string(byte_size(req.body))}]

        req.method in ["POST", "PUT", "PATCH"] ->
          [{"content-length", "Content-Length", "0"}]

        true ->
          []
      end

    fields =
      [{"host", "Host", host_field(req.url)}] ++
        guest ++ bound ++ length ++ [{"connection", "Connection", "close"}]

    [
      req.method,
      " ",
      req.url.target,
      " HTTP/1.1\r\n",
      Enum.map(fields, fn {_, name, value} -> [name, ": ", value, "\r\n"] end),
      "\r\n",
      req.body || ""
    ]
  end

  defp host_field(%{scheme: scheme, host: host, port: port}) do
    shown = if String.contains?(host, ":"), do: "[#{host}]", else: host
    default = if scheme == "https", do: 443, else: 80
    if port == default, do: shown, else: "#{shown}:#{port}"
  end

  # ---------------------------------------------------------------------
  # Reading the response

  defp read_response(conn, opts) do
    # Until the first byte of a response arrives, the server may or may
    # not have acted on the request.
    case read_head(conn, opts, @interim, false) do
      {:ok, status, headers, conn} -> {:ok, status, headers, conn}
      {:error, :none, reason, message} -> {:error, "maybe_sent", reason, message}
      {:error, reason, message} -> {:error, "bad_response", reason, message}
    end
  end

  # Header values may hold bytes above 0x7F that aren't UTF-8, which
  # guest strings can't, so show those as U+FFFD.
  defp shown({name, value}), do: {name, String.replace_invalid(value)}

  # Returns `{:ok, status, headers, conn}` for the final response's head,
  # skipping up to `interim` informational responses. `seen` is true once
  # any response has arrived.
  defp read_head(conn, opts, interim, seen) do
    first = not seen and conn.buffer == <<>>

    case read_line(conn, @line_bytes, opts) do
      {:ok, line, conn} ->
        with {:ok, status} <- status_line(line),
             {:ok, headers, conn} <-
               read_fields(conn, @head_bytes - byte_size(line), @fields, [], opts) do
          cond do
            status == 101 ->
              {:error, "malformed",
               "the server switched protocols, which the request didn't ask for"}

            status in 100..199 and interim > 0 ->
              read_head(conn, opts, interim - 1, true)

            status in 100..199 ->
              {:error, "malformed", "the server sent too many informational responses"}

            true ->
              {:ok, status, headers, conn}
          end
        end

      {:error, :closed} when first ->
        {:error, :none, "closed", "the connection closed before a response arrived"}

      {:error, reason} when reason in [:timeout, :stall] and first ->
        {:error, :none, Atom.to_string(reason), wait_message(reason, "a response")}

      {:error, reason} ->
        failed(reason, "the response's head")
    end
  end

  defp status_line(line) do
    case Regex.run(~r/\AHTTP\/1\.[01] ([1-9][0-9]{2})(?: [\t\x20-\x7e\x80-\xff]*)?\z/, line) do
      [_, status] -> {:ok, String.to_integer(status)}
      nil -> {:error, "malformed", "the status line isn't HTTP/1.1"}
    end
  end

  defp read_fields(conn, budget, count, acc, opts) do
    case read_line(conn, max(budget, 0), opts) do
      {:ok, "", conn} ->
        {:ok, Enum.reverse(acc), conn}

      {:ok, _line, _conn} when count == 0 ->
        {:error, "malformed", "the response has more than #{@fields} header fields"}

      {:ok, line, conn} ->
        case Body.field(line) do
          {:ok, field} ->
            read_fields(conn, budget - byte_size(line) - 2, count - 1, [field | acc], opts)

          error ->
            error
        end

      {:error, :too_long} ->
        {:error, "malformed", "the response's head is over #{@head_bytes} bytes"}

      {:error, reason} ->
        failed(reason, "the response's head")
    end
  end

  # Returns `{:ok, data}` with the whole body, or
  # `{:error, reason, message}`.
  defp collect(conn, body, opts, acc \\ []) do
    case Body.feed(body, conn.buffer) do
      {:ok, data, body} ->
        acc = [acc | data]

        if Body.done?(body) do
          {:ok, IO.iodata_to_binary(acc)}
        else
          case recv(%{conn | buffer: ""}, opts) do
            {:ok, conn} ->
              collect(conn, body, opts, acc)

            {:error, :closed} ->
              with :ok <- Body.closed(body), do: {:ok, IO.iodata_to_binary(acc)}

            {:error, reason} ->
              failed(reason, "the response body")
          end
        end

      {:error, _data, reason, message} ->
        {:error, reason, message}
    end
  end

  defp failed(reason, what) when reason in [:timeout, :stall],
    do: {:error, Atom.to_string(reason), wait_message(reason, what)}

  defp failed(reason, what) when reason in [:too_long, :bare_lf, :bare_cr],
    do: {:error, "malformed", "#{what} has a line that is too long or not ended by CRLF"}

  defp failed(:closed, what), do: {:error, "truncated", "the connection closed during #{what}"}
  defp failed(reason, what), do: {:error, "closed", "reading #{what} failed: #{inspect(reason)}"}

  defp wait_message(:timeout, what), do: "the deadline passed while waiting for #{what}"
  defp wait_message(:stall, what), do: "nothing arrived for too long while waiting for #{what}"

  # Returns `{:ok, line, conn}` without its CRLF, `{:error, :too_long}` for
  # a line over `max` bytes, or a receive error. A bare LF or CR is
  # malformed, reported as a line too long never ends.
  defp read_line(conn, max, opts) do
    case :binary.match(conn.buffer, "\n") do
      {i, 1} when i <= max ->
        <<line::binary-size(^i), "\n", rest::binary>> = conn.buffer

        case line do
          <<body::binary-size(^i - 1), "\r">> ->
            if String.contains?(body, "\r"),
              do: {:error, :bare_cr},
              else: {:ok, body, %{conn | buffer: rest}}

          _ ->
            {:error, :bare_lf}
        end

      {_, 1} ->
        {:error, :too_long}

      :nomatch when byte_size(conn.buffer) > max ->
        {:error, :too_long}

      :nomatch ->
        case recv(conn, opts) do
          {:ok, conn} -> read_line(conn, max, opts)
          error -> error
        end
    end
  end

  # Reads more bytes into the buffer, waiting at most the stall limit and
  # never past the deadline.
  defp recv(conn, opts) do
    case left(opts) do
      {:ok, left} ->
        wait = min(left, opts.stall)

        case conn.transport.recv(conn.socket, 0, wait) do
          {:ok, data} -> {:ok, %{conn | buffer: conn.buffer <> data}}
          {:error, :timeout} -> {:error, if(left <= opts.stall, do: :timeout, else: :stall)}
          {:error, :closed} -> {:error, :closed}
          {:error, reason} -> {:error, reason}
        end

      {:error, _, _, _} ->
        {:error, :timeout}
    end
  end

  # Returns `{:ok, ms}` left before the deadline, or a not_sent timeout.
  defp left(opts) do
    case Net.left(opts) do
      {:ok, ms} -> {:ok, ms}
      {:error, _, _} -> {:error, "not_sent", "timeout", "the request's deadline passed"}
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp error(sent, reason, message),
    do: %{"kind" => "http", "message" => message, "sent" => sent, "reason" => reason}
end
