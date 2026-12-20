defmodule Glebe.HTTP.Client do
  @moduledoc false
  # Sends one request for `Glebe.HTTP`, following redirects, over HTTP/1.1
  # on `:gen_tcp` and `:ssl`.
  #
  # We resolve each host ourselves, check every address against the
  # policy, and connect only to the addresses that pass, so a name can't
  # resolve one way for the check and another for the connection.
  # `:httpc` resolves on its own when it connects, which is why we don't
  # use it.
  #
  # Each request gets its own connection, closed after the response, so
  # there is no pool and no stale connection to retry. A request is never
  # sent twice.

  alias Glebe.HTTP.{Address, Request}

  @line_bytes 8 * 1024
  @head_bytes 64 * 1024
  @fields 100
  @chunk_line_bytes 1024
  @trailer_bytes 4 * 1024
  @interim 16

  # Returns `{:ok, {status, headers, body}}` for `req`, a checked
  # `Glebe.HTTP.Request`, or `{:error, error}` with a `Glebe.HTTP` error
  # map. `ctx` holds `:policy`, `:origins` (nil for any), `:credentials`,
  # `:stall` in milliseconds and `:cacerts`.
  def run(%Request{} = req, ctx) do
    deadline = now() + req.deadline
    hop(req, ctx, Map.put(ctx, :deadline, deadline), req.redirects, false)
  end

  # Sends `req` and follows up to `left` redirects. `answered` is true
  # once some server has responded to the guest's request, after which
  # every failure is `bad_response`.
  defp hop(req, ctx, opts, left, answered) do
    # Open the secrets on each hop, for that hop's origin only. `follow/3`
    # works from `req`, whose fields still hold them unopened.
    result = with {:ok, opened} <- open(req), do: exchange(opened, opts)

    case result do
      {:ok, {status, headers, _body} = response}
      when status in [301, 302, 303, 307, 308] and left > 0 ->
        case follow(req, status, headers) do
          {:ok, next} -> hop(next, ctx, opts, left - 1, true)
          {:error, message} -> {:error, error("bad_response", "redirect", message)}
          :stop -> {:ok, response}
        end

      {:ok, response} ->
        {:ok, response}

      {:error, sent, reason, message} ->
        sent = if answered, do: "bad_response", else: sent
        {:error, error(sent, reason, message)}
    end
  end

  # Returns `{:ok, req}` with the secrets in `req`'s fields opened for
  # its origin, or the error `exchange/2` returns for a request it
  # didn't send.
  defp open(req) do
    case Request.open(req.headers, req.url.origin) do
      {:ok, headers} -> {:ok, %{req | headers: headers}}
      {:error, message} -> {:error, "not_sent", "forbidden", message}
    end
  end

  # Returns the request that follows a redirect, as RFC 9110 §15.4 and
  # turkey's client do, `{:error, message}` when it can't be followed
  # safely, or `:stop` when the response names nowhere to go.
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

  # Returns `{:ok, response}` or `{:error, sent, reason, message}`.
  defp exchange(req, opts) do
    with :ok <- in_scope(req.url, opts),
         {:ok, addresses} <- resolve(req.url, opts),
         {:ok, conn} <- connect(addresses, req.url, opts) do
      try do
        send_and_read(conn, req, opts)
      after
        close(conn)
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

  defp resolve(url, opts) do
    host = String.trim_trailing(url.host, ".")

    with {:ok, ips} <- lookup(host, opts) do
      case Enum.filter(ips, &Address.allowed?(&1, opts.policy)) do
        [] ->
          {:error, "not_sent", "forbidden",
           "#{Request.origin_text(url.origin)} resolves only to addresses this reference may not reach"}

        allowed ->
          {:ok, allowed |> Enum.map(&Address.connectable/1) |> Enum.uniq()}
      end
    end
  end

  defp lookup(host, opts) do
    case :inet.parse_strict_address(String.to_charlist(host)) do
      {:ok, ip} ->
        {:ok, [ip]}

      {:error, _} ->
        name = String.to_charlist(host)

        # Ask for both families. A name with no address in one family
        # answers :nxdomain for it.
        results =
          for family <- [:inet6, :inet] do
            with {:ok, left} <- left(opts) do
              :inet.getaddrs(name, family, left)
            end
          end

        case Enum.flat_map(results, fn
               {:ok, ips} -> ips
               _ -> []
             end) do
          [] ->
            if Enum.any?(
                 results,
                 &(match?({:error, :timeout}, &1) or match?({:error, _, "timeout", _}, &1))
               ),
               do:
                 {:error, "not_sent", "timeout", "the deadline passed while resolving the host"},
               else: {:error, "not_sent", "resolve", "the host has no address"}

          ips ->
            {:ok, Enum.uniq(ips)}
        end
    end
  end

  defp connect([], _url, _opts),
    do: {:error, "not_sent", "connect", "no address accepted a connection"}

  defp connect([ip | rest], url, opts) do
    with {:ok, left} <- left(opts) do
      tcp = [
        :binary,
        active: false,
        packet: :raw,
        nodelay: true,
        send_timeout: opts.stall,
        send_timeout_close: true
      ]

      case :gen_tcp.connect(ip, url.port, tcp, min(left, opts.stall)) do
        {:ok, socket} ->
          if url.scheme == "https",
            do: tls(socket, url, opts),
            else: {:ok, conn(:gen_tcp, socket)}

        {:error, _} when rest != [] ->
          connect(rest, url, opts)

        {:error, :timeout} ->
          if left <= opts.stall,
            do: {:error, "not_sent", "timeout", "the deadline passed while connecting"},
            else: {:error, "not_sent", "connect", "the connection attempt stalled"}

        {:error, reason} ->
          {:error, "not_sent", "connect", "the connection failed: #{reason}"}
      end
    end
  end

  defp tls(socket, url, opts) do
    host = String.trim_trailing(url.host, ".") |> String.to_charlist()

    ssl = [
      verify: :verify_peer,
      cacerts: opts.cacerts,
      versions: [:"tlsv1.3", :"tlsv1.2"],
      alpn_advertised_protocols: ["http/1.1"],
      server_name_indication: host,
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)],
      depth: 10
    ]

    with {:ok, left} <- left(opts) do
      case :ssl.connect(socket, ssl, min(left, opts.stall)) do
        {:ok, tls} ->
          {:ok, conn(:ssl, tls)}

        {:error, :timeout} ->
          :gen_tcp.close(socket)
          {:error, "not_sent", "timeout", "the deadline passed during the TLS handshake"}

        {:error, reason} ->
          :gen_tcp.close(socket)
          {:error, "not_sent", "tls", "the TLS handshake failed: #{tls_reason(reason)}"}
      end
    end
  end

  defp tls_reason({:tls_alert, {_alert, description}}), do: to_string(description)
  defp tls_reason(reason), do: inspect(reason)

  defp conn(transport, socket), do: %{transport: transport, socket: socket, buffer: <<>>}

  defp close(%{transport: transport, socket: socket}), do: transport.close(socket)

  defp send_and_read(conn, req, opts) do
    case write(conn, encode(req, opts)) do
      :ok ->
        read_response(conn, req, opts)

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

  defp read_response(conn, req, opts) do
    # Until the first byte of a response arrives, the server may or may
    # not have acted on the request.
    case read_head(conn, opts, @interim, false) do
      {:ok, status, headers, conn} ->
        case read_body(conn, req, status, headers, opts) do
          {:ok, body} ->
            cond do
              req.bytes ->
                {:ok, {status, Enum.map(headers, &shown/1), %Glebe.Bytes{data: body}}}

              String.valid?(body) ->
                {:ok, {status, Enum.map(headers, &shown/1), body}}

              true ->
                {:error, "bad_response", "not_text", "the response body isn't UTF-8 text"}
            end

          {:error, reason, message} ->
            {:error, "bad_response", reason, message}
        end

      {:error, :none, reason, message} ->
        {:error, "maybe_sent", reason, message}

      {:error, reason, message} ->
        {:error, "bad_response", reason, message}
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
        case field(line) do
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

  # A line that starts with a space or tab is obsolete line folding, which
  # we refuse rather than join.
  defp field(line) do
    case Regex.run(~r/\A([!#$%&'*+\-.^_`|~0-9A-Za-z]+):[ \t]*(.*?)[ \t]*\z/s, line) do
      [_, name, value] ->
        if value =~ ~r/[\x00-\x08\x0a-\x1f\x7f]/,
          do: {:error, "malformed", "a response header holds a control character"},
          else: {:ok, {String.downcase(name), value}}

      nil ->
        {:error, "malformed", "a response header line doesn't parse"}
    end
  end

  # Reads the body as RFC 9112 §6.3 frames it.
  defp read_body(conn, req, status, headers, opts) do
    encodings = for {"transfer-encoding", v} <- headers, do: v
    lengths = for {"content-length", v} <- headers, do: v

    cond do
      req.method == "HEAD" or status in [204, 304] ->
        {:ok, ""}

      encodings != [] and lengths != [] ->
        {:error, "malformed", "the response has both Transfer-Encoding and Content-Length"}

      encodings != [] ->
        if encodings |> Enum.join(",") |> String.downcase() |> String.replace([" ", "\t"], "") ==
             "chunked",
           do: read_chunked(conn, req.limit, [], 0, opts),
           else: {:error, "malformed", "the response uses a transfer coding other than chunked"}

      lengths != [] ->
        case content_length(lengths) do
          {:ok, n} when n > req.limit -> too_large(req.limit)
          {:ok, n} -> read_exact(conn, n, opts)
          :error -> {:error, "malformed", "the response's Content-Length is invalid"}
        end

      true ->
        read_to_close(conn, req.limit, opts)
    end
  end

  # Every Content-Length value must be the same decimal number.
  defp content_length(values) do
    values = values |> Enum.flat_map(&String.split(&1, ",")) |> Enum.map(&String.trim/1)

    case Enum.uniq(values) do
      [n] -> if n =~ ~r/\A[0-9]{1,15}\z/, do: {:ok, String.to_integer(n)}, else: :error
      _ -> :error
    end
  end

  defp read_exact(conn, n, opts) do
    if byte_size(conn.buffer) >= n do
      {:ok, binary_part(conn.buffer, 0, n)}
    else
      case recv(conn, opts) do
        {:ok, conn} -> read_exact(conn, n, opts)
        {:error, :closed} -> {:error, "truncated", "the response body ended early"}
        {:error, reason} -> failed(reason, "the response body")
      end
    end
  end

  defp read_to_close(conn, limit, opts) do
    if byte_size(conn.buffer) > limit do
      too_large(limit)
    else
      case recv(conn, opts) do
        {:ok, conn} -> read_to_close(conn, limit, opts)
        {:error, :closed} -> {:ok, conn.buffer}
        {:error, reason} -> failed(reason, "the response body")
      end
    end
  end

  defp read_chunked(conn, limit, acc, size, opts) do
    with {:ok, line, conn} <- chunk_line(conn, opts),
         {:ok, n} <- chunk_size(line) do
      cond do
        n == 0 ->
          case skip_trailers(conn, @trailer_bytes, opts) do
            :ok -> {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary()}
            error -> error
          end

        size + n > limit ->
          too_large(limit)

        true ->
          with {:ok, conn} <- fill(conn, n + 2, opts) do
            <<data::binary-size(n), crlf::binary-size(2), rest::binary>> = conn.buffer

            if crlf == "\r\n",
              do: read_chunked(%{conn | buffer: rest}, limit, [data | acc], size + n, opts),
              else: {:error, "malformed", "a chunk doesn't end with CRLF"}
          end
      end
    end
  end

  defp chunk_line(conn, opts) do
    case read_line(conn, @chunk_line_bytes, opts) do
      {:ok, line, conn} -> {:ok, line, conn}
      {:error, :too_long} -> {:error, "malformed", "a chunk-size line is too long"}
      {:error, :closed} -> {:error, "truncated", "the response body ended early"}
      {:error, reason} -> failed(reason, "the response body")
    end
  end

  # A size has at most 16 hex digits, and its extensions are ignored.
  defp chunk_size(line) do
    case Regex.run(~r/\A([0-9A-Fa-f]{1,16})[ \t]*(;.*)?\z/, line) do
      [_, hex | _] -> {:ok, String.to_integer(hex, 16)}
      nil -> {:error, "malformed", "a chunk-size line doesn't parse"}
    end
  end

  defp skip_trailers(conn, budget, opts) do
    case read_line(conn, max(budget, 0), opts) do
      {:ok, "", _conn} ->
        :ok

      {:ok, line, conn} ->
        skip_trailers(conn, budget - byte_size(line) - 2, opts)

      {:error, :too_long} ->
        {:error, "malformed", "the trailers are over #{@trailer_bytes} bytes"}

      {:error, :closed} ->
        {:error, "truncated", "the response body ended early"}

      {:error, reason} ->
        failed(reason, "the response body")
    end
  end

  defp fill(conn, n, opts) do
    if byte_size(conn.buffer) >= n do
      {:ok, conn}
    else
      case recv(conn, opts) do
        {:ok, conn} -> fill(conn, n, opts)
        {:error, :closed} -> {:error, "truncated", "the response body ended early"}
        {:error, reason} -> failed(reason, "the response body")
      end
    end
  end

  defp too_large(limit),
    do: {:error, "too_large", "the response body is over its limit of #{limit} bytes"}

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
        <<line::binary-size(i), "\n", rest::binary>> = conn.buffer

        case line do
          <<body::binary-size(i - 1), "\r">> ->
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
    case opts.deadline - now() do
      ms when ms > 0 -> {:ok, ms}
      _ -> {:error, "not_sent", "timeout", "the request's deadline passed"}
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp error(sent, reason, message),
    do: %{"kind" => "http", "message" => message, "sent" => sent, "reason" => reason}
end
