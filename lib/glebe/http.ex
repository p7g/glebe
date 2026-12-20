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
  """

  use Glebe.Native,
    path: "glebe/http",
    doc: """
    Sends HTTP requests to the origins its scope allows. The library
    module glebe/http wraps these messages.

    A request is a map with string keys:

      * "url" - required, an http or https URL. User information
        (https://user:pw@host/) and a `%` in the host are refused, and
        the fragment is never sent.
      * "limit" - required, the most bytes of response body to accept,
        an integer from 0 to the host's maximum (16 MiB by default). A
        longer body fails the request.
      * "method" - "GET" (the default), "HEAD", "POST", "PUT", "PATCH",
        "DELETE" or "OPTIONS".
      * "headers" - a map from field name to value: a string, a secret,
        or a list of strings and secrets, which the client joins, such
        as `["Bearer ", token]`. The client writes Host, Content-Length
        and Connection itself, and refuses those, Transfer-Encoding and
        the other fields that frame a message or are hop-by-hop. A value
        can't hold CR, LF, NUL or another control character other than
        tab, or begin or end with a space or tab.
      * "body" - a string, bytes, or nil (the default). GET and HEAD
        have none.
      * "deadline" - seconds for the whole exchange, every redirect
        included: 30 by default, at most the host's maximum (600 by
        default).
      * "stall" - seconds with no byte moving before the request fails,
        even with time left before the deadline: the host's default (30)
        unless given. A server that sends nothing until its whole answer
        is ready, such as a model API without streaming, needs one as
        long as the deadline.
      * "redirects" - how many redirects to follow, from 0 (the
        default) to 10. A redirect not followed comes back as the
        response.
      * "bytes" - true to get the body as bytes, whatever they hold.
        False by default, and then a body that isn't UTF-8 fails the
        request with reason "not_text".

    A key outside these, or a value of the wrong form, raises `type`.

    Every request, and every redirect it follows, goes only to an origin
    the reference's scope allows, and only to addresses the host's
    policy allows: by default the public internet, with no loopback or
    private address. A redirect from https to http is refused. A
    redirect to another origin drops Authorization, Cookie and
    Proxy-Authorization, and each field holding a secret not bound to
    the new origin. A 301, 302 or 303 after a method other than GET or
    HEAD becomes a GET without a body.

    The host may bind header fields, such as an API key, to an origin:
    the client adds them to that origin's requests, so guest code never
    writes them. A secret is sent only to the origins it is bound to; a
    request whose URL's origin isn't bound to one of its secrets raises
    `http` with reason "forbidden".

    A request that got no usable response raises an error of kind
    `http` with "sent" and "reason". "sent" is "not_sent" when no byte
    was written, so sending again can't repeat an effect; "maybe_sent"
    when the connection failed after some of it was written; and
    "bad_response" when the server answered and the response was
    refused. "reason" is one of "forbidden", "resolve", "connect",
    "tls", "timeout", "stall", "closed", "truncated", "malformed",
    "too_large", "not_text", "redirect", "busy" and "internal". Retry
    only a "not_sent" failure or an idempotent request. Each request
    uses a connection of its own, so it is never sent twice. A response
    head is at most 64 KiB and 100 fields.
    """,
    handlers: [
      {"request(req)",
       """
       Sends the request map `req` and returns `(status, headers,
       body)`: the status as an integer, the headers as a list of `(name,
       value)` tuples in the order they arrived, names lowercase, and the
       body as a string, or as bytes when `req` says "bytes": true.
       Raises `http` when no usable response came, and `type` for a
       malformed request. A `call` that waits for it needs a deadline
       longer than the request's.
       """},
      {"scope(origin)",
       """
       Returns a reference to the same actor that reaches only `origin`,
       such as "https://api.example.com". A reference already scoped can
       only be scoped to its own origin: nothing widens a scope.
       """},
      {"budget(count, seconds)",
       """
       Returns a reference to the same actor that sends at most `count`
       requests in any `seconds`, counted from when each was sent,
       besides the limits of the reference it came from. A request past
       it raises `http` with "sent" "not_sent" and "reason" "budget".
       `count` is from 1 to 100,000 and `seconds` from 1 to 2,678,400 (31
       days). One actor keeps at most 64 budgets.
       """}
    ]

  alias Glebe.HTTP.{Address, Client, Request}
  alias Glebe.Native

  defmodule Credentials do
    @moduledoc false
    # Header fields bound to origins. `inspect` never shows them, so a
    # crash report or `:sys.get_state` doesn't print a key.
    defstruct by_origin: %{}

    defimpl Inspect do
      def inspect(_credentials, _opts), do: "#Glebe.HTTP.Credentials<redacted>"
    end
  end

  @max_budgets 64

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
    * `:max_requests` - requests in flight at once; one more fails with
      reason `"busy"`. 16 by default.
    * `:cacerts` - the CA certificates to trust, as `:ssl` takes them.
      The system's, from `:public_key.cacerts_get/0`, by default.
    * `:resolver` - a function that resolves names, as `Glebe.Net.resolve/3`
      takes it. For tests.
  """
  def start(rt, opts \\ []), do: Native.start(rt, __MODULE__, opts)

  @impl Native
  def init(opts) do
    opts = Keyword.merge(@defaults, opts)

    with {:ok, policy} <- wrap(Address.policy(opts[:addresses])),
         {:ok, credentials} <- credentials(opts[:credentials]),
         {:ok, unix_sockets} <- unix_sockets(opts[:unix_sockets]),
         :ok <- positive(opts, [:max_body, :max_deadline, :stall, :max_stall, :max_requests]) do
      {:ok,
       %{
         policy: policy,
         credentials: %Credentials{by_origin: credentials},
         unix_sockets: unix_sockets,
         max_body: opts[:max_body],
         max_deadline: opts[:max_deadline],
         stall: round(opts[:stall] * 1000),
         max_stall: round(opts[:max_stall] * 1000),
         max_requests: opts[:max_requests],
         cacerts: Keyword.get_lazy(opts, :cacerts, &:public_key.cacerts_get/0),
         resolver: opts[:resolver],
         pending: %{},
         # Each budget's count, window in milliseconds, and the times of
         # the requests sent within it, newest first.
         budgets: %{}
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
    {origins, budgets} = facet(Native.facet(from))

    # Check the first URL's scope here too, so a request the scope refuses
    # spends no budget. The client checks each redirect's.
    with {:ok, request} <- Request.new(req, state),
         :ok <- room(state),
         :ok <- in_scope(request, origins),
         :ok <- bound(request),
         {:ok, state} <- spend(state, budgets) do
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

      {_pid, monitor} = spawn_monitor(fn -> work(request, ctx, from) end)
      {:noreply, put_in(state.pending[monitor], from)}
    else
      {:error, %{} = error} -> {:error, error, state}
      {:error, message} -> {:error, type(message), state}
    end
  end

  def handle_message({:scope, origin}, from, state) do
    {origins, budgets} = facet(Native.facet(from))

    with {:ok, origin} <- Request.origin(origin) do
      case origins do
        nil ->
          {:reply, facet_ref(MapSet.new([origin]), budgets), state}

        origins ->
          if MapSet.member?(origins, origin),
            do: {:reply, facet_ref(MapSet.new([origin]), budgets), state},
            else:
              {:error,
               http(
                 "not_sent",
                 "forbidden",
                 "#{Request.origin_text(origin)} is outside this reference's scope"
               ), state}
      end
    else
      {:error, message} -> {:error, type(message), state}
    end
  end

  def handle_message({:budget, count, seconds}, from, state) do
    {origins, budgets} = facet(Native.facet(from))

    cond do
      not (is_integer(count) and count in 1..100_000 and is_integer(seconds) and
               seconds in 1..2_678_400) ->
        {:error,
         type(
           "(:budget, count, seconds) takes a count from 1 to 100000 and seconds from 1 to 2678400"
         ), state}

      map_size(state.budgets) >= @max_budgets ->
        {:error, type("this client already keeps #{@max_budgets} budgets"), state}

      true ->
        id = map_size(state.budgets)
        budget = %{count: count, window: seconds * 1000, sent: []}
        {:reply, facet_ref(origins, [id | budgets]), put_in(state.budgets[id], budget)}
    end
  end

  def handle_message(_message, _from, state) do
    {:error,
     %{
       "kind" => "no_handler",
       "message" =>
         "an HTTP client takes (:request, req), (:scope, origin) and (:budget, count, seconds)"
     }, state}
  end

  @impl Native
  def handle_info({:DOWN, monitor, :process, _pid, reason}, state) do
    case Map.pop(state.pending, monitor) do
      {nil, _} ->
        {:noreply, state}

      {from, pending} ->
        # A worker that ended without replying failed before it could.
        if reason != :normal,
          do:
            Native.reply_error(from, http("maybe_sent", "internal", "the request's worker ended"))

        {:noreply, %{state | pending: pending}}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp room(state) do
    if map_size(state.pending) < state.max_requests,
      do: :ok,
      else:
        {:error, http("not_sent", "busy", "#{state.max_requests} requests are already in flight")}
  end

  defp in_scope(_request, nil), do: :ok

  defp in_scope(request, origins) do
    if MapSet.member?(origins, request.url.origin),
      do: :ok,
      else:
        {:error,
         http(
           "not_sent",
           "forbidden",
           "#{Request.origin_text(request.url.origin)} is outside this reference's scope"
         )}
  end

  # Refuse a secret sent to an origin it isn't bound to here, so the
  # refusal spends no budget. The client checks again on each hop.
  defp bound(request) do
    case Request.bound(request.headers, request.url.origin) do
      :ok -> :ok
      {:error, message} -> {:error, http("not_sent", "forbidden", message)}
    end
  end

  # A reference's facet is `{:origins, origins, budgets}`: the origins it
  # reaches, or nil for every one, and the ids of the budgets it spends.
  defp facet(nil), do: {nil, []}
  defp facet({:origins, origins, budgets}), do: {origins, budgets}

  defp facet_ref(origins, budgets), do: Native.facet_ref({:origins, origins, budgets})

  # Records a request against each of `budgets`, or returns an error
  # when one is spent, recording nothing.
  defp spend(state, []), do: {:ok, state}

  defp spend(state, budgets) do
    now = System.monotonic_time(:millisecond)

    current =
      Map.new(budgets, fn id ->
        budget = state.budgets[id]
        {id, %{budget | sent: Enum.take_while(budget.sent, &(&1 > now - budget.window))}}
      end)

    case Enum.find(Map.values(current), &(length(&1.sent) >= &1.count)) do
      nil ->
        sent =
          Map.new(current, fn {id, budget} -> {id, %{budget | sent: [now | budget.sent]}} end)

        {:ok, %{state | budgets: Map.merge(state.budgets, sent)}}

      spent ->
        wait = div(List.last(spent.sent) + spent.window - now, 1000) + 1

        {:error,
         http(
           "not_sent",
           "budget",
           "this reference's budget of #{spent.count} requests per #{div(spent.window, 1000)} seconds is spent; " <>
             "the next frees in #{wait} seconds"
         )}
    end
  end

  # Runs in a process of its own. Catch everything, so that no crash
  # report can print the request's bound fields, and answer the caller.
  defp work(request, ctx, from) do
    result =
      try do
        Client.run(request, ctx)
      rescue
        exception ->
          {:error,
           http("maybe_sent", "internal", "the client failed: #{inspect(exception.__struct__)}")}
      catch
        _kind, _reason -> {:error, http("maybe_sent", "internal", "the client failed")}
      end

    case result do
      {:ok, response} -> Native.reply(from, response)
      {:error, error} -> Native.reply_error(from, error)
    end
  end

  defp http(sent, reason, message),
    do: %{"kind" => "http", "message" => message, "sent" => sent, "reason" => reason}

  defp type(message), do: %{"kind" => "type", "message" => message}
end
