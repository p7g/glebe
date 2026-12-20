# A prototype of a list kept as one process dictionary entry per 32
# elements, timed next to the lists of `Glebe.Heap`.
#
#     heavy --budget 5m -- mix run bench/chunked_list.exs
#
# The prototype is `Chunked` below. It isn't used by the interpreter. It
# has what a version in `Glebe.Heap` would need: the index check, the
# undo record that puts back a failed turn's writes, push and pop at the
# end, the elements as an Elixir list (which `for` and packing a message
# take), the allocation count, and a collection that finds a dead list's
# entries and erases them.

defmodule Chunked do
  @moduledoc false
  # The process dictionary holds, for the list `id`:
  #
  #   id => {:chunks, size, last, pushed, stamp}
  #                                        the elements after the last full
  #                                        chunk, fewer than 32: those in
  #                                        the tuple `last`, then those in
  #                                        `pushed`, newest first
  #   key(id, c) => {stamp, e0, ..., e31}  chunk `c`, the elements from
  #                                        32 * c on
  #
  # A chunk's key is a negative integer worked out from the list's id and
  # the chunk's number, so no object holds a table of its chunks, and a
  # sweep of the dictionary's keys finds a chunk's list from the key.
  #
  # The key is `id * @spread + c`. The process dictionary picks a small
  # integer's place from its low bits alone, so the key's low bits must
  # differ from list to list and from chunk to chunk. With the id in the
  # high bits only (`id * 2^27 + c`), chunk 0 of every list landed in one
  # place, and 3,000 lists of 100 elements took 200 ns a push. @spread is
  # odd and above the largest chunk number, so the low bits mix both
  # parts and `div` and `rem` still give them back.
  # Each chunk carries the stamp of the turn that last wrote it, as an
  # object does, so a turn logs a chunk the first time it writes it.
  import Bitwise

  @stamp :glebe_stamp
  @log :chunked_log
  @next :chunked_next
  @allocated :glebe_allocated
  @first_id 1_000_000

  @spread 134_217_728 + 40_503

  defmacrop key(id, c) do
    quote do: -1 - (unquote(id) * @spread + unquote(c))
  end

  def begin do
    Glebe.Heap.begin()
    :erlang.put(@log, [])
  end

  def commit do
    :erlang.erase(@log)
    Glebe.Heap.commit()
  end

  @doc "Undoes the turn's writes and erases the chunks it added."
  def rollback do
    Enum.each(:erlang.erase(@log), fn
      {key, :none} -> :erlang.erase(key)
      {key, old} -> :erlang.put(key, old)
    end)

    Glebe.Heap.commit()
  end

  def new(items) do
    id =
      case :erlang.get(@next) do
        :undefined -> @first_id
        id -> id
      end

    :erlang.put(@next, id + 1)
    stamp = :erlang.get(@stamp)
    n = length(items)
    :erlang.put(id, {:chunks, n, fill(id, items, n, 0, stamp), [], stamp})
    bump(n + 1)
    id
  end

  defp fill(id, items, n, c, stamp) when n >= 32 do
    {chunk, rest} = :lists.split(32, items)
    :erlang.put(key(id, c), :erlang.list_to_tuple([stamp | chunk]))
    fill(id, rest, n - 32, c + 1, stamp)
  end

  defp fill(_id, items, _n, _c, _stamp), do: :erlang.list_to_tuple(items)

  def size(id), do: :erlang.element(2, :erlang.get(id))

  @doc "Returns element `index`, as `Glebe.Heap.list_get/2` does."
  def get(id, index) do
    case :erlang.get(id) do
      {:chunks, size, last, _, _} when is_integer(index) and index >= 0 and index < size ->
        c = index >>> 5
        at = index &&& 31

        cond do
          c != size >>> 5 -> :erlang.element(at + 2, :erlang.get(key(id, c)))
          at < tuple_size(last) -> :erlang.element(at + 1, last)
          true -> :erlang.element(at + 1, :erlang.element(3, settled(id)))
        end

      {:chunks, size, _, _, _} ->
        get(id, Glebe.Heap.index!(index, size, "list"))
    end
  end

  @doc "Sets element `index`, as `Glebe.Heap.list_set/3` does, without counting what it stores."
  def set(id, index, value) do
    case :erlang.get(id) do
      {:chunks, size, last, pushed, s} = old
      when is_integer(index) and index >= 0 and index < size ->
        c = index >>> 5
        at = index &&& 31

        cond do
          c != size >>> 5 ->
            key = key(id, c)
            chunk = :erlang.get(key)
            new = :erlang.setelement(at + 2, chunk, value)
            put(key, :erlang.element(1, chunk), chunk, new, 1)

          at < tuple_size(last) ->
            put(
              id,
              s,
              old,
              {:chunks, size, :erlang.setelement(at + 1, last, value), pushed, s},
              5
            )

          true ->
            {:chunks, size, last, [], s} = old = settled(id)
            put(id, s, old, {:chunks, size, :erlang.setelement(at + 1, last, value), [], s}, 5)
        end

      {:chunks, size, _, _, _} ->
        set(id, Glebe.Heap.index!(index, size, "list"), value)
    end
  end

  # Returns the header of the list `id` with the pushed elements moved
  # into `last`, and stores it without logging it, as `settled/1` of
  # `Glebe.Heap` does. At most 31 elements move.
  defp settled(id) do
    {:chunks, size, last, pushed, s} = :erlang.get(id)
    last = :erlang.list_to_tuple(:erlang.tuple_to_list(last) ++ :lists.reverse(pushed))
    header = {:chunks, size, last, [], s}
    :erlang.put(id, header)
    header
  end

  def push(id, value) do
    {:chunks, size, last, pushed, s} = old = :erlang.get(id)

    if (size &&& 31) == 31 do
      # The elements after the last full chunk make a full chunk now.
      key = key(id, size >>> 5)
      stamp = :erlang.get(@stamp)
      items = :erlang.tuple_to_list(last) ++ :lists.reverse([value | pushed])
      :erlang.put(key, :erlang.list_to_tuple([stamp | items]))
      # Log the new chunk, so a failed turn erases it.
      if stamp != :undefined, do: :erlang.put(@log, [{key, :none} | :erlang.get(@log)])
      put(id, s, old, {:chunks, size + 1, {}, [], s}, 5)
    else
      put(id, s, old, {:chunks, size + 1, last, [value | pushed], s}, 5)
    end

    bump(1)
  end

  @doc "Removes and returns the last element. Assumes the list isn't empty."
  def pop(id) do
    case :erlang.get(id) do
      {:chunks, size, last, [value | pushed], s} = old ->
        put(id, s, old, {:chunks, size - 1, last, pushed, s}, 5)
        value

      {:chunks, size, {}, [], s} = old ->
        key = key(id, (size >>> 5) - 1)
        chunk = :erlang.get(key)
        [stamp | items] = :erlang.tuple_to_list(chunk)
        {items, [value]} = :lists.split(31, items)
        # Log the chunk like a write of it, then erase it.
        if :erlang.get(@stamp) != :undefined and :erlang.get(@stamp) != stamp,
          do: :erlang.put(@log, [{key, chunk} | :erlang.get(@log)])

        :erlang.erase(key)
        put(id, s, old, {:chunks, size - 1, :erlang.list_to_tuple(items), [], s}, 5)
        value

      {:chunks, size, last, [], s} = old ->
        n = tuple_size(last)
        put(id, s, old, {:chunks, size - 1, :erlang.delete_element(n, last), [], s}, 5)
        :erlang.element(n, last)
    end
  end

  @doc "Returns the elements as an Elixir list."
  def items(id) do
    {:chunks, size, last, pushed, _} = :erlang.get(id)
    items(id, (size >>> 5) - 1, :erlang.tuple_to_list(last) ++ :lists.reverse(pushed))
  end

  defp items(_id, -1, acc), do: acc

  defp items(id, c, acc),
    do: items(id, c - 1, tl(:erlang.tuple_to_list(:erlang.get(key(id, c)))) ++ acc)

  @doc """
  Erases every list whose id isn't a key of `live`, and the chunks of
  each, in one pass over the dictionary's keys, as the sweep of
  `Glebe.Heap.collect/1` would.
  """
  def sweep(live) do
    for key <- :erlang.get_keys(), is_integer(key) do
      owner = if key < 0, do: div(-1 - key, @spread), else: key
      if owner >= @first_id and not is_map_key(live, owner), do: :erlang.erase(key)
    end

    :ok
  end

  # As `put/4` of `Glebe.Heap`. `at` is where `new` has its stamp.
  defp put(key, s, old, new, at) do
    case :erlang.get(@stamp) do
      ^s ->
        :erlang.put(key, new)

      :undefined ->
        :erlang.put(key, new)

      stamp ->
        :erlang.put(@log, [{key, old} | :erlang.get(@log)])
        :erlang.put(key, :erlang.setelement(at, new, stamp))
    end

    :ok
  end

  defp bump(n) do
    case :erlang.get(@allocated) do
      :undefined -> :erlang.put(@allocated, n)
      count -> :erlang.put(@allocated, count + n)
    end
  end
