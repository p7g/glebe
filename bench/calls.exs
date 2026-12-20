# Measures what one call costs, by kind of call, with the loops in
# bench/calls.glebe.
#
#     heavy --budget 5m -- mix run bench/calls.exs [name ...] [key=value ...]
#
# Each `key=value` is a compile option, as in bench/core.exs. The runs of
# the programs are interleaved, and each time is the median over the
# rounds. `call_ns` is the time per pass less the time per pass of `base`,
# the same loop without a call (for `any`, less `push_base`). `words` is the garbage per pass, in words
# reclaimed, which repeats exactly where a time doesn't.

alias Glebe.{Code, Heap, Turn}

{opts, names} = Enum.split_with(System.argv(), &String.contains?(&1, "="))

opts =
  Enum.map(opts, fn opt ->
    [key, value] = String.split(opt, "=", parts: 2)
    {String.to_atom(key), String.to_atom(value)}
  end)

sources = %{
  "main" => File.read!(Path.join(__DIR__, "calls.glebe")),
  "calls_lib" => File.read!(Path.join(__DIR__, "calls_lib.glebe"))
}

n = 100_000

# {name, arguments, passes}
programs =
  ~w(base call0 call1 call2 call3 call5 call_expr call_stmt tail lambda capture by_name builtin
     cross callback push_base any)
  |> Enum.map(&{&1, [n], n})
  |> Kernel.++([{"fib", [24], 150_049}, {"helper", [n], n}])

programs =
  if names == [], do: programs, else: Enum.filter(programs, &(elem(&1, 0) in ["base" | names]))

rounds = 15

# Run in a process with a heap large enough that no collection runs
# while a program is timed.
{_, monitor} =
  :erlang.spawn_opt(
    fn ->
      {:ok, %{"main" => module}} = Glebe.load(sources, opts)

      runners =
        for {name, args, passes} <- programs do
          {index, fields} =
            case module.functions do
              %{^name => index} -> {index, {}}
              _ -> {module.actors["Walker"].handlers[name], {0}}
            end

          run = fn ->
            Heap.scratch(fn ->
              {:ok, value, _, fuel} =
                Turn.run(fields, 1_000_000_000_000, fn -> Code.call(module.hash, index, args) end)

              {fuel, value}
            end)
          end

          {name, passes, run}
        end

      words = fn run ->
        :erlang.garbage_collect()
        {_, before, _} = :erlang.statistics(:garbage_collection)
        run.()
        :erlang.garbage_collect()
        {_, later, _} = :erlang.statistics(:garbage_collection)
        later - before
      end

      for {_, _, run} <- runners, do: run.()

      times =
        for _ <- 1..rounds do
          for {name, _, run} <- runners, into: %{} do
            :erlang.garbage_collect()
            {name, elem(:timer.tc(run), 0)}
          end
        end

      median = fn name ->
        times |> Enum.map(& &1[name]) |> Enum.sort() |> Enum.at(div(rounds, 2))
      end

      base = median.("base") * 1000 / n
      IO.puts("options: #{inspect(opts)}")
      IO.puts(Enum.join(~w(program fuel/pass ns/pass call_ns words/pass), "\t"))

      for {name, passes, run} <- runners do
        {fuel, _} = run.()
        ns = median.(name) * 1000 / passes
        # `fib` and `tail` have no loop around the call.
        call =
          cond do
            name in ["fib", "tail", "base", "push_base"] -> ns
            name == "any" -> ns - median.("push_base") * 1000 / n
            true -> ns - base
          end

        IO.puts(
          Enum.join(
            [
              name,
              Float.round(fuel / passes, 1),
              Float.round(ns, 1),
              Float.round(call, 1),
              Float.round(words.(run) / passes, 1)
            ],
            "\t"
          )
        )
      end
    end,
    [:monitor, min_heap_size: 4_000_000]
  )

receive do
  {:DOWN, ^monitor, _, _, _} -> :ok
end
