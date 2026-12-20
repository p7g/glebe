# Measures what it costs to send a list from one actor to another, whole
# and by part: packing it (`Glebe.Value.pack/3`), the BEAM's copy of the
# message, and unpacking it into the receiver's heap.
#
#     heavy --budget 5m -- mix run bench/relay.exs
#
# `relay` is a call of bench/workloads/relay.glebe's Holder, which sends
# the list it holds to a Taker and gets a short answer back, less the
# same call with nil in place of the list. The parts are timed alone in
# one process. Each time is a median, in ns per element.

alias Glebe.{Cost, Heap, Ops, Turn, Value}

rounds = 15
median = fn times -> times |> Enum.sort() |> Enum.at(div(length(times), 2)) end

# Returns the median time of `fun` in microseconds. A short `fun` runs
# `reps` times per timing.
time = fn reps, fun ->
  median.(
    for _ <- 1..rounds do
      {t, _} = :timer.tc(fn -> for _ <- 1..reps, do: fun.() end)
      t / reps
    end
  )
end

symbols = ~w(inc move print loop)a

cases =
  [
    {"integers", 16, fn i -> rem(i * 7, 256) end},
    {"integers", 1000, fn i -> rem(i * 7, 256) end},
    {"integers", 65_536, fn i -> rem(i * 7, 256) end},
    {"floats", 1000, fn i -> i * 0.5 end},
    {"floats", 65_536, fn i -> i * 0.5 end},
    {"symbols", 1000, fn i -> Enum.at(symbols, rem(i, 4)) end},
    {"strings", 16, fn i -> "string #{i}" end},
    {"strings", 1000, fn i -> "string #{i}" end},
    {"integers and one list", 1000, fn i -> if i == 500, do: [1], else: i end}
  ]

source = File.read!(Path.join(__DIR__, "workloads/relay.glebe"))
{:ok, %{"main" => module}} = Glebe.load(%{"main" => source})
limits = %{fuel: 1_000_000_000, message: 10_000_000}

# Returns the median time of a relay of `value` in microseconds, and the
# fuel the holder and the taker used.
relay = fn value, reps ->
  {:ok, holder} = Glebe.Actor.start(module, "Holder", limits)
  {:ok, taker} = Glebe.Actor.start(module, "Taker", limits)
  ref = %Glebe.Ref{pid: taker, gates: []}
  {:ok, nil} = Glebe.Actor.call(holder, {:hold, value}, 60_000, 10_000_000)
  call = fn -> {:ok, _} = Glebe.Actor.call(holder, {:relay, ref}, 60_000) end
  for _ <- 1..3, do: call.()
  us = time.(reps, call)
  fuel = {Glebe.Actor.last_fuel(holder), Glebe.Actor.last_fuel(taker)}
  Glebe.Actor.stop(holder)
  Glebe.Actor.stop(taker)
  {us, fuel}
end

{empty, _} = relay.(nil, 200)
IO.puts("a relay of nil: #{Float.round(empty, 1)} us")

IO.puts(
  Enum.join(
    ~w(list size relay_us relay elements_as_list pack copy unpack parts fuel),
    "\t"
  )
)

echo =
  spawn(fn ->
    loop = fn loop ->
      receive do
        {from, _payload} ->
          send(from, :ok)
          loop.(loop)
      end
    end

    loop.(loop)
  end)

for {label, n, element} <- cases do
  items = for i <- 0..(n - 1), do: element.(i)
  reps = max(div(20_000, n), 1)
  {whole, {sent, taken}} = relay.(items, reps)

  parent = self()

  {_, monitor} =
    :erlang.spawn_opt(
      fn ->
        {:ok, parts, _, _} =
          Turn.run({}, 1_000_000_000_000, fn ->
            {:obj, id} = list = Value.from_elixir(items)
            message = Ops.tuple([Ops.symbol("take"), list])
            as_list = time.(reps, fn -> Heap.list_items(id) end)

            pack =
              time.(reps, fn -> Value.pack(message, 10_000_000, &Cost.charge("message", &1)) end)

            {packed, _} = Value.pack(message, 10_000_000)

            round_trip = fn payload ->
              time.(reps, fn ->
                send(echo, {self(), payload})

                receive do
                  :ok -> :ok
                end
              end)
            end

            copy = round_trip.(packed) - round_trip.(nil)

            unpack =
              time.(reps, fn -> Heap.scratch(fn -> Turn.alloc(Value.unpack(packed)) end) end)

            {as_list, pack, copy, unpack}
          end)

        send(parent, {:parts, parts})
      end,
      [:monitor, min_heap_size: 1_000_000]
    )

  receive do
    {:parts, {as_list, pack, copy, unpack}} ->
      per = fn us -> Float.round(us * 1000 / n, 1) end

      IO.puts(
        Enum.join(
          [
            label,
            n,
            Float.round(whole, 1),
            per.(whole - empty),
            per.(as_list),
            per.(pack),
            per.(copy),
            per.(unpack),
            per.(pack + copy + unpack),
            "#{sent}+#{taken}"
          ],
          "\t"
        )
      )

    {:DOWN, ^monitor, _, _, reason} ->
      IO.inspect(reason)
  end

  receive do
    {:DOWN, ^monitor, _, _, _} -> :ok
  end
end