end

defmodule ChunkedBench do
  alias Glebe.Heap

  # Each loop does `n` operations and walks the list from its start,
  # going back to the start at its end.
  def read(_m, _l, _size, _j, 0, acc), do: acc

  def read(m, l, size, j, n, _acc) do
    v = if m == :chunked, do: Chunked.get(l, j), else: Heap.try_get(l, j, nil)
    read(m, l, size, next(j, size), n - 1, v)
  end

  def write(_m, _l, _size, _j, 0), do: :ok

  def write(m, l, size, j, n) do
    if m == :chunked, do: Chunked.set(l, j, n), else: Heap.try_set(l, j, n)
    write(m, l, size, next(j, size), n - 1)
  end

  def add(_m, _l, _size, _j, 0), do: :ok

  def add(:chunked, l, size, j, n) do
    Chunked.set(l, j, Chunked.get(l, j) + 1)
    add(:chunked, l, size, next(j, size), n - 1)
  end

  def add(:heap, l, size, j, n) do
    Heap.try_update(l, j, 1, fn a, b -> a + b end, :slow)
    add(:heap, l, size, next(j, size), n - 1)
  end

  defp next(j, size) when j + 1 == size, do: 0
  defp next(j, _size), do: j + 1

  def push(_m, _l, 0), do: :ok

  def push(m, l, n) do
    if m == :chunked, do: Chunked.push(l, n), else: Heap.list_push(l, n)
    push(m, l, n - 1)
  end

  # A push and then a read of the element pushed.
  def push_read(_m, _l, _size, 0, acc), do: acc

  def push_read(m, l, size, n, _acc) do
    v =
      if m == :chunked do
        Chunked.push(l, n)
        Chunked.get(l, size)
      else
        Heap.list_push(l, n)
        Heap.try_get(l, size, nil)
      end

    push_read(m, l, size + 1, n - 1, v)
  end

  def pop(_m, _l, 0), do: :ok

  def pop(m, l, n) do
    if m == :chunked, do: Chunked.pop(l), else: Heap.list_pop(l)
    pop(m, l, n - 1)
  end

  def sum([x | xs], acc), do: sum(xs, acc + x)
  def sum([], acc), do: acc

  def items(:chunked, l), do: Chunked.items(l)
  def items(:heap, l), do: Heap.list_items(l)

  def new(:chunked, items), do: Chunked.new(items)
  def new(:heap, items), do: elem(Heap.new_list(items), 1)

  def begin(:chunked), do: Chunked.begin()
  def begin(:heap), do: Heap.begin()
  def commit(:chunked), do: Chunked.commit()
  def commit(:heap), do: Heap.commit()

  # Runs `turns` turns that each write `per` elements `step` apart, and
  # end as `finish` says: `:commit`, or `:rollback` after a failure.
  def turns(_m, _l, _size, _j, 0, _per, _step, _finish), do: :ok

  def turns(m, l, size, j, turns, per, step, finish) do
    mark = begin(m)
    j = spread(m, l, size, j, per, step)

    case {finish, m} do
      {:commit, _} -> commit(m)
      {:rollback, :chunked} -> Chunked.rollback()
      {:rollback, :heap} -> Heap.rollback(mark)
    end

    turns(m, l, size, j, turns - 1, per, step, finish)
  end

  defp spread(_m, _l, _size, j, 0, _step), do: j

  defp spread(m, l, size, j, n, step) do
    if m == :chunked, do: Chunked.set(l, j, n), else: Heap.try_set(l, j, n)
    spread(m, l, size, rem(j + step, size), n - 1, step)
  end
