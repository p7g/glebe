# Measures what one `List.push`, one list element write and one map write
# cost on the heap, next to the same structure held in an Elixir variable
# and to paths that skip part of the bookkeeping.
#
#     mix run bench/heap_paths.exs

defmodule HeapPaths do
  alias Glebe.{Heap, Turn}

  @n 65_536
  @stamp :glebe_stamp
  @count :glebe_bench_allocated

  def n, do: @n

  # The path `List.push` takes today.
  def push_today(list, i) when i < @n do
    Glebe.Builtins.Impl.list_push(list, i)
    push_today(list, i + 1)
  end

  def push_today(_list, _i), do: :ok

  # A push that stores the new list and counts nothing.
  def push_uncounted({:obj, id} = list, i) when i < @n do
    case :erlang.get(id) do
      {:list, root, count, pushed, size, s} ->
        case :erlang.get(@stamp) do
          ^s -> :erlang.put(id, {:list, root, count, [i | pushed], size + 1, s})
          _ -> Heap.list_push(id, i)
        end

      # A short list holds its elements in a tuple.
      _ ->
        Heap.list_push(id, i)
    end

    push_uncounted(list, i + 1)
  end

  def push_uncounted(_list, _i), do: :ok

  # What Elixir does: add to a list held in a variable.
  def push_plain(acc, i) when i < @n, do: push_plain([i | acc], i + 1)
  def push_plain(acc, _i), do: acc

  def set_today(list, i) when i < @n do
    Glebe.Compile.set(list, i, i)
    set_today(list, i + 1)
  end

  def set_today(_list, _i), do: :ok

  def set_lean({:obj, id} = list, i) when i < @n do
    case :erlang.get(id) do
      {:list, root, size, [], size, s} ->
        case :erlang.get(@stamp) do
          ^s -> :erlang.put(id, {:list, Heap.Tree.set(root, size, i, i), size, [], size, s})
          _ -> Heap.list_set(id, i, i)
        end
    end

    set_lean(list, i + 1)
  end

  def set_lean(_list, _i), do: :ok

  def set_plain(array, i) when i < @n, do: set_plain(:array.set(i, i, array), i + 1)
  def set_plain(array, _i), do: array

  # One process dictionary entry per element, keyed by an integer built
  # from the list's id and the index. Every write is logged.
  def set_pdict(id, i) when i < @n do
    key = id * 4_294_967_296 + i
    old = :erlang.put(key, i)
    :erlang.put(:glebe_bench_log, [{key, old} | :erlang.get(:glebe_bench_log)])
    set_pdict(id, i + 1)
  end

  def set_pdict(_id, _i), do: :ok

  def get_today(list, i, acc) when i < @n,
    do: get_today(list, i + 1, acc + Glebe.Compile.get(list, i))

  def get_today(_list, _i, acc), do: acc

  def get_pdict(id, i, acc) when i < @n,
    do: get_pdict(id, i + 1, acc + :erlang.get(id * 4_294_967_296 + i))

  def get_pdict(_id, _i, acc), do: acc

  def put_today(map, i) when i < @n do
    Glebe.Compile.set(map, rem(i, 256), i)
    put_today(map, i + 1)
  end

  def put_today(_map, _i), do: :ok

  def put_lean({:obj, id} = map, i) when i < @n do
    key = rem(i, 256)

    case :erlang.get(id) do
      {:map, entries, next, s} ->
        case :erlang.get(@stamp) do
          ^s ->
            case entries do
              %{^key => {first, _, order}} ->
                :erlang.put(id, {:map, %{entries | key => {first, i, order}}, next, s})

              _ ->
                Heap.map_put(id, key, i, nil)
            end

          _ ->
            Heap.map_put(id, key, i, nil)
        end
    end

    put_lean(map, i + 1)
  end

  def put_lean(_map, _i), do: :ok

  def put_plain(map, i) when i < @n, do: put_plain(Map.put(map, rem(i, 256), i), i + 1)
  def put_plain(map, _i), do: map

  # Runs `fun` inside a turn in a fresh process and returns the best of
  # five timings, in nanoseconds per pass.
  def time(setup, fun) do
    parent = self()

    spawn_link(fn ->
      best =
        Enum.min(
          for _ <- 1..5 do
            {:ok, us, _fields, _used} =
              Turn.run({}, 1_000_000_000, fn ->
                :erlang.put(@count, 0)
                :erlang.put(:glebe_bench_log, [])
                state = setup.()
                {us, _} = :timer.tc(fn -> fun.(state) end)
                us
              end)

            us
          end
        )

      send(parent, {:best, best * 1000 / @n})
    end)

    receive do
      {:best, ns} -> ns
    end
  end

  def new_list(items), do: Turn.alloc(Heap.new_list(items))
  def new_map(pairs), do: Turn.alloc(Heap.new_map(pairs))
end

rows = [
  {"push, today", fn -> HeapPaths.new_list([]) end, &HeapPaths.push_today(&1, 0)},
  {"push, not counted", fn -> HeapPaths.new_list([]) end, &HeapPaths.push_uncounted(&1, 0)},
  {"push, Elixir list in a variable", fn -> [] end, &HeapPaths.push_plain(&1, 0)},
  {"list write, today", fn -> HeapPaths.new_list(List.duplicate(0, HeapPaths.n())) end,
   &HeapPaths.set_today(&1, 0)},
  {"list write, short path", fn -> HeapPaths.new_list(List.duplicate(0, HeapPaths.n())) end,
   &HeapPaths.set_lean(&1, 0)},
  {"list write, :array in a variable",
   fn -> :array.from_list(List.duplicate(0, HeapPaths.n()), nil) end,
   &HeapPaths.set_plain(&1, 0)},
  {"list write, one dictionary entry per element", fn -> 7 end, &HeapPaths.set_pdict(&1, 0)},
  {"list read, today", fn -> HeapPaths.new_list(List.duplicate(1, HeapPaths.n())) end,
   &HeapPaths.get_today(&1, 0, 0)},
  {"list read, one dictionary entry per element",
   fn ->
     HeapPaths.set_pdict(7, 0)
     7
   end, &HeapPaths.get_pdict(&1, 0, 0)},
  {"map write of 256 keys, today", fn -> HeapPaths.new_map([]) end, &HeapPaths.put_today(&1, 0)},
  {"map write of 256 keys, short path", fn -> HeapPaths.new_map([]) end,
   &HeapPaths.put_lean(&1, 0)},
  {"map write of 256 keys, Elixir map in a variable", fn -> %{} end, &HeapPaths.put_plain(&1, 0)}
]

IO.puts("operation\tns")

for {name, setup, fun} <- rows do
  IO.puts("#{name}\t#{Float.round(HeapPaths.time(setup, fun), 1)}")
end
