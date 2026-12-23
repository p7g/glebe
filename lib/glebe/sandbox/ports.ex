defmodule Glebe.Sandbox.Ports do
  @moduledoc false
  # Picks the loopback ports a run gets, and keeps the run from listening
  # on them at any address but a loopback one.
  #
  # Seatbelt can't do the second part. Its "localhost" matches every
  # address of this machine and the wildcard address, and it checks
  # neither `accept` nor the peer. So on macOS the host binds each port
  # itself, at the wildcard addresses and at every address of the machine
  # that isn't loopback, and listens on none of them. The kernel then
  # refuses the run's bind to any of these with EADDRINUSE, whatever
  # options its socket has, because ours don't set SO_REUSEPORT. It
  # allows a bind to 127.0.0.1 or ::1 on a socket with SO_REUSEADDR.
  #
  # The bind to the wildcard address also reserves the port: it fails
  # while any other socket holds the port, another Glebe host's included.

  require Logger

  # `sockets` maps `{port, address}` to the socket bound there.
  @enforce_keys [:ports, :sockets, :hold?]
  defstruct @enforce_keys

  @wildcards [
    %{family: :inet, addr: :any},
    %{family: :inet6, addr: :any, scope_id: 0, flowinfo: 0}
  ]

  @doc false
  # Returns what a run without ports holds.
  def none, do: %__MODULE__{ports: [], sockets: %{}, hold?: false}

  @doc false
  # Returns `{:ok, first..last}` with the host's option `range` checked,
  # or `{:error, message}`. It must hold `count` ports for each of `runs`
  # runs and none of the ports `never`, and overlap none of the ranges
  # `ephemeral`.
  def range(first..last//1 = range, count, runs, never, ephemeral) do
    cond do
      not (is_list(never) and Enum.all?(never, &(is_integer(&1) and &1 in 0..65_535))) ->
        {:error, "never_ports is a list of ports"}

      first < 1024 or last > 65_535 ->
        {:error, "port_range lies between 1024 and 65535"}

      port = Enum.find(never, &(&1 in range)) ->
        {:error, "port_range holds #{port}, which never_ports excludes"}

      taken = Enum.find(ephemeral, &(not Range.disjoint?(&1, range))) ->
        {:error, "port_range overlaps #{inspect(taken)}, which the system picks ports from"}

      Range.size(range) < count * runs ->
        {:error, "port_range holds fewer than ports * max_runs ports"}

      true ->
        {:ok, range}
    end
  end

  def range(_range, _count, _runs, _never, _ephemeral),
    do: {:error, "port_range is a range of ports, such as 21000..21999"}

  @doc false
  # Returns `{:ok, ranges}` with the ranges the system picks the port of
  # a socket from when a program names none, or `:error`.
  def ephemeral(:macos) do
    names = for name <- ~w(first last hifirst hilast), do: "net.inet.ip.portrange." <> name

    with {out, 0} <- System.cmd("/usr/sbin/sysctl", ["-n" | names], stderr_to_stdout: true),
         [first, last, hifirst, hilast] <- integers(out) do
      {:ok, [ascending(first, last), ascending(hifirst, hilast)]}
    else
      _ -> :error
    end
  end

  def ephemeral(:linux) do
    with {:ok, text} <- File.read("/proc/sys/net/ipv4/ip_local_port_range"),
         [first, last] <- integers(text) do
      {:ok, [ascending(first, last)]}
    else
      _ -> :error
    end
  end

  defp integers(text) do
    for word <- String.split(text), {n, ""} <- [Integer.parse(word)], do: n
  end

  defp ascending(a, b), do: min(a, b)..max(a, b)//1

  @doc false
  # Returns `{:ok, held, next}` with `count` ports of `range` that are in
  # neither `used` nor use on this machine, looking from `next` on and
  # around the end. `next` is where the following call should look, which
  # leaves an ended run's ports alone for as long as the range allows.
  # Returns `{:error, message}` when there aren't enough.
  #
  # Holds the ports for the calling process when `hold?`, and otherwise
  # only picks their numbers.
  def take(range, next, count, used, hold?) do
    first..last//1 = range
    order = Enum.concat(next..last//1, first..(next - 1)//1)
    take(order, count, used, %{none() | hold?: hold?})
  end

  defp take(order, 0, _used, held),
    do: {:ok, %{held | ports: Enum.sort(held.ports)}, List.first(order)}

  defp take([], _count, _used, held) do
    release(held)
    {:error, "too few ports of the sandbox's range are free"}
  end

  defp take([port | order], count, used, held) do
    case if(port in used, do: :taken, else: hold(held, port)) do
      {:ok, held} ->
        take(order, count - 1, used, held)

      :taken ->
        take(order, count, used, held)

      {:error, reason} ->
        release(held)
        {:error, "can't hold port #{port}: #{:inet.format_error(reason)}"}
    end
  end

  # Returns `{:ok, held}` with `port` added, `:taken` when some socket on
  # the machine has it, or `{:error, reason}`.
  defp hold(%{hold?: false} = held, port), do: {:ok, %{held | ports: [port | held.ports]}}

  defp hold(held, port) do
    case bind_all(%{held | ports: [port], sockets: %{}}, @wildcards ++ addresses()) do
      {:ok, new} ->
        {:ok, %{held | ports: [port | held.ports], sockets: Map.merge(held.sockets, new.sockets)}}

      {other, new} ->
        release(new)
        other
    end
  end

  @doc false
  # Makes the process `pid` the owner of the held sockets, which close
  # when it ends.
  def give(held, pid) do
    for {_, socket} <- held.sockets,
        do: :socket.setopt(socket, {:otp, :controlling_process}, pid)

    :ok
  end

  @doc false
  # Frees the ports.
  def release(held) do
    for {_, socket} <- held.sockets, do: :socket.close(socket)
    :ok
  end

  @doc false
  # Holds the ports at the addresses the machine got since the last call.
  # Returns `{:ok, held}`, or `{:taken, held}` when some socket already
  # has one of the ports at such an address.
  def refresh(%__MODULE__{hold?: false} = held), do: {:ok, held}

  def refresh(held) do
    case bind_all(held, addresses()) do
      {{:error, reason}, held} ->
        # Fail closed: the run could listen at an address we don't hold.
        Logger.warning("a sandbox can't hold its ports: #{:inet.format_error(reason)}")
        {:taken, held}

      other ->
        other
    end
  end

  # Binds each port of `held` at each of `addresses` where it isn't bound
  # yet. Returns `{:ok, held}`, or `{:taken | {:error, reason}, held}` at
  # the first bind that fails. Skips an address that isn't ready yet or
  # is gone again, where no other socket can bind either.
  defp bind_all(held, addresses) do
    missing =
      for port <- held.ports,
          address <- addresses,
          not is_map_key(held.sockets, {port, address}),
          do: {port, address}

    Enum.reduce_while(missing, {:ok, held}, fn {port, address} = key, {:ok, held} ->
      case bind(port, address) do
        {:ok, socket} -> {:cont, {:ok, put_in(held.sockets[key], socket)}}
        {:error, :eaddrnotavail} -> {:cont, {:ok, held}}
        {:error, :eaddrinuse} -> {:halt, {:taken, held}}
        {:error, reason} -> {:halt, {{:error, reason}, held}}
      end
    end)
  end

  defp bind(port, address) do
    with {:ok, socket} <- :socket.open(address.family, :stream, :tcp) do
      # Without SO_REUSEADDR, the bind to the wildcard address fails when
      # any socket has the port. The others need it, since our own
      # wildcard sockets have the port by then.
      if address.addr != :any, do: :ok = :socket.setopt(socket, {:socket, :reuseaddr}, true)
      if address.family == :inet6, do: :ok = :socket.setopt(socket, {:ipv6, :v6only}, true)

      with {:error, reason} <- :socket.bind(socket, Map.put(address, :port, port)) do
        :socket.close(socket)
        {:error, reason}
      else
        :ok -> {:ok, socket}
      end
    end
  end

  # Returns the machine's addresses other than 127.0.0.0/8 and ::1.
  defp addresses do
    {:ok, interfaces} = :net.getifaddrs()

    for %{addr: %{family: family, addr: addr} = address} <- interfaces,
        family in [:inet, :inet6],
        not loopback?(addr),
        uniq: true,
        do: Map.take(address, [:family, :addr, :scope_id, :flowinfo])
  end

  defp loopback?({127, _, _, _}), do: true
  defp loopback?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  defp loopback?(_), do: false
end