end

ops = 300_000
rounds = 7

defmodule Churn do
  # Builds and drops a 3-word tuple per pass, so the process collects its
  # garbage as often as its heap size makes it.
  def run(0, acc), do: acc
  def run(n, _acc), do: run(n - 1, {n, n})
end

run = fn fun ->
  {_, monitor} =
    :erlang.spawn_opt(fn -> fun.() end, [:monitor, min_heap_size: 4_000_000])

  receive do
    {:DOWN, ^monitor, _, _, :normal} -> :ok
    {:DOWN, ^monitor, _, _, reason} -> IO.inspect(reason)
  end
end

median = fn times -> times |> Enum.sort() |> Enum.at(div(length(times), 2)) end

# Returns the median time of `fun.(state)` in ns per operation, with
# `setup` run before each timing and outside it.
time = fn count, setup, fun ->
  median.(
    for _ <- 1..rounds do
      # Erase the lists of the timing before, chunks included.
      Glebe.Heap.collect([])
      state = setup.()
      :erlang.garbage_collect()
      {t, _} = :timer.tc(fn -> fun.(state) end)
      t * 1000 / count
    end
  )
end

# The words a list of `size` small integers takes: its terms, and for
# each dictionary entry the 3-word pair that holds it and one slot of the
# dictionary's table.
memory = fn m, l ->
  keys = :erlang.get_keys() |> Enum.filter(&is_integer/1)

  keys =
    case m do
      :heap -> [l]
      :chunked -> Enum.filter(keys, &(&1 == l or &1 < 0))
    end

  Enum.sum(for key <- keys, do: :erts_debug.flat_size(:erlang.get(key)) + 4)
