# Measures what one list or map operation costs, by kind of operation and
# by size, with the loops in bench/lists.glebe.
#
#     heavy --budget 5m -- mix run bench/lists.exs [name ...] [key=value ...]
#
# Each `key=value` is a compile option, as in bench/core.exs. The runs are
# interleaved, and each time is the median over the rounds. `op_ns` is the
# time per pass less the time per pass of the loop named in the `less`
# column, which is the same loop without the operation. `words` is the
# garbage per pass, in words reclaimed, which repeats exactly where a time
# doesn't.
#
# A program named `read@30000` runs `read` on a list of 30,000 elements,
# at an element in the middle. `build@8` builds a list of 8 elements per
# pass, and its time is for the whole list. `pop_each@40` pops every
# element of many lists of 40 elements. `map_` programs run the same function on a
# map with the integer keys 0 to size - 1, and `smap_` programs on a map
# with string keys.

alias Glebe.{Code, Heap, Turn}

{opts, names} = Enum.split_with(System.argv(), &String.contains?(&1, "="))

opts =
  Enum.map(opts, fn opt ->
    [key, value] = String.split(opt, "=", parts: 2)
    {String.to_atom(key), String.to_atom(value)}
  end)

n = 100_000
sizes = [4, 100, 30_000]

list = fn size -> fn -> [Heap.new_list(Enum.to_list(1..size)), div(size, 2), n] end end

# `n` elements in lists of `size` elements each.
lists = fn size ->
  fn ->
    [Heap.new_list(for _ <- 1..div(n, size), do: Heap.new_list(Enum.to_list(1..size))), size, n]
  end
end

int_map = fn size ->
  fn -> [Heap.new_map(for i <- 0..(size - 1), do: {i, i}), div(size, 2), n] end
end

string_map = fn size ->
  fn -> [Heap.new_map(for i <- 0..(size - 1), do: {"key#{i}", i}), "key#{div(size, 2)}", n] end
end

# {name, function, arguments, passes, the program it is compared with}
programs =
  [{"base", "base", list.(4), n, nil}] ++
    for size <- sizes,
        {fun, less} <- [
          {"read", "base"},
          {"write", "base"},
          {"add", "base"},
          {"read_write", "base"},
          {"len", "base"},
          {"push", "base"},
          {"push_pop", "push"},
          {"push_write", "push"},
          {"walk_base", nil},
          {"walk", "walk_base"},
          {"walk_write", "walk_base"}
        ] do
      less = if less in [nil, "base"], do: less, else: "#{less}@#{size}"
      {"#{fun}@#{size}", fun, list.(size), n, less}
    end

programs =
  programs ++
    [
      {"pop@100000", "pop", fn -> [Heap.new_list(Enum.to_list(1..n)), 0, n] end, n, "base"},
      {"pop_each@40", "pop_each", lists.(40), n, nil},
      {"pop_each@1000", "pop_each", lists.(1000), n, nil},
      {"pop_push@30000", "pop_push", list.(30_000), n, "base"},
      {"pop_read@100000", "pop_read", fn -> [Heap.new_list(Enum.to_list(0..n)), 0, n] end, n,
       "base"},
      {"pop_write@100000", "pop_write", fn -> [Heap.new_list(Enum.to_list(0..n)), 0, n] end, n,
       "base"},
      {"each@4", "each", list.(4), 4, nil},
      {"each@100", "each", list.(100), 100, nil},
      {"each@30000", "each", list.(30_000), 30_000, nil},
      {"tuple_read", "tuple_read", fn -> [nil, 2, n] end, n, "base"},
      {"build@8", "build", fn -> [nil, 8, div(n, 8)] end, div(n, 8), nil},
      {"build@32", "build", fn -> [nil, 32, div(n, 32)] end, div(n, 32), nil},
      {"build@100", "build", fn -> [nil, 100, div(n, 100)] end, div(n, 100), nil}
    ] ++
    for {prefix, make} <- [{"map_", int_map}, {"smap_", string_map}],
        size <- [4, 30_000],
        fun <- ["read", "write", "add", "map_get"] do
      {"#{prefix}#{fun}@#{size}", fun, make.(size), n, "base"}
    end

programs =
  if names == [] do
    programs
  else
    wanted = fn name ->
      Enum.any?(names, &(name == &1 or String.starts_with?(name, &1 <> "@")))
    end

    needed = for {name, _, _, _, less} <- programs, wanted.(name), less, do: less
    Enum.filter(programs, fn {name, _, _, _, _} -> wanted.(name) or name in needed end)
  end

rounds = 11

# Run in a process with a heap large enough that no collection runs
# while a program is timed.
{_, monitor} =
  :erlang.spawn_opt(
    fn ->
      {:ok, %{"main" => module}} =
        Glebe.load(%{"main" => File.read!(Path.join(__DIR__, "lists.glebe"))}, opts)

      # Returns `{microseconds, fuel, words}` for one run. The list or map
      # is built before the clock starts.
      runners =
        for {name, fun, make, passes, less} <- programs do
          index = Map.fetch!(module.functions, fun)

          run = fn ->
            Heap.scratch(fn ->
              args = make.()
              :erlang.garbage_collect()
              {_, before, _} = :erlang.statistics(:garbage_collection)

              {time, {:ok, _value, _, fuel}} =
                :timer.tc(fn ->
                  Turn.run({}, 1_000_000_000_000, fn -> Code.call(module.hash, index, args) end)
                end)

              # Drop the list or map, so only what the run left behind
              # counts.
              :erlang.garbage_collect()
              {_, later, _} = :erlang.statistics(:garbage_collection)
              {time, fuel, later - before}
            end)
          end

          {name, passes, less, run}
        end

      for {_, _, _, run} <- runners, do: run.()

      times =
        for _ <- 1..rounds do
          for {name, _, _, run} <- runners, into: %{}, do: {name, elem(run.(), 0)}
        end

      per_pass =
        for {name, passes, _, _} <- runners, into: %{} do
          median = times |> Enum.map(& &1[name]) |> Enum.sort() |> Enum.at(div(rounds, 2))
          {name, median * 1000 / passes}
        end

      IO.puts("options: #{inspect(opts)}")
      IO.puts(Enum.join(~w(program fuel/pass ns/pass op_ns less words/pass), "\t"))

      for {name, passes, less, run} <- runners do
        {_, fuel, words} = run.()
        ns = per_pass[name]
        op = if less, do: ns - per_pass[less], else: ns

        IO.puts(
          Enum.join(
            [
              name,
              Float.round(fuel / passes, 1),
              Float.round(ns, 1),
              Float.round(op, 1),
              less || "-",
              Float.round(words / passes, 1)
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
