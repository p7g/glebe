defmodule Glebe.Listener.Connection do
  @moduledoc false
  # One accepted connection of a `Glebe.Listener`: reads HTTP/1.1
  # requests one after another, hands each to the listener's handler, and
  # writes the response. Runs in a process of its own, which ends with the
  # connection.
  #
  # Talks to the listener's process with these messages:
  #
  #   {:glebe_listener_open, conn, tag}                 conn -> listener
  #   {:glebe_listener_opened, tag, nil | serving}      listener -> conn
  #   {:glebe_listener_response, tag, response}         listener -> conn
  #   {:glebe_listener_close, conn, tag}                conn -> listener
  #   {:glebe_listener_closed, tag, answered}           listener -> conn
  #
  # `serving` is `{handler, respond, limit, deadline_ms}`. A request is
  # open from `opened` until `close`, and the listener forwards at most
  # one response for it. `closed` says whether one was forwarded, and
  # since the listener sends it after the response, the response is then
  # already in this process's mailbox.

  alias Glebe.{Actor, Heap, Value}
  alias Glebe.Listener.Response

  @head_bytes 64 * 1024
  @fields 100
  @chunk_line_bytes 1024
  @trailer_bytes 8 * 1024
  # After refusing a request whose body it didn't read, the listener
  # reads and drops what the client still sends for this long before
  # closing, so the client sees the response rather than a reset.
  @linger_ms 1000
  @linger_bytes 1024 * 1024

  @doc """
  Runs a connection for the listener `listener` with `config`, once the
  acceptor hands over the socket with `{:go, socket}`.
  """
  def run(listener, config) do
    monitor = Process.monitor(listener)

    receive do
      {:go, socket} ->
        loop(%{
          socket: socket,
          buffer: <<>>,
          listener: listener,
          monitor: monitor,
          config: config
        })
    after
      5000 -> :ok
    end
  end

  @doc "Writes `response` to `socket` and closes it, letting the client read it first."
  def refuse(socket, response) do
    _ = :gen_tcp.send(socket, Response.encode(response, "GET", true))
    linger(%{socket: socket, buffer: <<>>, monitor: nil})
  end

  # ---------------------------------------------------------------------
  # Requests

  defp loop(c) do
    case wait_for_request(c) do
      {:ok, c} ->
        case request(c) do
          {:keep, c} -> loop(c)
          :close -> :gen_tcp.close(c.socket)
          :linger -> linger(c)
        end

      :closed ->
        :gen_tcp.close(c.socket)
    end
  end

  # Waits up to the idle time for the first byte of a request. Clients
  # may send an empty line or two before a request (RFC 9112 §2.2).
  defp wait_for_request(c) do
    c = %{c | buffer: skip_empty_lines(c.buffer)}

    if c.buffer != <<>> and c.buffer != "\r" do
      {:ok, c}
    else
      case recv(c, now() + c.config.idle) do
        {:ok, c} -> wait_for_request(c)
        {:error, _} -> :closed
      end
    end
  end

  defp skip_empty_lines(<<"\r\n", rest::binary>>), do: skip_empty_lines(rest)
  defp skip_empty_lines(buffer), do: buffer

  # Reads, delivers and answers one request. Returns `{:keep, c}` when
  # the connection can carry another, `:close`, or `:linger` when the
  # client may still be sending a body the listener didn't read.
  defp request(c) do
    until = now() + c.config.read_timeout

    with {:ok, head, c} <- read_head(c, until),
         {:ok, req} <- parse_head(head),
         {:ok, framing} <- framing(req) do
      open(c, req, framing, until)
    else
      {:error, :closed} -> :close
      {:error, :listener} -> :close
      {:error, :timeout} -> fail(c, 408, "the request didn't arrive in time")
      {:error, status, text} -> fail(c, status, text)
    end
  end

  defp open(c, req, framing, until) do
    tag = make_ref()
    send(c.listener, {:glebe_listener_open, self(), tag})

    receive do
      {:glebe_listener_opened, ^tag, nil} ->
        fail(c, 503, "nothing serves this address")

      {:glebe_listener_opened, ^tag, serving} ->
        read_and_deliver(c, req, framing, until, tag, serving)

      {:DOWN, monitor, :process, _, _} when monitor == c.monitor ->
        fail(c, 503, "nothing serves this address")
    end
  end

  defp read_and_deliver(c, req, framing, until, tag, {_, _, limit, _} = serving) do
    result =
      with :ok <- within_limit(framing, limit),
           :ok <- continue(c, req, framing) do
        read_body(c, framing, limit, until)
      end

    case result do
      {:ok, body, c} ->
        response = deliver(c, Map.put(req, :body, body), tag, serving)
        write(c, response, req.method, close?(req))

      error ->
        _ = finish(c, tag)

        case error do
          {:error, :closed} -> :close
          {:error, :listener} -> :close
          {:error, :timeout} -> fail(c, 408, "the request didn't arrive in time")
          {:error, status, text} -> fail(c, status, text)
        end
    end
  end

  defp within_limit({:length, n}, limit) when n > limit,
    do: {:error, 413, "the request body is over #{limit} bytes"}

  defp within_limit(_framing, _limit), do: :ok

  # Tells a client that waits before sending its body to go on (RFC 9110
  # §10.1.1). A body already in the buffer means it didn't wait.
  defp continue(c, req, framing) do
    case Enum.find_value(req.headers, fn {name, value} -> name == "expect" && value end) do
      nil ->
        :ok

      value ->
        cond do
          String.downcase(value) != "100-continue" ->
            {:error, 417, "the only expectation the listener meets is 100-continue"}

          req.version == "1.1" and framing != :none and c.buffer == <<>> ->
            _ = :gen_tcp.send(c.socket, "HTTP/1.1 100 Continue\r\n\r\n")
            :ok

          true ->
            :ok
        end
    end
  end

  # Hands the request to the handler and returns the response to write.
  defp deliver(c, req, tag, {handler, respond, _limit, deadline}) do
    until = now() + deadline

    message =
      {:request,
       %{
         "method" => req.method,
         "path" => req.path,
         "query" => req.query,
         "headers" => req.headers,
         "body" => %Glebe.Bytes{data: req.body}
       }, respond}

    case Actor.call(handler, message, deadline, c.config.max) do
      {:ok, nil} ->
        await(c, tag, until)

      {:ok, value} ->
        case {finish(c, tag), Response.new(value)} do
          {{:answered, response}, _} ->
            response

          {:closed, {:ok, response}} ->
            response

          {:closed, {:error, problem}} ->
            report(c, req, %{
              "kind" => "type",
              "message" => "the handler returned a value that isn't a response: " <> problem
            })

            Response.plain(500, "the server failed to answer")
        end

      {:error, error} ->
        case finish(c, tag) do
          {:answered, response} ->
            response

          :closed ->
            if error["kind"] != "timeout", do: report(c, req, error)
            failed(error["kind"])
        end
    end
  end

  # Waits until `until` for the handler, or an actor it passed `respond`
  # to, to respond.
  defp await(c, tag, until) do
    receive do
      {:glebe_listener_response, ^tag, response} -> response
    after
      max(until - now(), 0) ->
        case finish(c, tag) do
          {:answered, response} -> response
          :closed -> failed("timeout")
        end
    end
  end

  defp failed("timeout"), do: Response.plain(504, "the server didn't answer in time")

  defp failed(kind) when kind in ["stopped", "revoked", "disconnected", "memory", "cpu"],
    do: Response.plain(503, "the server is unavailable")

  defp failed(_kind), do: Response.plain(500, "the server failed to answer")

  # Closes the request `tag` at the listener. Returns
  # `{:answered, response}` when a response came through `respond`
  # first, else `:closed`.
  defp finish(c, tag) do
    send(c.listener, {:glebe_listener_close, self(), tag})

    receive do
      {:glebe_listener_closed, ^tag, false} ->
        :closed

      {:glebe_listener_closed, ^tag, true} ->
        receive do
          {:glebe_listener_response, ^tag, response} -> {:answered, response}
        end

      {:DOWN, monitor, :process, _, _} when monitor == c.monitor ->
        receive do
          {:glebe_listener_response, ^tag, response} -> {:answered, response}
        after
          0 -> :closed
        end
    end
  end

  # Sends the handler's failure to where the runtime's unhandled errors
  # go, naming the request by method and path only.
  defp report(c, req, error) do
    packed = fn term ->
      Heap.scratch(fn ->
        {value, heap} = Value.from_elixir(term, Heap.new())
        {packed, _count} = Value.pack(value, heap, c.config.max)
        packed
      end)
    end

    error = Map.take(error, ["kind", "message"])
    message = {:request, %{"method" => req.method, "path" => req.path}}
    Actor.unhandled(c.config.context, packed.(error), packed.(message), :request_failed)
  catch
    {:glebe_error, _kind, _message} -> :ok
  end

  defp close?(req) do
    connection =
      for {"connection", value} <- req.headers,
          token <- String.split(value, ","),
          do: token |> String.trim() |> String.downcase()

    cond do
      "close" in connection -> true
      req.version == "1.0" -> "keep-alive" not in connection
      true -> false
    end
  end

  defp fail(c, status, text) do
    write(c, Response.plain(status, text), "GET", true)
    :linger
  end

  defp write(c, response, method, close) do
    case :gen_tcp.send(c.socket, Response.encode(response, method, close)) do
      :ok when close -> :linger
      :ok -> {:keep, c}
      {:error, _} -> :close
    end
  end

  # Stops sending, and reads what the client still sends for a moment,
  # so that closing doesn't reset the connection before the client reads
  # the response.
  defp linger(c) do
    _ = :gen_tcp.shutdown(c.socket, :write)
    drain(c, now() + @linger_ms, 0)
    :gen_tcp.close(c.socket)
  end

  defp drain(c, until, read) when read < @linger_bytes do
    case recv(%{c | buffer: <<>>}, until) do
      {:ok, c} -> drain(c, until, read + byte_size(c.buffer))
      {:error, _} -> :ok
    end
  end

  defp drain(_c, _until, _read), do: :ok

  # ---------------------------------------------------------------------
  # Parsing

  defp read_head(c, until) do
    case :binary.match(c.buffer, "\r\n\r\n") do
      {i, 4} when i + 4 <= @head_bytes ->
        <<head::binary-size(i), "\r\n\r\n", rest::binary>> = c.buffer
        {:ok, head, %{c | buffer: rest}}

      {_, 4} ->
        {:error, 431, "the request head is over #{@head_bytes} bytes"}

      :nomatch when byte_size(c.buffer) >= @head_bytes ->
        {:error, 431, "the request head is over #{@head_bytes} bytes"}

      :nomatch ->
        with {:ok, c} <- recv(c, until), do: read_head(c, until)
    end
  end

  # Returns `{:ok, req}` with `:method`, `:path`, `:query`, `:version` and
  # `:headers`, lowercase names in arrival order.
  defp parse_head(head) do
    [line | fields] = :binary.split(head, "\r\n", [:global])

    with {:ok, method, target, version} <- request_line(line),
         {:ok, path, query} <- target(target),
         {:ok, headers} <- fields(fields),
         :ok <- host(version, headers) do
      {:ok, %{method: method, path: path, query: query, version: version, headers: headers}}
    end
  end

  defp request_line(line) do
    case Regex.run(
           ~r/\A([!#$%&'*+\-.^_`|~0-9A-Za-z]+) ([\x21-\x7e]+) HTTP\/([0-9]\.[0-9])\z/,
           line
         ) do
      [_, method, target, version] when version in ["1.0", "1.1"] ->
        {:ok, method, target, version}

      [_, _, _, _] ->
        {:error, 505, "the listener speaks HTTP/1.1"}

      nil ->
        {:error, 400, "the request line doesn't parse"}
    end
  end

  # Only the origin form, as a proxy in front of the listener sends it.
  defp target("/" <> _ = target) do
    case :binary.split(target, "?") do
      [path, query] -> {:ok, path, query}
      [path] -> {:ok, path, ""}
    end
  end

  defp target(_), do: {:error, 400, "the request target isn't a path"}

  defp fields(lines) when length(lines) > @fields,
    do: {:error, 431, "the request has more than #{@fields} header fields"}

  defp fields(lines) do
    Enum.reduce_while(lines, {:ok, []}, fn line, {:ok, acc} ->
      case field(line) do
        {:ok, field} -> {:cont, {:ok, [field | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  # A line that starts with a space or tab is obsolete line folding, which
  # we refuse rather than join. A bare CR or LF is a control character.
  defp field(line) do
    case Regex.run(~r/\A([!#$%&'*+\-.^_`|~0-9A-Za-z]+):[ \t]*(.*?)[ \t]*\z/s, line) do
      [_, name, value] ->
        cond do
          value =~ ~r/[\x00-\x08\x0a-\x1f\x7f]/ ->
            {:error, 400, "a request header holds a control character"}

          not String.valid?(value) ->
            {:error, 400, "a request header value isn't UTF-8"}

          true ->
            {:ok, {String.downcase(name), value}}
        end

      nil ->
        {:error, 400, "a request header line doesn't parse"}
    end
  end

  # HTTP/1.1 requires exactly one Host (RFC 9112 §3.2).
  defp host("1.1", headers) do
    case Enum.count(headers, fn {name, _} -> name == "host" end) do
      1 -> :ok
      _ -> {:error, 400, "an HTTP/1.1 request has exactly one Host header"}
    end
  end

  defp host(_version, _headers), do: :ok

  # Returns how the body is framed (RFC 9112 §6.3): `{:length, n}`,
  # `:chunked` or `:none`.
  defp framing(req) do
    encodings = for {"transfer-encoding", v} <- req.headers, do: v
    lengths = for {"content-length", v} <- req.headers, do: v

    cond do
      encodings != [] and lengths != [] ->
        {:error, 400, "the request has both Transfer-Encoding and Content-Length"}

      encodings != [] and req.version == "1.0" ->
        {:error, 400, "an HTTP/1.0 request has no Transfer-Encoding"}

      encodings != [] ->
        if encodings |> Enum.join(",") |> String.downcase() |> String.replace([" ", "\t"], "") ==
             "chunked",
           do: {:ok, :chunked},
           else: {:error, 501, "the listener takes no transfer coding other than chunked"}

      lengths != [] ->
        case content_length(lengths) do
          {:ok, 0} -> {:ok, :none}
          {:ok, n} -> {:ok, {:length, n}}
          :error -> {:error, 400, "the request's Content-Length is invalid"}
        end

      true ->
        {:ok, :none}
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

  defp read_body(c, :none, _limit, _until), do: {:ok, <<>>, c}

  defp read_body(c, {:length, n}, _limit, until) do
    if byte_size(c.buffer) >= n do
      <<body::binary-size(n), rest::binary>> = c.buffer
      {:ok, body, %{c | buffer: rest}}
    else
      with {:ok, c} <- recv(c, until), do: read_body(c, {:length, n}, nil, until)
    end
  end

  defp read_body(c, :chunked, limit, until), do: read_chunked(c, limit, until, [], 0)

  defp read_chunked(c, limit, until, acc, size) do
    with {:ok, line, c} <- read_line(c, @chunk_line_bytes, until),
         {:ok, n} <- chunk_size(line) do
      cond do
        n == 0 ->
          with {:ok, c} <- skip_trailers(c, @trailer_bytes, until) do
            {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary(), c}
          end

        size + n > limit ->
          {:error, 413, "the request body is over #{limit} bytes"}

        true ->
          with {:ok, c} <- fill(c, n + 2, until) do
            case c.buffer do
              <<data::binary-size(n), "\r\n", rest::binary>> ->
                read_chunked(%{c | buffer: rest}, limit, until, [data | acc], size + n)

              _ ->
                {:error, 400, "a chunk doesn't end with CRLF"}
            end
          end
      end
    end
  end

  # A size has at most 16 hex digits, and its extensions are ignored.
  defp chunk_size(line) do
    case Regex.run(~r/\A([0-9A-Fa-f]{1,16})[ \t]*(;.*)?\z/, line) do
      [_, hex | _] -> {:ok, String.to_integer(hex, 16)}
      nil -> {:error, 400, "a chunk-size line doesn't parse"}
    end
  end

  defp skip_trailers(c, budget, until) do
    case read_line(c, max(budget, 0), until) do
      {:ok, "", c} -> {:ok, c}
      {:ok, line, c} -> skip_trailers(c, budget - byte_size(line) - 2, until)
      error -> error
    end
  end

  defp fill(c, n, until) do
    if byte_size(c.buffer) >= n do
      {:ok, c}
    else
      with {:ok, c} <- recv(c, until), do: fill(c, n, until)
    end
  end

  # Returns `{:ok, line, c}` without its CRLF. A line over `max` bytes, or
  # one ended by a bare LF or holding a bare CR, is malformed.
  defp read_line(c, max, until) do
    case :binary.match(c.buffer, "\n") do
      {i, 1} when i <= max + 1 ->
        <<line::binary-size(i), "\n", rest::binary>> = c.buffer

        case line do
          <<body::binary-size(i - 1), "\r">> ->
            if String.contains?(body, "\r"),
              do: {:error, 400, "a line of the request holds a bare CR"},
              else: {:ok, body, %{c | buffer: rest}}

          _ ->
            {:error, 400, "a line of the request ends with a bare LF"}
        end

      {_, 1} ->
        {:error, 400, "a line of the request body's framing is too long"}

      :nomatch when byte_size(c.buffer) > max + 1 ->
        {:error, 400, "a line of the request body's framing is too long"}

      :nomatch ->
        with {:ok, c} <- recv(c, until), do: read_line(c, max, until)
    end
  end

  # ---------------------------------------------------------------------
  # Socket

  # Reads more bytes into the buffer, waiting until `until` at most.
  # Returns `{:ok, c}`, or `{:error, reason}` with `:timeout`, `:closed`,
  # or `:listener` when the listener has ended.
  defp recv(c, until) do
    wait = until - now()
    socket = c.socket
    monitor = c.monitor

    cond do
      wait <= 0 ->
        {:error, :timeout}

      :inet.setopts(socket, active: :once) != :ok ->
        {:error, :closed}

      true ->
        receive do
          {:tcp, ^socket, data} -> {:ok, %{c | buffer: c.buffer <> data}}
          {:tcp_closed, ^socket} -> {:error, :closed}
          {:tcp_error, ^socket, _} -> {:error, :closed}
          {:DOWN, ^monitor, :process, _, _} -> {:error, :listener}
        after
          wait -> {:error, :timeout}
        end
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