end

run.(fn ->
  IO.puts(
    Enum.join(
      ~w(size list read write add push push+read pop items collect_live collect_dead turn10_commit turn10_rollback words/element entries),
      "\t"
    )
  )

  for size <- [100, 1000, 30_000], m <- [:heap, :chunked] do
    items = Enum.to_list(1..size)
    fresh = fn -> ChunkedBench.new(m, items) end

    in_turn = fn ->
      ChunkedBench.begin(m)
      fresh.()
    end

    read = time.(ops, fresh, &ChunkedBench.read(m, &1, size, 0, ops, nil))
    write = time.(ops, in_turn, &ChunkedBench.write(m, &1, size, 0, ops))
    add = time.(ops, in_turn, &ChunkedBench.add(m, &1, size, 0, ops))
    ChunkedBench.commit(m)

    # Build the list by pushing, from empty, then pop every element.
    passes = max(div(ops, size), 1)

    push =
      time.(passes * size, fn -> nil end, fn _ ->
        for _ <- 1..passes, do: ChunkedBench.push(m, ChunkedBench.new(m, []), size)
      end)

    push_read =
      time.(100_000, fresh, &ChunkedBench.push_read(m, &1, size, 100_000, nil))

    pop =
      time.(
        passes * size,
        fn -> for _ <- 1..passes, do: fresh.() end,
        fn lists -> for l <- lists, do: ChunkedBench.pop(m, l, size) end
      )

    each =
      time.(passes * size, fresh, fn l ->
        for _ <- 1..passes, do: ChunkedBench.sum(ChunkedBench.items(m, l), 0)
      end)

    # A collection with the list reachable, and one with it not. Today's
    # marks through `Heap.collect/1`. The prototype's marking walks the
    # elements as a list, which is what a version in the heap would do
    # per chunk.
    collect = fn live? ->
      time.(size, fresh, fn l ->
        case m do
          :heap ->
            Glebe.Heap.collect(if live?, do: [{:obj, l}], else: [])

          :chunked ->
            live = if live?, do: %{l => ChunkedBench.sum(Chunked.items(l), 0)}, else: %{}
            Chunked.sweep(live)
        end
      end)
    end

    live = collect.(true)
    dead = collect.(false)

    # Ten writes per turn, each in a different chunk where the list has
    # that many.
    step = max(div(size, 10), 1) + 1
    turns = 20_000

    turn = fn finish ->
      time.(turns * 10, fresh, &ChunkedBench.turns(m, &1, size, 0, turns, 10, step, finish))
    end

    committed = turn.(:commit)
    rolled = turn.(:rollback)

    Glebe.Heap.collect([])
    l = fresh.()
    words = memory.(m, l)
    entries = if m == :heap, do: 1, else: div(size, 32) + 1

    IO.puts(
      Enum.join(
        [size, m] ++
          Enum.map(
            [
              read,
              write,
              add,
              push,
              push_read,
              pop,
              each,
              live,
              dead,
              committed,
              rolled,
              words / size
            ],
            &Float.round(&1 * 1.0, 1)
          ) ++ [entries],
        "\t"
      )
    )
  end
end)

