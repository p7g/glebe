defmodule Glebe.Net do
  @moduledoc """
  Opens outbound TCP and TLS connections under an address policy, for the
  natives that reach the network (`Glebe.HTTP`, `Glebe.Socket`).

  `resolve/2` looks a host up and keeps only the addresses the policy
  allows (see `Glebe.HTTP.Address`). `connect/4` connects only to the
  addresses it is given, so a name can't resolve to one address for the
  check and another for the connection. `tls/3` runs a TLS handshake over
  a connected socket, verifying the server's certificate chain against
  the given CA certificates and its name against the host.

  Each function takes an options map with:

    * `:deadline` - the monotonic time in milliseconds by which the step
      must finish.
    * `:stall` - the longest one wait may take, in milliseconds, even with
      time left before the deadline. Optional.

  and returns `{:error, reason, message}` on failure, where `reason` is
  one of `"forbidden"`, `"resolve"`, `"connect"`, `"tls"` and
  `"timeout"`. No byte has been written to any server when one of these
  fails.
  """

  alias Glebe.HTTP.Address

  @typedoc "Options for a step, as the moduledoc lays out."
  @type opts :: %{required(:deadline) => integer(), optional(atom()) => term()}

  @typedoc "A failure: its reason and a message."
  @type failure :: {:error, String.t(), String.t()}

  @doc """
  Returns `{:ok, ips}`, the addresses `host` resolves to that `policy`
  allows, ready to pass to `connect/4`, or a failure. `host` is a name or
  an IP literal; a trailing dot is ignored. Besides those of every step,
  `opts` may hold `:resolver`, a function that takes the host as a
  charlist, a family (`:inet` or `:inet6`) and a timeout in milliseconds,
  and returns what `:inet.getaddrs/3` returns. Tests use it to make a name
  resolve to any address.
  """
  @spec resolve(String.t(), Address.policy(), opts()) :: {:ok, [Address.ip()]} | failure()
  def resolve(host, policy, opts) do
    host = String.trim_trailing(host, ".")

    with {:ok, ips} <- lookup(host, opts) do
      case Enum.filter(ips, &Address.allowed?(&1, policy)) do
        [] ->
          {:error, "forbidden", "#{host} resolves only to addresses this reference may not reach"}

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
        resolver = Map.get(opts, :resolver, &:inet.getaddrs/3)

        # Ask for both families. A name with no address in one family
        # answers :nxdomain for it.
        results =
          for family <- [:inet6, :inet] do
            with {:ok, left} <- left(opts) do
              resolver.(name, family, left)
            end
          end

        case Enum.flat_map(results, fn
               {:ok, ips} -> ips
               _ -> []
             end) do
          [] ->
            if Enum.any?(
                 results,
                 &(match?({:error, :timeout}, &1) or match?({:error, "timeout", _}, &1))
               ),
               do: {:error, "timeout", "the deadline passed while resolving #{host}"},
               else: {:error, "resolve", "#{host} has no address"}

          ips ->
            {:ok, Enum.uniq(ips)}
        end
    end
  end

  @doc """
  Connects to `port` on the first of `ips` that accepts, trying each in
  turn, and returns `{:ok, socket}`, a `:gen_tcp` socket owned by the
  calling process, or a failure. `tcp` holds `:gen_tcp` options added to
  `:binary` and `packet: :raw`.
  """
  @spec connect([Address.ip()], :inet.port_number(), keyword(), opts()) ::
          {:ok, :gen_tcp.socket()} | failure()
  def connect([], _port, _tcp, _opts),
    do: {:error, "connect", "no address accepted a connection"}

  def connect([ip | rest], port, tcp, opts) do
    with {:ok, left} <- left(opts) do
      stall = Map.get(opts, :stall, left)

      case :gen_tcp.connect(ip, port, [:binary, packet: :raw] ++ tcp, min(left, stall)) do
        {:ok, socket} ->
          {:ok, socket}

        {:error, _} when rest != [] ->
          connect(rest, port, tcp, opts)

        {:error, :timeout} ->
          if left <= stall,
            do: {:error, "timeout", "the deadline passed while connecting"},
            else: {:error, "connect", "the connection attempt stalled"}

        {:error, reason} ->
          {:error, "connect", "the connection failed: #{reason}"}
      end
    end
  end

  @doc """
  Runs a TLS 1.2 or 1.3 handshake over `socket`, a connected `:gen_tcp`
  socket, for the server named `host`, and returns `{:ok, tls}`, an
  `:ssl` socket, or a failure. On failure `socket` is closed. The server's
  chain must lead to one of the CA certificates, and its certificate must
  name `host`, as HTTPS checks it. Besides those of every step, `opts`
  may hold `:cacerts`, the certificates as `:ssl` takes them or a
  zero-arity function that returns `{:ok, cacerts}` or `{:error,
  message}`; `:alpn`, a list of protocol names to offer; and `:ssl`, more
  `:ssl` options, such as `active`. Without `:cacerts` it calls
  `Glebe.Net.CACerts.get/0`. Calls the function only here, once a
  connection is open, and returns a `"tls"` failure when it fails.
  """
  @spec tls(:gen_tcp.socket(), String.t(), opts()) :: {:ok, :ssl.sslsocket()} | failure()
  def tls(socket, host, opts) do
    case cacerts(Map.get(opts, :cacerts, &Glebe.Net.CACerts.get/0)) do
      {:ok, cacerts} ->
        tls(socket, host, cacerts, opts)

      {:error, message} ->
        :gen_tcp.close(socket)
        {:error, "tls", message}
    end
  end

  defp tls(socket, host, cacerts, opts) do
    name = host |> String.trim_trailing(".") |> String.to_charlist()

    ssl =
      [
        verify: :verify_peer,
        cacerts: cacerts,
        versions: [:"tlsv1.3", :"tlsv1.2"],
        server_name_indication: name,
        customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)],
        depth: 10
      ] ++ alpn(Map.get(opts, :alpn)) ++ Map.get(opts, :ssl, [])

    case left(opts) do
      {:error, _, _} = failure ->
        :gen_tcp.close(socket)
        failure

      {:ok, left} ->
        handshake(socket, ssl, min(left, Map.get(opts, :stall, left)))
    end
  end

  defp handshake(socket, ssl, timeout) do
    case :ssl.connect(socket, ssl, timeout) do
      {:ok, tls} ->
        {:ok, tls}

      {:error, :timeout} ->
        :gen_tcp.close(socket)
        {:error, "timeout", "the deadline passed during the TLS handshake"}

      {:error, reason} ->
        :gen_tcp.close(socket)
        {:error, "tls", "the TLS handshake failed: #{tls_reason(reason)}"}
    end
  end

  defp cacerts(cacerts) when is_list(cacerts), do: {:ok, cacerts}
  defp cacerts(load) when is_function(load, 0), do: load.()

  defp alpn(nil), do: []
  defp alpn(protocols), do: [alpn_advertised_protocols: protocols]

  defp tls_reason({:tls_alert, {_alert, description}}), do: to_string(description)
  defp tls_reason(reason), do: inspect(reason)

  @doc """
  Returns `{:ok, ms}`, the milliseconds left before `opts.deadline`, or a
  `"timeout"` failure once it has passed.
  """
  @spec left(opts()) :: {:ok, pos_integer()} | failure()
  def left(opts) do
    case opts.deadline - now() do
      ms when ms > 0 -> {:ok, ms}
      _ -> {:error, "timeout", "the deadline passed"}
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
