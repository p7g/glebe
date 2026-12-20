defmodule Glebe.Listener do
  @moduledoc """
  A native actor that accepts HTTP/1.1 requests on an address the host
  chooses and hands each one to a guest actor.

      {:ok, listener} = Glebe.Listener.start(rt, ip: {127, 0, 0, 1}, port: 8080)

  The host fixes the address when it starts the listener. No message
  changes it, so guest code that holds the reference decides only which
  actor answers.

  Guest code sends it these messages, or calls the functions of the
  library module `glebe/listener`, which send them:

    * `(:serve, handler, options)` - hands every request from now on to
      the reference `handler`, or to none when `handler` is nil, and
      returns nil. `options` is a map with any of `"limit"`, the most
      bytes of request body to accept (from 0 to the host's
      `:max_body`, which is the default), and `"deadline"`, the seconds
      the handler has to respond (more than 0 and at most the host's
      `:max_deadline`, which is the default).
    * `(:address,)` - returns `(ip, port)`, the address the listener is
      bound to, with `ip` as text.

  ## Requests

  The listener sends the handler `(:request, req, respond)` with `call`.
  `req` is a map:

    * `"method"` - the method as sent, such as `"GET"`.
    * `"path"` - the path of the request target, as sent: it starts with
      `/` and is still percent-encoded (`URL.decode` decodes it).
    * `"query"` - the text after the first `?`, or `""`
      (`URL.decode_form` decodes it).
    * `"headers"` - a list of `(name, value)` tuples in the order they
      arrived, names lowercase.
    * `"body"` - the body as bytes, empty when there is none.

  The handler responds in one of two ways:

    * It returns `(status, headers, body)`. `status` is an integer from
      200 to 599, `headers` a map from name to value or a list of
      `(name, value)` tuples, and `body` a string, bytes or nil.
    * It returns nil, and it or any actor it passes `respond` to later
      calls `(:respond, status, headers, body)` on `respond`, which
      returns nil. That lets one actor route requests to others and go
      on to the next request at once.

  A response may not set `Content-Length`, `Transfer-Encoding`,
  `Connection`, `Date` or the other fields that frame a message or
  belong to one hop: the listener writes them. A malformed response
  raises `type` in the actor that responds; one returned from the
  handler is answered with 500. Only the first response counts. A later
  `(:respond, ...)`, or one after the request has ended, raises
  `request_ended`.

  ## Limits and failures

  The listener answers some requests itself, without the handler:

    * 400 for a request it can't parse, 431 for a head over 64 KiB or
      with more than 100 fields, 501 for a transfer coding other than
      chunked, 505 for a version other than HTTP/1.0 and 1.1, and 408
      for a head and body that don't arrive within `:read_timeout`.
    * 413 for a body over the limit. A `Content-Length` over it is
      refused before any of the body is read, and a chunked body as soon
      as it passes the limit, so the body never reaches guest code.
    * 503 when no handler is set, when the handler has ended or its
      reference was revoked, and when `:max_connections` connections are
      open.
    * 504 when no response comes within the deadline.
    * 500 when the handler raises, or returns something that isn't a
      response or nil.

  Each failure of the handler other than a timeout goes where the
  runtime's unhandled errors go, with reason `:request_failed` and the
  request's method and path as the message.

  ## Connections

  Each connection runs in a process of its own, and requests on it are
  read one after another. A connection carries further requests unless
  the client asks to close it or the listener answered with an error of
  its own; between requests it waits up to `:idle` seconds. Streaming
  bodies and protocol upgrades such as WebSocket aren't supported.

  ## Fuel

  The listener's work costs guest code no fuel. A request reaches the
  handler as a message from the host, which the handler doesn't pay
  for, and the body crosses as one bytes value without a copy. The
  response costs the actor that sends it what any reply or message
  costs: the `message` price for each value it holds, with a bytes or
  string body counting as one value.
  """

  @behaviour Glebe.Native

  alias Glebe.{Native, Runtime}
  alias Glebe.Listener.{Connection, Response}

  # Milliseconds to wait for a port another listener still holds.
  @bind_wait 2000

  @defaults [
    ip: {127, 0, 0, 1},
    port: 0,
    max_body: 1024 * 1024,
    max_deadline: 60,
    read_timeout: 30,
    idle: 120,
    max_connections: 64
  ]

  @doc """
  Starts a listener in the runtime `rt`. Returns what
  `Glebe.Native.start/3` returns, with a `type` error for an option that
  isn't valid and a `listen` error when the address can't be bound. A
  port in use is tried again for up to 2 seconds first, since a runtime
  that just stopped may not yet have closed its listener. Its options:

    * `:ip` - the address to bind, an IPv4 or IPv6 tuple.
      `{127, 0, 0, 1}` by default.
    * `:port` - the port, or 0 for one the system picks (see
      `address/1`). 0 by default.
    * `:max_body` - the largest body limit `serve` may set, and its
      default, in bytes. 1 MiB by default.
    * `:max_deadline` - the longest deadline `serve` may set, and its
      default, in seconds. 60 by default.
    * `:read_timeout` - the seconds a request's head and body have to
      arrive once it starts. 30 by default.
    * `:idle` - the seconds a connection waits for its next request. 120
      by default, longer than the 90 seconds a Go HTTP client such as
      tailscaled keeps an idle connection, so the client closes first.
    * `:max_connections` - the connections open at once. 64 by default.
  """
  def start(rt, opts \\ []) do
    config = Runtime.native_config(rt)
    Native.start(rt, __MODULE__, Keyword.put(opts, :runtime, config))
  end

  @doc "Returns `{ip, port}`, the address the listener `ref` is bound to."
  def address(%Glebe.Ref{pid: pid}) do
    send(pid, {:glebe_listener_address, self()})

    receive do
      {:glebe_listener_address, address} -> address
    after
      5000 -> exit(:timeout)
    end
  end

  @impl Native
  def init(opts) do
    {runtime, opts} = Keyword.pop!(opts, :runtime)
    opts = Keyword.merge(@defaults, opts)

    with :ok <- check(opts),
         {:ok, socket} <- listen(opts[:ip], opts[:port]) do
      {:ok, {ip, port}} = :inet.sockname(socket)

      conn_config = %{
        read_timeout: seconds(opts[:read_timeout]),
        idle: seconds(opts[:idle]),
        max: runtime.message,
        context: %{
          name: inspect(__MODULE__),
          version: nil,
          errors: runtime.errors,
          pid: self()
        }
      }

      listener = self()
      max = opts[:max_connections]
      spawn_link(fn -> accept(socket, listener, conn_config, max, 0) end)

      {:ok,
       %{
         socket: socket,
         address: {ip, port},
         handler: nil,
         limit: opts[:max_body],
         deadline: seconds(opts[:max_deadline]),
         max_body: opts[:max_body],
         max_deadline: opts[:max_deadline],
         open: %{},
         conns: %{}
       }}
    end
  end

  @impl Native
  def references(state), do: state.handler

  @impl Native
  def describe do
    %{
      "name" => "Listener",
      "doc" =>
        "Accepts HTTP requests on an address the host chose and hands each to one actor. " <>
          "The module glebe/listener wraps these messages.",
      "handlers" => [
        %{
          "name" => "serve",
          "params" => ["handler", "options"],
          "doc" =>
            "Hands every request to `handler` as (:request, req, respond), or to none when it " <>
              "is nil. `options` may set \"limit\", the most body bytes, and \"deadline\", " <>
              "the seconds to respond."
        },
        %{
          "name" => "address",
          "params" => [],
          "doc" => "Returns (ip, port), the address the listener is bound to."
        },
        %{
          "name" => "respond",
          "params" => ["status", "headers", "body"],
          "doc" =>
            "Through a request's `respond` reference only: answers that request. Returns nil."
        }
      ]
    }
  end

  @impl Native
  def handle_message(message, from, state) do
    case Native.facet(from) do
      nil -> listener_message(message, state)
      {:respond, tag} -> respond_message(message, tag, state)
    end
  end

  defp listener_message({:serve, handler, options}, state)
       when is_nil(handler) or is_struct(handler, Glebe.Ref) do
    case serve_options(options, state) do
      {:ok, limit, deadline} ->
        {:reply, nil, %{state | handler: handler, limit: limit, deadline: deadline}}

      {:error, message} ->
        {:error, type(message), state}
    end
  end

  defp listener_message({:serve, _, _}, state),
    do: {:error, type("(:serve, handler, options) takes a reference or nil"), state}

  defp listener_message({:address}, state) do
    {ip, port} = state.address
    {:reply, {to_string(:inet.ntoa(ip)), port}, state}
  end

  defp listener_message(_message, state) do
    {:error, no_handler("a listener takes (:serve, handler, options) and (:address,)"), state}
  end

  defp respond_message({:respond, status, headers, body}, tag, state) do
    case Map.fetch(state.open, tag) do
      {:ok, conn} ->
        case Response.new({status, headers, body}) do
          {:ok, response} ->
            send(conn, {:glebe_listener_response, tag, response})
            {:reply, nil, %{state | open: Map.delete(state.open, tag)}}

          {:error, message} ->
            {:error, type(message), state}
        end

      :error ->
        {:error,
         %{
           "kind" => "request_ended",
           "message" => "the request already has its response, or has ended"
         }, state}
    end
  end

  defp respond_message(_message, _tag, state),
    do: {:error, no_handler("a respond reference takes (:respond, status, headers, body)"), state}

  defp serve_options(options, state) when is_map(options) do
    limit = Map.get(options, "limit", state.max_body)
    deadline = Map.get(options, "deadline", state.max_deadline)

    cond do
      Map.keys(options) -- ["limit", "deadline"] != [] ->
        {:error, "serve's options take only \"limit\" and \"deadline\""}

      not (is_integer(limit) and limit >= 0 and limit <= state.max_body) ->
        {:error, "a limit is an integer from 0 to #{state.max_body}"}

      not (is_number(deadline) and deadline > 0 and deadline <= state.max_deadline) ->
        {:error, "a deadline is a number of seconds above 0 and at most #{state.max_deadline}"}

      true ->
        {:ok, limit, seconds(deadline)}
    end
  end

  defp serve_options(_options, _state), do: {:error, "serve's options are a map"}

  @impl Native
  def handle_info({:glebe_listener_open, conn, tag}, state) do
    case state.handler do
      nil ->
        send(conn, {:glebe_listener_opened, tag, nil})
        {:noreply, state}

      handler ->
        # Each request gets its own respond reference, which reaches
        # only it.
        respond = Native.facet_ref({:respond, tag})
        send(conn, {:glebe_listener_opened, tag, {handler, respond, state.limit, state.deadline}})

        conns =
          if Map.has_key?(state.conns, conn),
            do: state.conns,
            else: Map.put(state.conns, conn, Process.monitor(conn))

        {:noreply, %{state | open: Map.put(state.open, tag, conn), conns: conns}}
    end
  end

  def handle_info({:glebe_listener_close, conn, tag}, state) do
    send(conn, {:glebe_listener_closed, tag, not Map.has_key?(state.open, tag)})
    {:noreply, %{state | open: Map.delete(state.open, tag)}}
  end

  def handle_info({:glebe_listener_address, pid}, state) do
    send(pid, {:glebe_listener_address, state.address})
    {:noreply, state}
  end

  def handle_info({:DOWN, _monitor, :process, pid, _reason}, state)
      when is_map_key(state.conns, pid) do
    open = for {tag, conn} <- state.open, conn != pid, into: %{}, do: {tag, conn}
    {:noreply, %{state | open: open, conns: Map.delete(state.conns, pid)}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # ---------------------------------------------------------------------
  # Accepting

  # A runtime that stops ends its actors after it returns, so a host that
  # starts a new runtime at once may find the old listener still holding
  # its port. Try again for a short while before giving up.
  defp listen(ip, port, waited \\ 0) do
    family = if tuple_size(ip) == 8, do: [:inet6], else: []

    options =
      family ++
        [
          :binary,
          ip: ip,
          active: false,
          packet: :raw,
          reuseaddr: true,
          backlog: 128,
          nodelay: true,
          send_timeout: 30_000,
          send_timeout_close: true
        ]

    case :gen_tcp.listen(port, options) do
      {:ok, socket} ->
        {:ok, socket}

      {:error, :eaddrinuse} when port != 0 and waited < @bind_wait ->
        Process.sleep(50)
        listen(ip, port, waited + 50)

      {:error, reason} ->
        {:error,
         %{
           "kind" => "listen",
           "message" => "can't listen on #{:inet.ntoa(ip)} port #{port}: #{reason}"
         }}
    end
  end

  # Accepts connections until the listening socket closes, which it does
  # when the listener's process ends. Counts the open connections by
  # monitoring each.
  defp accept(socket, listener, config, max, open) do
    case :gen_tcp.accept(socket) do
      {:ok, client} ->
        open = ended(open)

        if open >= max do
          refuse(client)
          accept(socket, listener, config, max, open)
        else
          {pid, _monitor} = spawn_monitor(Connection, :run, [listener, config])

          case :gen_tcp.controlling_process(client, pid) do
            :ok -> send(pid, {:go, client})
            {:error, _} -> :gen_tcp.close(client)
          end

          accept(socket, listener, config, max, open + 1)
        end

      {:error, :closed} ->
        :ok

      {:error, _reason} ->
        # Such as running out of file descriptors: wait, and go on.
        Process.sleep(100)
        accept(socket, listener, config, max, ended(open))
    end
  end

  # Returns `open` less the connections that have ended.
  defp ended(open) do
    receive do
      {:DOWN, _, :process, _, _} -> ended(open - 1)
    after
      0 -> open
    end
  end

  # Answers a connection over the limit with 503 in a process of its own,
  # so a slow client can't hold up accepting.
  defp refuse(client) do
    pid =
      spawn(fn ->
        receive do
          :go -> Connection.refuse(client, Response.plain(503, "the server is busy"))
        end
      end)

    case :gen_tcp.controlling_process(client, pid) do
      :ok -> send(pid, :go)
      {:error, _} -> :gen_tcp.close(client)
    end
  end

  # ---------------------------------------------------------------------
  # Options

  defp check(opts) do
    cond do
      not ip?(opts[:ip]) ->
        {:error, type(":ip is an IPv4 or IPv6 address tuple")}

      not (is_integer(opts[:port]) and opts[:port] in 0..65_535) ->
        {:error, type(":port is an integer from 0 to 65535")}

      not (is_integer(opts[:max_body]) and opts[:max_body] >= 0) ->
        {:error, type(":max_body is a number of bytes")}

      not Enum.all?(
        [:max_deadline, :read_timeout, :idle],
        &(is_number(opts[&1]) and opts[&1] > 0)
      ) ->
        {:error, type(":max_deadline, :read_timeout and :idle are seconds above 0")}

      not (is_integer(opts[:max_connections]) and opts[:max_connections] > 0) ->
        {:error, type(":max_connections is a positive integer")}

      true ->
        :ok
    end
  end

  defp ip?(ip) when is_tuple(ip) and tuple_size(ip) in [4, 8],
    do: is_list(:inet.ntoa(ip))

  defp ip?(_), do: false

  defp seconds(s), do: round(s * 1000)

  defp type(message), do: %{"kind" => "type", "message" => message}
  defp no_handler(message), do: %{"kind" => "no_handler", "message" => message}
end