# What the entries cost a process that isn't using the list: each
# collection of the young heap looks at every slot of the process
# dictionary. The process has the default heap size, and allocates 3
# words per pass.
IO.puts("")
IO.puts("garbage loop, ns per pass, by what the process dictionary holds:")
passes = 3_000_000

for {label, make} <- [
      {"nothing", fn -> :ok end},
      {"a list of 30,000, today", fn -> Glebe.Heap.new_list(Enum.to_list(1..30_000)) end},
      {"a list of 30,000, chunked", fn -> Chunked.new(Enum.to_list(1..30_000)) end},
      {"ten lists of 30,000, today",
       fn -> for _ <- 1..10, do: Glebe.Heap.new_list(Enum.to_list(1..30_000)) end},
      {"ten lists of 30,000, chunked",
       fn -> for _ <- 1..10, do: Chunked.new(Enum.to_list(1..30_000)) end}
    ] do
  parent = self()

  spawn_link(fn ->
    make.()
    :erlang.garbage_collect()

    times =
      for _ <- 1..rounds do
        {_, before, _} = :erlang.statistics(:garbage_collection)
        {t, _} = :timer.tc(Churn, :run, [passes, nil])
        {count, _, _} = :erlang.statistics(:garbage_collection)
        _ = before
        {t * 1000 / passes, count}
      end

    {_, {:minor_gcs, _}} = {nil, {:minor_gcs, 0}}

    send(
      parent,
      {:done, median.(Enum.map(times, &elem(&1, 0))), :erlang.process_info(self(), :heap_size)}
    )
  end)

  receive do
    {:done, ns, {:heap_size, heap}} ->
      IO.puts("#{label}\t#{Float.round(ns, 2)}\t(young heap #{heap} words)")
  end
end
