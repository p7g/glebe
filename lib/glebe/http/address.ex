defmodule Glebe.HTTP.Address do
  @moduledoc """
  IP addresses and the policies that decide which of them `Glebe.HTTP`
  may connect to.

  A policy is a list whose items are `:public` or an address range
  written as CIDR text, such as `"127.0.0.0/8"` or `"::1/128"`. It
  allows an address that any item allows. `:public` allows an address
  only if it is on the public internet. It refuses these ranges:

    * IPv4: `0.0.0.0/8` (this network), `10.0.0.0/8`, `172.16.0.0/12`
      and `192.168.0.0/16` (private), `100.64.0.0/10` (carrier-grade
      NAT), `127.0.0.0/8` (loopback), `169.254.0.0/16` (link-local,
      where cloud metadata services live), `192.0.0.0/24` (IETF
      protocol assignments), `192.0.2.0/24`, `198.51.100.0/24` and
      `203.0.113.0/24` (documentation), `198.18.0.0/15`
      (benchmarking), `224.0.0.0/4` (multicast) and `240.0.0.0/4`
      (reserved, broadcast among it).
    * IPv6: `::/96` (unspecified, loopback and IPv4-compatible),
      `fc00::/7` (unique local), `fe80::/10` (link-local), `fec0::/10`
      (the old site-local), `ff00::/8` (multicast), `2001:db8::/32` and
      `3fff::/20` (documentation) and `64:ff9b:1::/48` (NAT64 for local
      use).

  Before an address is checked, an IPv4-mapped address
  (`::ffff:127.0.0.1`) or one under the well-known NAT64 prefix
  (`64:ff9b::7f00:1`) is unwrapped to the IPv4 address inside it, which
  is where a connection to it goes. A range matches an address either as
  written or unwrapped.
  """

  import Bitwise

  @typedoc "An address as `:inet` writes it."
  @type ip :: :inet.ip4_address() | :inet.ip6_address()

  @typedoc "A range: an address as an integer, its family, and the prefix length."
  @type range :: {4 | 6, non_neg_integer(), 0..128}

  @typedoc "A checked policy."
  @type policy :: [:public | range()]

  @refused_v4 [
    "0.0.0.0/8",
    "10.0.0.0/8",
    "100.64.0.0/10",
    "127.0.0.0/8",
    "169.254.0.0/16",
    "172.16.0.0/12",
    "192.0.0.0/24",
    "192.0.2.0/24",
    "192.168.0.0/16",
    "198.18.0.0/15",
    "198.51.100.0/24",
    "203.0.113.0/24",
    "224.0.0.0/4",
    "240.0.0.0/4"
  ]

  @refused_v6 [
    "::/96",
    "fc00::/7",
    "fe80::/10",
    "fec0::/10",
    "ff00::/8",
    "2001:db8::/32",
    "3fff::/20",
    "64:ff9b:1::/48"
  ]

  @doc """
  Returns `{:ok, policy}` for a policy written as the moduledoc lays
  out, or `{:error, message}` naming the item that isn't one.
  """
  def policy(items) when is_list(items) do
    Enum.reduce_while(items, {:ok, []}, fn
      :public, {:ok, acc} ->
        {:cont, {:ok, [:public | acc]}}

      text, {:ok, acc} when is_binary(text) ->
        case range(text) do
          {:ok, range} -> {:cont, {:ok, [range | acc]}}
          :error -> {:halt, {:error, "#{inspect(text)} is not an address range"}}
        end

      other, _ ->
        {:halt, {:error, "#{inspect(other)} is neither :public nor an address range"}}
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  def policy(other), do: {:error, "a policy is a list, not #{inspect(other)}"}

  @doc """
  Returns `{:ok, range}` for CIDR text such as `"10.0.0.0/8"`, or
  `:error`. A bare address is a range of one.
  """
  def range(text) do
    {address, bits} =
      case String.split(text, "/") do
        [address] -> {address, nil}
        [address, bits] -> {address, bits}
        _ -> {nil, nil}
      end

    with true <- is_binary(address),
         {:ok, ip} <- :inet.parse_strict_address(String.to_charlist(address)),
         {family, n} = integer(ip),
         max = if(family == 4, do: 32, else: 128),
         {:ok, bits} <- bits(bits, max) do
      {:ok, {family, n, bits}}
    else
      _ -> :error
    end
  end

  defp bits(nil, max), do: {:ok, max}

  defp bits(text, max) do
    case Integer.parse(text) do
      {n, ""} when n >= 0 and n <= max -> {:ok, n}
      _ -> :error
    end
  end

  @doc "Returns true when `policy` allows a connection to `ip`."
  def allowed?(ip, policy) do
    unwrapped = unwrap(ip)

    Enum.any?(policy, fn
      :public -> public?(unwrapped)
      range -> within?(ip, range) or within?(unwrapped, range)
    end)
  end

  @doc """
  Returns the IPv4 address inside an IPv4-mapped or NAT64 address, or
  `ip` itself.
  """
  def unwrap({0, 0, 0, 0, 0, 0xFFFF, a, b}), do: v4(a, b)
  def unwrap({0x64, 0xFF9B, 0, 0, 0, 0, a, b}), do: v4(a, b)
  def unwrap(ip), do: ip

  @doc """
  Returns the address to connect to for `ip`: the IPv4 address inside an
  IPv4-mapped one, which is the same host, and `ip` otherwise. A NAT64
  address stays as it is, since only the translator reaches it.
  """
  def connectable({0, 0, 0, 0, 0, 0xFFFF, a, b}), do: v4(a, b)
  def connectable(ip), do: ip

  @doc "Returns true when `ip`, unwrapped, is on the public internet."
  def public?(ip) do
    {family, _} = integer(ip)
    ranges = if family == 4, do: refused_v4(), else: refused_v6()
    not Enum.any?(ranges, &within?(ip, &1))
  end

  defp v4(a, b), do: {a >>> 8, a &&& 0xFF, b >>> 8, b &&& 0xFF}

  defp within?(ip, {family, prefix, bits}) do
    case integer(ip) do
      {^family, n} ->
        shift = if(family == 4, do: 32, else: 128) - bits
        n >>> shift == prefix >>> shift

      _ ->
        false
    end
  end

  defp integer({a, b, c, d}), do: {4, a <<< 24 ||| b <<< 16 ||| c <<< 8 ||| d}

  defp integer({_, _, _, _, _, _, _, _} = ip),
    do: {6, ip |> Tuple.to_list() |> Enum.reduce(0, fn group, acc -> acc <<< 16 ||| group end)}

  # Parse the ranges once per call: 22 short strings cost less than a
  # request's first packet, and parsing at compile time would need the
  # module's own functions before they exist.
  defp refused_v4, do: Enum.map(@refused_v4, &range!/1)
  defp refused_v6, do: Enum.map(@refused_v6, &range!/1)

  defp range!(text) do
    {:ok, range} = range(text)
    range
  end
end
