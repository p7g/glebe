# Measures what an operation on a symbol costs, with the loops in
# bench/symbols.glebe: a comparison with a symbol constant, a chain of
# three such comparisons, a map read and write with a symbol as the key,
# and a call of another actor's handler.
#
#     heavy --budget 5m -- mix run bench/symbols.exs [key=value ...]
#
# Each `key=value` is a compile option, as in bench/core.exs. The runs are
# interleaved, and each time is the median over the rounds. `op_ns` is the
# time per pass less the time per pass of `base`, the same loop without
# the operation.

alias Glebe.{Code, Heap, Turn, Value}

opts =
  Enum.map(System.argv(), fn opt ->
    [key, value] = String.split(opt, "=", parts: 2)
    {String.to_atom(key), String.to_atom(value)}
  end)

n = 100_000
sym = &Value.from_elixir/1

symbol_map = fn ->
  Heap.new_map(for {name, i} <- Enum.with_index(~w(inc move print loop)a), do: {sym.(name), i})
end

int_map = fn -> Heap.new_map(for i <- 1..4, do: {i, i}) end

# {name, function, the arguments before the count}
programs = [
  {"base", "base", fn -> [nil, nil] end},
  {"k == :inc, equal", "eq", fn -> [sym.(:inc), nil] end},
  {"k == :inc, another symbol", "eq", fn -> [sym.(:move), nil] end},
  {"k == :inc, an integer", "eq", fn -> [5, nil] end},
  {"k == :initialize, equal", "eq_long", fn -> [sym.(:initialize), nil] end},
  {"k == :initialize, another symbol", "eq_long", fn -> [sym.(:unsubscribe), nil] end},
  {"k == :upgrade_failed, equal", "eq_longer", fn -> [sym.(:upgrade_failed), nil] end},
  {"k == :upgrade_failed, another symbol", "eq_longer", fn -> [sym.(:_retry_failed), nil] end},
  {"k == m, equal symbols", "eq_values", fn -> [sym.(:inc), sym.(:inc)] end},
  {"k == m, different symbols", "eq_values", fn -> [sym.(:inc), sym.(:move)] end},
  {"k == 1, equal", "eq_int", fn -> [1, nil] end},
  {"three symbols, first", "chain", fn -> [sym.(:inc), nil] end},
  {"three symbols, third", "chain", fn -> [sym.(:print), nil] end},
  {"three symbols, none", "chain", fn -> [sym.(:loop), nil] end},
  {"three integers, third", "chain_int", fn -> [3, nil] end},
  {"three integers, none", "chain_int", fn -> [4, nil] end},
  {"m[k], symbol key", "map_read", fn -> [sym.(:print), symbol_map.()] end},
  {"Map.get(m, k), symbol key", "map_get", fn -> [sym.(:print), symbol_map.()] end},
  {"m[k] = i, symbol key", "map_write", fn -> [sym.(:print), symbol_map.()] end},
  {"m[k], integer key", "map_read", fn -> [3, int_map.()] end},
  {"m[k] = i, integer key", "map_write", fn -> [3, int_map.()] end}
]

rounds = 11
source = File.read!(Path.join(__DIR__, "symbols.glebe"))
{:ok, %{"main" => module}} = Glebe.load(%{"main" => source}, opts)

{_, monitor} =
  :erlang.spawn_opt(
    fn ->
      runners =
        for {name, fun, make} <- programs do
          index = Map.fetch!(module.functions, fun)

          run = fn ->
            Heap.scratch(fn ->
              args = make.() ++ [n]

              {time, {:ok, _value, _, fuel}} =
                :timer.tc(fn ->
                  Turn.run({}, 1_000_000_000_000, fn -> Code.call(module.hash, index, args) end)
                end)

              {time, fuel}
            end)
          end

          {name, run}
        end

      for {_, run} <- runners, do: run.()

      times =
        for _ <- 1..rounds do
          for {name, run} <- runners, into: %{} do
            :erlang.garbage_collect()
            {name, elem(run.(), 0)}
          end
        end

      per_pass = fn name ->
        median = times |> Enum.map(& &1[name]) |> Enum.sort() |> Enum.at(div(rounds, 2))
        median * 1000 / n
      end

      IO.puts("options: #{inspect(opts)}")
      IO.puts(Enum.join(~w(program fuel/pass ns/pass op_ns), "\t"))

      for {name, run} <- runners do
        {_, fuel} = run.()
        ns = per_pass.(name)
        op = if name == "base", do: ns, else: ns - per_pass.("base")

        IO.puts(
          Enum.join(
            [name, Float.round(fuel / n, 1), Float.round(ns, 1), Float.round(op, 1)],
            "\t"
          )
        )
      end
    end,
    [:monitor, min_heap_size: 4_000_000]
  )

receive do
  {:DOWN, ^monitor, _, _, :normal} -> :ok
  {:DOWN, ^monitor, _, _, reason} -> IO.inspect(reason)
end

# A call of a handler: from Elixir, and from one Glebe actor to another.
limits = %{fuel: 1_000_000_000_000, watchdog: 24 * 3600 * 1000}
calls = 20_000

median = fn fun ->
  for(_ <- 1..rounds, do: elem(:timer.tc(fun), 0)) |> Enum.sort() |> Enum.at(div(rounds, 2))
end

{:ok, counter} = Glebe.Actor.start(module, "Counter", limits)

from_elixir =
  median.(fn -> for _ <- 1..calls, do: {:ok, _} = Glebe.Actor.call(counter, {:inc, 1}) end)

Glebe.Actor.stop(counter)
{:ok, driver} = Glebe.Actor.start(module, "Driver", limits)
from_glebe = median.(fn -> {:ok, _} = Glebe.Actor.call(driver, {:run, calls}) end)
Glebe.Actor.stop(driver)

IO.puts("call of a handler from Elixir\t\t#{Float.round(from_elixir * 1000 / calls, 0)}\tns")

IO.puts(
  "call of a handler from another actor\t\t#{Float.round(from_glebe * 1000 / calls, 0)}\tns"
)
