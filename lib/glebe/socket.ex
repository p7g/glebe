defmodule Glebe.Socket do
  @moduledoc """
  A native actor that opens TCP connections, optionally over TLS, to the
  hosts and ports its scope allows.

      {:ok, net} = Glebe.Socket.start(rt)

  Guest code sends it these messages, or calls the functions of the
  library module `glebe/socket`, which send them:

    * `(:connect, host, port, target, opts)` - connects to `port` on
      `host` and returns a reference to the connection (see Connections).
      The bytes that arrive are sent to the reference `target`, whose
      actor owns the connection. `opts` is a map, which may be empty:
        * `"tls"` - true to speak TLS (see TLS). False by default.
        * `"timeout"` - seconds for resolving, connecting and the TLS
          handshake together. 10 by default, at most the host's
          `:max_connect_timeout`.
        * `"read_size"` - the most bytes one `(:socket_data, ...)` message
          carries, from 1 to the host's `:max_read`. 65,536 by default.
      A key outside these raises `type`.
    * `(:scope, host, port)` - returns a reference to the same actor that
      connects only to `host`, and only to `port` unless `port` is nil.
      A scoped reference can only be scoped within its own scope. Nothing
      widens a scope.

  `connect` must be called, not sent, since its reply is the connection.

  ## Addresses

  Every connection passes two checks:

    * The host and port must be within the reference's scope. A reference
      from `start/2` allows every host and port.
    * The host resolves once, and each address must be one the host's
      `:addresses` policy allows (see `Glebe.HTTP.Address`). By default
      that is the public internet: no loopback, private, link-local or
      reserved address, IPv4 or IPv6. The connection goes only to an
      address that passed, so a name that resolves to a private address
      is refused, and a name can't resolve to one address for the check
      and another for the connection.

  These are the HTTP native's rules, and `Glebe.Net` applies them for
  both.

  ## Connections

  A connection reference takes these messages:

    * `(:write, data)` - writes `data`, a string, bytes, or a list of
      strings and bytes written one after another, and returns nil once
      the bytes are handed to the operating system. At most the host's
      `:max_write` bytes at once. A list saves joining the parts first.
    * `(:next,)` - asks for the next bytes, and returns nil at once. They
      arrive at the owner as `(:socket_data, conn, bytes)`, where `conn`
      is the connection's reference, with at most `"read_size"` bytes.
      Nothing more arrives until the owner asks again, so a slow owner
      is never flooded: the connection reads ahead at most `"read_size"`
      bytes, and the server's writes wait in the network. When the server
      has closed the connection and every byte has been delivered, the
      request brings `(:socket_closed, conn, reason)` instead: `reason` is
      `"closed"` for an orderly close and `"error"` for a failed
      connection.
    * `(:close,)` - closes the connection and returns nil. Nothing more
      arrives at the owner.

  `write` and `next` must be called, not sent, since they charge the
  calling turn (see Fuel). A connection ends after `close`, after it
  delivers `(:socket_closed, ...)`, when a write fails, and when its owner
  ends. A message to an ended connection raises `stopped`.

  The owner gets its messages as if it had sent them to itself. An error
  in its handler goes to the runtime's `on_error`.

  ## TLS

  With `"tls"` true, the connection runs a TLS 1.2 or 1.3 handshake. The
  server's chain must lead to one of the host's `:cacerts`, the system's
  by default, and its certificate must name `host`, as HTTPS checks it. A
  failed check fails the connect with reason `"tls"`.

  ## Fuel

  `write` charges the calling turn the price `"socket"` per byte written,
  from `Glebe.Cost`. `next` charges the same price per byte of the
  `(:socket_data, ...)` messages delivered since the previous `next`, so
  the turn that handles a chunk and asks for more pays for it.

  ## Errors

  A connection that fails raises an error of kind `socket` with the
  extra field `"reason"`: `"forbidden"` (outside the scope or the address
  policy), `"resolve"`, `"connect"`, `"tls"`, `"timeout"` and `"busy"`
  (the host's `:max_connections` are open) for `connect`, and `"closed"`,
  `"stall"` (the server stopped reading for the host's `:send_timeout`)
  and `"too_large"` for `write`. Arguments of the wrong form raise
  `type`.
  """

  @behaviour Glebe.Native

  alias Glebe.{Native, Ref, Runtime}
  alias Glebe.HTTP.Address
  alias Glebe.Socket.Connection

  @defaults [
    addresses: [:public],
    max_connections: 64,
    max_connect_timeout: 60,
    max_read: 1024 * 1024,
    max_write: 16 * 1024 * 1024,
    send_timeout: 30
  ]

  @connect_timeout 10
  @read_size 65_536

  @doc """
  Starts a socket native in the runtime `rt`. Returns what
  `Glebe.Native.start/3` returns, with a `type` error for an option that
  isn't valid. Its options:

    * `:addresses` - the address policy, a list of `:public` and CIDR
      ranges (`Glebe.HTTP.Address`). `[:public]` by default.
    * `:max_connections` - connections open or opening at once; one more
      fails with reason `"busy"`. 64 by default.
    * `:max_connect_timeout` - the longest `"timeout"` a connect may name,
      in seconds. 60 by default.
    * `:max_read` - the largest `"read_size"`, in bytes. 1 MiB by default.
    * `:max_write` - the most bytes one write takes. 16 MiB by default.
    * `:send_timeout` - seconds a write may wait for the server to read
      before the connection fails with reason `"stall"`. 30 by default.
    * `:cacerts` - the CA certificates to trust, as `:ssl` takes them.
      The system's, from `:public_key.cacerts_get/0`, by default.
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
         :ok <-
           positive(opts, [
             :max_connections,
             :max_connect_timeout,
             :max_read,
             :max_write,
             :send_timeout
           ]) do
      {:ok,
       %{
         runtime: opts[:runtime],
         max: opts[:max],
         policy: policy,
         cacerts: Keyword.get_lazy(opts, :cacerts, &:public_key.cacerts_get/0),
         resolver: opts[:resolver],
         max_connections: opts[:max_connections],
         max_connect_timeout: opts[:max_connect_timeout],
         max_read: opts[:max_read],
         max_write: opts[:max_write],
         send_timeout: round(opts[:send_timeout] * 1000),
         # Workers that are connecting, each with its caller's `from`.
         pending: %{},
         # Connections that are open, by monitor.
         open: %{}
       }}
    end
  end

  defp wrap({:ok, value}), do: {:ok, value}
  defp wrap({:error, message}), do: {:error, type(message)}

  defp positive(opts, keys) do
    case Enum.find(keys, &(not (is_number(opts[&1]) and opts[&1] > 0))) do
      nil -> :ok
      key -> {:error, type("#{key} is a positive number")}
    end
  end

  @impl Native
  def references(state), do: Map.values(state.pending)

  @impl Native
  def describe do
    %{
      "name" => "Socket",
      "doc" =>
        "Opens TCP and TLS connections to the hosts and ports its scope allows. " <>
          "The module glebe/socket wraps these messages.",
      "handlers" => [
        %{
          "name" => "connect",
          "params" => ["host", "port", "target", "opts"],
          "doc" =>
            "Connects to `port` on `host` and returns the connection's reference. Bytes " <>
              "arrive at `target` as (:socket_data, conn, bytes) after each (:next,). `opts` " <>
              "may give \"tls\", \"timeout\" and \"read_size\"."
        },
        %{
          "name" => "scope",
          "params" => ["host", "port"],
          "doc" =>
            "Returns a reference to this actor that connects only to `host`, and only to " <>
              "`port` unless it is nil."
        }
      ]
    }
  end

  @impl Native
  def handle_message({:connect, host, port, target, opts}, from, state) do
    with :ok <- called(from, "connect"),
         {:ok, host} <- host(host),
         :ok <- port(port),
         :ok <- target(target),
         {:ok, opts} <- options(opts, state),
         :ok <- in_scope(Native.facet(from), host, port),
         :ok <- room(state) do
      conn = %{
        runtime: state.runtime,
        host: host,
        port: port,
        target: target,
        tls: opts.tls,
        deadline: System.monotonic_time(:millisecond) + round(opts.timeout * 1000),
        read_size: opts.read_size,
        policy: state.policy,
        cacerts: state.cacerts,
        resolver: state.resolver,
        max_write: state.max_write,
        send_timeout: state.send_timeout,
        max: state.max
      }

      dialer = self()
      {_pid, monitor} = spawn_monitor(fn -> open(conn, dialer, from) end)
      {:noreply, put_in(state.pending[monitor], from)}
    else
      {:error, error} -> {:error, error, state}
    end
  end

  def handle_message({:scope, host, port}, from, state) do
    with {:ok, host} <- host(host),
         :ok <- if(is_nil(port), do: :ok, else: port(port)) do
      case Native.facet(from) do
        nil ->
          {:reply, Native.facet_ref({:scope, host, port}), state}

        {:scope, ^host, nil} ->
          {:reply, Native.facet_ref({:scope, host, port}), state}

        {:scope, ^host, ^port} ->
          {:reply, Native.facet_ref({:scope, host, port}), state}

        {:scope, _, _} ->
          {:error, forbidden(host, port), state}
      end
    else
      {:error, error} -> {:error, error, state}
    end
  end

  def handle_message(_message, _from, state) do
    {:error,
     %{
       "kind" => "no_handler",
       "message" =>
         "a socket native takes (:connect, host, port, target, opts) and (:scope, host, port)"
     }, state}
  end

  @impl Native
  def handle_info({:glebe_socket_open, conn}, state) do
    monitor = Process.monitor(conn)
    {:noreply, put_in(state.open[monitor], conn)}
  end

  def handle_info({:DOWN, monitor, :process, _pid, reason}, state) do
    case Map.pop(state.pending, monitor) do
      {nil, _} ->
        {:noreply, %{state | open: Map.delete(state.open, monitor)}}

      {from, pending} ->
        # A worker that ended without replying failed before it could.
        if reason != :normal,
          do: Native.reply_error(from, socket("internal", "the connection's worker ended"))

        {:noreply, %{state | pending: pending}}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  # Runs in a process of its own, so a slow connect delays only its own
  # caller. The connection actor resolves, connects and runs the TLS
  # handshake in its `init/1`, so it owns the socket from the start.
  defp open(conn, dialer, from) do
    case Native.start(conn.runtime, Connection, Map.to_list(conn)) do
      {:ok, %Ref{pid: pid} = ref} ->
        send(dialer, {:glebe_socket_open, pid})
        Native.reply(from, ref)

      {:error, error} ->
        Native.reply_error(from, error)
    end
  end

  defp called(from, name) do
    if Native.call?(from),
      do: :ok,
      else: {:error, type("#{name} must be called, not sent, since its reply matters")}
  end

  # Returns the host lowercase, without brackets around an IPv6 literal or
  # a trailing dot.
  defp host(host) when is_binary(host) and byte_size(host) in 1..255 do
    host =
      host
      |> String.downcase()
      |> String.trim_trailing(".")
      |> then(fn
        "[" <> rest -> String.trim_trailing(rest, "]")
        other -> other
      end)

    cond do
      match?({:ok, _}, :inet.parse_strict_address(String.to_charlist(host))) ->
        {:ok, host}

      host =~ ~r/\A[a-z0-9_]([a-z0-9_-]*[a-z0-9_])?(\.[a-z0-9_]([a-z0-9_-]*[a-z0-9_])?)*\z/ ->
        {:ok, host}

      true ->
        {:error, type("#{inspect(host)} is neither a host name nor an IP address")}
    end
  end

  defp host(other), do: {:error, type("a host is a string, not #{inspect(other)}")}

  defp port(port) when is_integer(port) and port in 1..65_535, do: :ok

  defp port(other),
    do: {:error, type("a port is an integer from 1 to 65535, not #{inspect(other)}")}

  defp target(%Ref{}), do: :ok
  defp target(other), do: {:error, type("a target is a reference, not #{inspect(other)}")}

  defp options(opts, state) when is_map(opts) do
    known = ["tls", "timeout", "read_size"]

    with :ok <- known(opts, known),
         {:ok, tls} <- tls(Map.get(opts, "tls", false)),
         {:ok, timeout} <- timeout(Map.get(opts, "timeout", @connect_timeout), state),
         {:ok, read_size} <- read_size(Map.get(opts, "read_size", @read_size), state) do
      {:ok, %{tls: tls, timeout: timeout, read_size: read_size}}
    end
  end

  defp options(other, _state),
    do: {:error, type("a connect's options are a map, not #{inspect(other)}")}

  defp known(opts, known) do
    case Enum.find(Map.keys(opts), &(&1 not in known)) do
      nil ->
        :ok

      key ->
        {:error,
         type("#{inspect(key)} is not a connect option; they are #{Enum.join(known, ", ")}")}
    end
  end

  defp tls(tls) when is_boolean(tls), do: {:ok, tls}
  defp tls(other), do: {:error, type("\"tls\" is true or false, not #{inspect(other)}")}

  defp timeout(seconds, state)
       when is_number(seconds) and seconds > 0 and seconds <= state.max_connect_timeout,
       do: {:ok, seconds}

  defp timeout(other, state),
    do:
      {:error,
       type(
         "\"timeout\" is a number of seconds above 0 and at most #{state.max_connect_timeout}, " <>
           "not #{inspect(other)}"
       )}

  defp read_size(n, state) when is_integer(n) and n >= 1 and n <= state.max_read, do: {:ok, n}

  defp read_size(other, state),
    do:
      {:error,
       type("\"read_size\" is an integer from 1 to #{state.max_read}, not #{inspect(other)}")}

  defp in_scope(nil, _host, _port), do: :ok
  defp in_scope({:scope, host, nil}, host, _port), do: :ok
  defp in_scope({:scope, host, port}, host, port), do: :ok
  defp in_scope({:scope, _, _}, host, port), do: {:error, forbidden(host, port)}

  defp forbidden(host, nil),
    do: socket("forbidden", "#{host} is outside this reference's scope")

  defp forbidden(host, port),
    do: socket("forbidden", "#{host} port #{port} is outside this reference's scope")

  defp room(state) do
    if map_size(state.pending) + map_size(state.open) < state.max_connections,
      do: :ok,
      else:
        {:error,
         socket("busy", "#{state.max_connections} connections are already open or opening")}
  end

  @doc false
  # Returns a socket error with `reason`, for this module and
  # `Glebe.Socket.Connection`.
  def socket(reason, message),
    do: %{"kind" => "socket", "message" => message, "reason" => reason}

  defp type(message), do: %{"kind" => "type", "message" => message}
end
