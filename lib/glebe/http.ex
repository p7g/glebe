defmodule Glebe.HTTP do
  @moduledoc """
  A native actor that sends HTTP requests, to the places its scope
  allows.

      {:ok, http} =
        Glebe.HTTP.start(rt,
          credentials: %{"https://api.example.com" => %{"x-api-key" => key}}
        )

  ## Scope

  The address policy is the host's option `:addresses` (see
  `Glebe.HTTP.Address`). The host resolves once, and the client
  connects only to the addresses that passed, so a name can't resolve
  to one address for the check and another for the connection.

  ## Bound credentials

  The host can bind header fields to an origin with the option
  `:credentials`, a map from origin to a map from field name to value.
  The client adds them to every request for that origin, in place of any
  field of the same name the guest wrote, and to no other request, so a
  redirect to another origin doesn't carry them. Guest code never holds
  them: they live in the actor's state, which `inspect` shows as
  redacted, and no error quotes them.

  ## Unix sockets

  The host can send an origin's requests to a Unix socket instead of
  the network, with the option `:unix_sockets`, a map from `http`
  origin to the socket's path:

      Glebe.HTTP.start(rt,
        addresses: [],
        unix_sockets: %{"http://local-tailscaled.sock" => "/var/run/tailscale/tailscaled.sock"}
      )

  A request to such an origin connects to its socket and sends the
  origin's host in `Host`; the host is never resolved, and the address
  policy doesn't apply to it. Every reference to the actor whose scope
  allows the origin reaches the socket, and so does a redirect to the
  origin. To grant guest code the socket alone, start the client with an
  address policy that allows nothing else, as above, and grant a
  reference scoped to the socket's origin.

  ## Secrets

  The client opens a header's secrets only for an origin every one of
  them is bound to. A secret no longer held, because the runtime of its
  `Glebe.Secrets` stopped, fails the request as an unbound one does. No
  error quotes a secret's value, and a message about a refused header
  names the header but never quotes its value.

  The actor handles each request in a process of its own, so a slow
  server delays only its own caller. A `call` that waits for a request
  should have a deadline longer than the request's.

  ## Streams

  `(:stream, req, target)` makes the same checks as `(:request, req)`, on
  every hop, and starts a native actor for the response's body,
  `Glebe.HTTP.Stream`, which owns the connection. It counts as a request
  in flight until it ends.
  """

  use Glebe.Native,
    path: "glebe/http",
    doc: """
    Sends HTTP requests to the origins its scope allows. Guest code
    reaches it through the functions of the library module glebe/http,
    whose docs describe requests, scopes and errors.
    """,
    handlers: [
      {"request(req)", "Sends a request; see `Http.request`."},
      {"stream(req, target)",
       "Sends a request and hands its body to `target` in chunks; see `Http.stream`."},
      {"scope(origin)", "Returns a reference with a narrower scope; see `Http.scope`."}
    ]

  alias Glebe.HTTP.{Address, Client, Request, Stream}
  alias Glebe.{Native, Ref, Runtime}

  defmodule Credentials do
    @moduledoc false
    # Header fields bound to origins. `inspect` never shows them, so a
    # crash report or `:sys.get_state` doesn't print a key.
    defstruct by_origin: %{}

    defimpl Inspect do
      def inspect(_credentials, _opts), do: "#Glebe.HTTP.Credentials<redacted>"
    end
  end

  @defaults [
    addresses: [:public],
    credentials: %{},
    unix_sockets: %{},
    max_body: 16 * 1024 * 1024,
    max_deadline: 600,
    stall: 30,
    max_stall: 600,
    max_requests: 16
  ]

  @doc """
  Starts an HTTP client in the runtime `rt`. Returns what
  `Glebe.Native.start/3` returns, with a `type` error for an option that
  isn't valid. Its options:

    * `:addresses` - the address policy, a list of `:public` and CIDR
      ranges (`Glebe.HTTP.Address`). `[:public]` by default.
    * `:credentials` - a map from origin text to a map from header name
      to value, added to that origin's requests. None by default.
    * `:unix_sockets` - a map from `http` origin text to the path of a
      Unix socket that the origin's requests connect to. None by
      default.
    * `:max_body` - the largest `"limit"` a request may name, in bytes.
      16 MiB by default.
    * `:max_deadline` - the longest `"deadline"`, in seconds. 600 by
      default.
    * `:stall` - seconds without a byte moving before a request fails,
      for a request that names no `"stall"` of its own. 30 by default.
    * `:max_stall` - the longest `"stall"` a request may name, in
      seconds. 600 by default.
    * `:max_requests` - requests in flight at once, open streams
      included; one more fails with reason `"busy"`. 16 by default.
    * `:cacerts` - the CA certificates to trust, as `:ssl` takes them,
      or a zero-arity function that returns `{:ok, cacerts}` or
      `{:error, message}`, called only when a TLS connection opens. The
      system's, from `Glebe.Net.CACerts.get/0`, by default, so a
      reference that makes no TLS connection never loads them.
    * `:resolver` - a function that resolves names, as `Glebe.Net.resolve/3`
      takes it. For tests.
  """
  def start(rt, opts \\ []) do
    max = Runtime.limits(rt).message
    Native.start(rt, __MODULE__, [runtime: rt, max: max] ++ opts)
  end

  @impl Native
  def init(opts) do
    opts = Keyword.merge(@defaults, opts)

    with {:ok, policy} <- wrap(Address.policy(opts[:addresses])),
         {:ok, credentials} <- credentials(opts[:credentials]),
         {:ok, unix_sockets} <- unix_sockets(opts[:unix_sockets]),
         :ok <- positive(opts, [:max_body, :max_deadline, :stall, :max_stall, :max_requests]) do
      {:ok,
       %{
         runtime: opts[:runtime],
         max: opts[:max],
         policy: policy,
         credentials: %Credentials{by_origin: credentials},
         unix_sockets: unix_sockets,
         max_body: opts[:max_body],
         max_deadline: opts[:max_deadline],
         stall: round(opts[:stall] * 1000),
         max_stall: round(opts[:max_stall] * 1000),
         max_requests: opts[:max_requests],
         cacerts: Keyword.get(opts, :cacerts, &Glebe.Net.CACerts.get/0),
         resolver: opts[:resolver],
         # Workers that wait for a response, each with its caller's `from`.
         pending: %{},
         # Streams whose body hasn't ended, by monitor.
         streams: %{}
       }}
    end
  end

  defp wrap({:ok, value}), do: {:ok, value}
  defp wrap({:error, message}), do: {:error, type(message)}

  # Returns `{:ok, %{origin => [{lowercase, name, value}]}}`. A message
  # about a refused field never quotes its value.
  defp credentials(map) when is_map(map) do
    Enum.reduce_while(map, {:ok, %{}}, fn {origin, fields}, {:ok, acc} ->
      with {:ok, origin} <- Request.origin(origin),
           true <- is_map(fields) || {:error, "bound credentials are a map from name to value"},
           {:ok, fields} <- fields(fields) do
        {:cont, {:ok, Map.put(acc, origin, fields)}}
      else
        {:error, message} -> {:halt, {:error, type("bound credentials: " <> message)}}
      end
    end)
  end

  defp credentials(_), do: {:error, type("credentials are a map from origin to fields")}

  # Returns `{:ok, %{origin => path}}`. TLS over a Unix socket would need
  # a certificate for a name nobody resolves, so only `http` origins may
  # name one.
  defp unix_sockets(map) when is_map(map) do
    Enum.reduce_while(map, {:ok, %{}}, fn {origin, path}, {:ok, acc} ->
      with {:ok, {"http", _, _} = origin} <- Request.origin(origin),
           true <- is_binary(path) and String.starts_with?(path, "/") and String.valid?(path) do
        {:cont, {:ok, Map.put(acc, origin, path)}}
      else
        {:ok, _} -> {:halt, {:error, type("unix sockets: only an http origin names a socket")}}
        {:error, message} -> {:halt, {:error, type("unix sockets: " <> message)}}
        false -> {:halt, {:error, type("unix sockets: a socket's path is absolute")}}
      end
    end)
  end

  defp unix_sockets(_), do: {:error, type("unix sockets are a map from origin to path")}

  defp fields(map) do
    Enum.reduce_while(Enum.sort(map), {:ok, []}, fn {name, value}, {:ok, acc} ->
      case is_binary(value) && Request.header(name, value) do
        false -> {:halt, {:error, "a bound field's value is a string"}}
        {:ok, field} -> {:cont, {:ok, [field | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  defp positive(opts, keys) do
    case Enum.find(keys, &(not (is_number(opts[&1]) and opts[&1] > 0))) do
      nil -> :ok
      key -> {:error, type("#{key} is a positive number")}
    end
  end

  # The pending map holds each waiting caller's `from`.
  @impl Native
  def references(state), do: Map.values(state.pending)

  @impl Native
  def handle_message({:request, req}, from, state) do
    with {:ok, request, ctx} <- check(req, from, state) do
      work(state, from, fn -> Client.run(request, ctx) end)
    else
      {:error, error} -> {:error, error, state}
    end
  end

  def handle_message({:stream, req, target}, from, state) do
    with :ok <- called(from),
         :ok <- target(target),
         {:ok, request, ctx} <- check(req, from, state) do
      client = self()
      opts = [request: request, ctx: ctx, target: target, max: state.max]

      # The stream's actor sends the request itself, so it owns the
      # connection from the start.
      work(state, from, fn ->
        with {:ok, %Ref{pid: pid} = ref} <- Native.start(state.runtime, Stream, opts) do
          send(client, {:glebe_http_stream, pid})
          {status, headers} = Stream.head(pid)
          {:ok, {status, headers, ref}}
        end
      end)
    else
      {:error, error} -> {:error, error, state}
    end
  end

  def handle_message({:scope, origin}, from, state) do
    origins = facet(Native.facet(from))

    with {:ok, origin} <- Request.origin(origin) do
      case origins do
        nil ->
          {:reply, facet_ref(MapSet.new([origin])), state}

        origins ->
          if MapSet.member?(origins, origin),
            do: {:reply, facet_ref(MapSet.new([origin])), state},
            else:
              {:error,
               error(
                 "not_sent",
                 "forbidden",
                 "#{Request.origin_text(origin)} is outside this reference's scope"
               ), state}
      end
    else
      {:error, message} -> {:error, type(message), state}
    end
  end

  def handle_message(_message, _from, state) do
    {:error,
     %{
       "kind" => "no_handler",
       "message" =>
         "an HTTP client takes (:request, req), (:stream, req, target) and (:scope, origin)"
     }, state}
  end

  @impl Native
  def handle_info({:glebe_http_stream, pid}, state) do
    {:noreply, put_in(state.streams[Process.monitor(pid)], pid)}
  end

  def handle_info({:DOWN, monitor, :process, _pid, reason}, state) do
    case Map.pop(state.pending, monitor) do
      {nil, _} ->
        {:noreply, %{state | streams: Map.delete(state.streams, monitor)}}

      {from, pending} ->
        # A worker that ended without replying failed before it could.
        if reason != :normal,
          do:
            Native.reply_error(
              from,
              error("maybe_sent", "internal", "the request's worker ended")
            )

        {:noreply, %{state | pending: pending}}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  # Returns `{:ok, request, ctx}` for the guest's request map `req`, which
  # came through the reference of `from`, or `{:error, error}`.
  defp check(req, from, state) do
    origins = facet(Native.facet(from))

    # Check the first URL's scope and the secrets' origins here, before
    # the request's worker starts. The client checks each redirect's.
    with {:ok, request} <- Request.new(req, state),
         :ok <- room(state),
         :ok <- in_scope(request, origins),
         :ok <- bound(request) do
      ctx = %{
        policy: state.policy,
        origins: origins,
        credentials: state.credentials.by_origin,
        unix_sockets: state.unix_sockets,
        stall: request.stall,
        cacerts: state.cacerts
      }

      # `Glebe.Net.resolve/3` uses the system's resolver unless the
      # options name one.
      ctx = if state.resolver, do: Map.put(ctx, :resolver, state.resolver), else: ctx
      {:ok, request, ctx}
    else
      {:error, %{} = error} -> {:error, error}
      {:error, message} -> {:error, type(message)}
    end
  end

  defp called(from) do
    if Native.call?(from),
      do: :ok,
      else: {:error, type("stream must be called, not sent, since its reply holds the stream")}
  end

  # Refuse a target that a stream's messages can't all reach, so that the
  # owner of a narrowed reference learns of it before anything is sent.
  defp target(%Ref{gates: {:revoker, _}}), do: {:error, type("a revoker can't be a target")}

  defp target(%Ref{gates: gates}) do
    case Enum.find_value(Stream.messages(), &Ref.unreached(gates, &1)) do
      nil ->
        :ok

      message ->
        {:error,
         type("a stream's target takes #{Enum.join(Stream.messages(), ", ")}: " <> message)}
    end
  end

  defp target(other), do: {:error, type("a target is a reference, not #{inspect(other)}")}

  defp room(state) do
    if map_size(state.pending) + map_size(state.streams) < state.max_requests,
      do: :ok,
      else:
        {:error,
         error("not_sent", "busy", "#{state.max_requests} requests are already in flight")}
  end

  defp in_scope(_request, nil), do: :ok

  defp in_scope(request, origins) do
    if MapSet.member?(origins, request.url.origin),
      do: :ok,
      else:
        {:error,
         error(
           "not_sent",
           "forbidden",
           "#{Request.origin_text(request.url.origin)} is outside this reference's scope"
         )}
  end

  # Refuse a secret sent to an origin it isn't bound to here, before the
  # worker starts. The client checks again on each hop.
  defp bound(request) do
    case Request.bound(request.headers, request.url.origin) do
      :ok -> :ok
      {:error, message} -> {:error, error("not_sent", "forbidden", message)}
    end
  end

  # A reference's facet is `{:origins, origins}`: the origins it
  # reaches, or nil for every one.
  defp facet(nil), do: nil
  defp facet({:origins, origins}), do: origins

  defp facet_ref(origins), do: Native.facet_ref({:origins, origins})

  # Answers `from` with what `fun` returns, `{:ok, value}` or
  # `{:error, error}`, from a process of its own.
  defp work(state, from, fun) do
    {_pid, monitor} =
      spawn_monitor(fn ->
        case guarded(fun) do
          {:ok, response} -> Native.reply(from, response)
          {:error, error} -> Native.reply_error(from, error)
        end
      end)

    {:noreply, put_in(state.pending[monitor], from)}
  end

  @doc false
  # Returns what `fun` returns. Catches everything, so that no crash
  # report can print the request's bound fields.
  def guarded(fun) do
    fun.()
  rescue
    exception ->
      {:error,
       error("maybe_sent", "internal", "the client failed: #{inspect(exception.__struct__)}")}
  catch
    _kind, _reason -> {:error, error("maybe_sent", "internal", "the client failed")}
  end

  @doc false
  # Returns an http error map.
  def error(sent, reason, message),
    do: %{"kind" => "http", "message" => message, "sent" => sent, "reason" => reason}

  defp type(message), do: %{"kind" => "type", "message" => message}
end
