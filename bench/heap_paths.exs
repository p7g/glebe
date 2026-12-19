# Measures what one `List.push`, one list element write and one map write
# cost on the heap as it is, and with shorter paths that keep the same
# stored objects, the same log for rollback and the same counters.
#
#     mix run bench/heap_paths.exs

defmodule HeapPaths do
  alias Glebe.{Heap, Turn}

  @n 65_536
  @stamp :glebe_stamp
  @heap :glebe_heap
  @count :glebe_bench_allocated

  def n, do: @n

  # The path `List.push` takes today.
  def push_today(list, i) when i < @n do
    Glebe.Builtins.Impl.list_push(list, i)
    push_today(list, i + 1)
  end

  def push_today(_list, _i), do: :ok

  # Skip the calls between the built-in and the object when the turn has
  # written the list already, so nothing needs logging.
  def push_lean({:obj, id} = list, i) when i < @n do
    case :erlang.get(id) do
      {:list, array, pushed, s} ->
        case :erlang.get(@stamp) do
          ^s ->
            :erlang.put(id, {:list, array, [i | pushed], s})
            heap = :erlang.get(@heap)
            :erlang.put(@heap, %{heap | allocated: heap.allocated + 1})

          _ ->
            Turn.put_heap(Heap.list_push(Turn.heap(), id, i))
        end
    end

    push_lean(list, i + 1)
  end

  def push_lean(_list, _i), do: :ok

  # As `push_lean`, with the allocation count under its own key.
  def push_counter({:obj, id} = list, i) when i < @n do
    case :erlang.get(id) do
      {:list, array, pushed, s} ->
        case :erlang.get(@stamp) do
          ^s ->
            :erlang.put(id, {:list, array, [i | pushed], s})
            :erlang.put(@count, :erlang.get(@count) + 1)

          _ ->
            Turn.put_heap(Heap.list_push(Turn.heap(), id, i))
        end
    end

    push_counter(list, i + 1)
  end

  def push_counter(_list, _i), do: :ok

  # As `push_lean`, without counting the allocation at all.
  def push_uncounted({:obj, id} = list, i) when i < @n do
    case :erlang.get(id) do
      {:list, array, pushed, s} ->
        case :erlang.get(@stamp) do
          ^s -> :erlang.put(id, {:list, array, [i | pushed], s})
          _ -> Turn.put_heap(Heap.list_push(Turn.heap(), id, i))
        end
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
      {:list, array, [], s} ->
        case :erlang.get(@stamp) do
          ^s -> :erlang.put(id, {:list, :array.set(i, i, array), [], s})
          _ -> Turn.put_heap(Heap.list_set(Turn.heap(), id, i, i))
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
                Turn.put_heap(Heap.map_put(Turn.heap(), id, key, i, nil))
            end

          _ ->
            Turn.put_heap(Heap.map_put(Turn.heap(), id, key, i, nil))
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
            {:ok, us, _heap, _fields, _used} =
              Turn.run(Heap.new(), {}, 1_000_000_000, fn ->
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

  def new_list(items), do: Turn.alloc(&Heap.new_list(&1, items))
  def new_map(pairs), do: Turn.alloc(&Heap.new_map(&1, pairs))
end

rows = [
  {"push, today", fn -> HeapPaths.new_list([]) end, &HeapPaths.push_today(&1, 0)},
  {"push, short path", fn -> HeapPaths.new_list([]) end, &HeapPaths.push_lean(&1, 0)},
  {"push, short path, count under its own key", fn -> HeapPaths.new_list([]) end,
   &HeapPaths.push_counter(&1, 0)},
  {"push, short path, not counted", fn -> HeapPaths.new_list([]) end,
   &HeapPaths.push_uncounted(&1, 0)},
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
