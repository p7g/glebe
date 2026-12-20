defmodule Glebe.Heap do
  @moduledoc """
  Holds one actor's lists, maps and boxes.

  A list or map value is `{:obj, id}`, and its contents live here under
  `id`. A box holds one captured local variable and never appears as a
  value itself; a closure refers to it as `{:obj, id}` too. Every other
  value is a plain term (see `Glebe.Ops`).

  Objects are changed in place: each lives in the process dictionary under
  its integer id, so a process holds one heap. The `Glebe.Heap` struct only
  holds counters (see below), and functions that change an object or the
  counters return the struct. Ids come from one counter per process and
  are never reused while a value can still refer to them.

  `begin/0`, `commit/0` and `rollback/1` bracket a turn. During a turn,
  the first write to an object that existed before the turn records its
  old contents, and `rollback/1` puts back every recorded object and erases
  every object allocated since `begin/0`.

  Functions that read or change an object take its id and assume it names
  an object of the right kind; the interpreter only passes ids it got from
  values it has checked. Errors the program can cause are thrown with
  `Glebe.Error.raise_error/2`.
  """

  import Glebe.Error, only: [raise_error: 2]

  # The process dictionary maps an object's id to its contents:
  #
  #   {:list, array, pushed, stamp}       an :array of values, followed by
  #                                       the values in `pushed`, newest
  #                                       first
  #   {:map, entries, next_order, stamp}  entries maps a normalized key to
  #                                       {key as first written, value, order}
  #   {:box, value, stamp}
  #
  # `List.push` adds to `pushed`, which costs one list cell, where setting
  # an :array element copies a node for each level of its tree. A loop
  # that builds a list by pushing and then reads all of it, the most common
  # use of a list, never builds the tree. Reading or setting an element
  # moves `pushed` into the array first (see `settled/1`).
  #
  # `stamp` is the stamp of the turn that last wrote or allocated the
  # object, or :undefined outside a turn. A write whose stamp differs from
  # the running turn's is that turn's first write to the object, so it logs
  # the old contents.
  #
  # `allocated` counts the size allocated since the last collection, and
  # `kept` the size that collection traced. Both count one per object plus
  # one per element or entry, because that is what tracing walks: a map
  # with a million entries is one object but a million steps to trace.
  #
  # `stored` counts the sizes (see `Glebe.Ops.size/1`) of the tuples and
  # functions stored in objects, and only grows. Tracing walks a stored
  # tuple once for each place it is stored, so `Glebe.Turn` charges fuel
  # for each increase, and `allocated` counts it too.
  defstruct allocated: 0, kept: 0, stored: 0

  @type t :: %__MODULE__{}
  @type id :: non_neg_integer

  # Collect no more often than once per this much allocation, so a small
  # heap isn't traced after every turn.
  @min_allocated 1024

  # Process dictionary keys. Objects use integer keys, and nothing else in
  # the library does.
  @next :glebe_next_id
  @stamp :glebe_stamp
  @log :glebe_log

  @doc "Returns an empty heap."
  def new, do: %__MODULE__{}

  @doc "Returns `:list`, `:map` or `:box` for the object `id`."
  def kind(_heap, id), do: elem(:erlang.get(id), 0)

  # ---------------------------------------------------------------------
  # Lists

  @doc "Allocates a list holding `items`, and returns its value."
  def new_list(heap, items) do
    heap
    |> store(items)
    |> alloc({:list, :array.from_list(items, nil), [], :erlang.get(@stamp)}, 1 + length(items))
  end

  @doc "Returns the number of elements in the list `id`."
  def list_size(heap, id), do: :array.size(list(heap, id))

  @doc "Returns the elements of the list `id` as an Elixir list."
  def list_items(_heap, id) do
    case :erlang.get(id) do
      {:list, array, [], _} -> :array.to_list(array)
      {:list, array, pushed, _} -> :array.to_list(array) ++ :lists.reverse(pushed)
    end
  end

  @doc """
  Returns element `index` of the list `id`. A negative index counts from
  the end. Raises `index` when it is out of range, and `type` when it isn't
  an integer.
  """
  def list_get(heap, id, index) do
    array = list(heap, id)
    :array.get(index!(index, :array.size(array), "list"), array)
  end

  @doc "Sets element `index` of the list `id` to `value`. Raises as `list_get/3`."
  def list_set(heap, id, index, value) do
    {:list, array, [], s} = old = settled(id)
    i = index!(index, :array.size(array), "list")
    put(id, s, old, {:list, :array.set(i, value, array), [], s})
    store_one(heap, value)
  end

  @doc "Appends `value` to the list `id`."
  def list_push(heap, id, value) do
    {:list, array, pushed, s} = old = :erlang.get(id)
    put(id, s, old, {:list, array, [value | pushed], s})

    case Glebe.Ops.size(value) do
      0 -> %{heap | allocated: heap.allocated + 1}
      n -> %{heap | stored: heap.stored + n, allocated: heap.allocated + n + 1}
    end
  end

  @doc """
  Removes the last element of the list `id` and returns `{element, heap}`.
  Assumes the list isn't empty.
  """
  def list_pop(heap, id) do
    case :erlang.get(id) do
      {:list, array, [value | pushed], s} = old ->
        put(id, s, old, {:list, array, pushed, s})
        {value, heap}

      {:list, array, [], s} = old ->
        last = :array.size(array) - 1
        put(id, s, old, {:list, :array.resize(last, array), [], s})
        {:array.get(last, array), heap}
    end
  end

  @doc """
  Replaces the elements of the list `id` with `items`. Every holder of the
  list sees the change. Counts the new elements as allocated.
  """
  def list_replace(heap, id, items) do
    {:list, _, _, s} = old = :erlang.get(id)
    put(id, s, old, {:list, :array.from_list(items, nil), [], s})
    heap = store(heap, items)
    %{heap | allocated: heap.allocated + length(items)}
  end

  @doc """
  Returns the position an index refers to in a sequence of `size`
  elements. A negative index counts from the end. Raises `index` when it is
  out of range, and `type` when it isn't an integer. `what` names the
  sequence in the message.
  """
  def index!(index, size, _what) when is_integer(index) and index >= 0 and index < size,
    do: index

  def index!(index, size, what) when is_integer(index) do
    i = if index < 0, do: index + size, else: index

    if i >= 0 and i < size do
      i
    else
      raise_error(:index, "index #{index} is out of range for a #{what} of #{size} elements")
    end
  end

  def index!(_index, _size, what),
    do: raise_error(:type, "a #{what} index must be an integer")

  # Returns the elements of the list `id` as an :array.
  defp list(_heap, id) do
    {:list, array, [], _} = settled(id)
    array
  end

  # Returns the list object `id` with every element in its array.
  defp settled(id) do
    case :erlang.get(id) do
      {:list, _, [], _} = object ->
        object

      {:list, array, pushed, s} ->
        # Store the object in its new form without logging it. The form
        # holds the same elements, so a rollback that leaves it in place
        # undoes nothing less, and it keeps its stamp, so the turn's
        # first real write to it is still logged.
        object = {:list, append(array, pushed), [], s}
        :erlang.put(id, object)
        object
    end
  end

  # Returns `array` followed by the values of `pushed`, oldest last.
  defp append(array, pushed) do
    size = :array.size(array)

    # Build the array again when `pushed` is a large part of the result,
    # which costs less per element than setting each one.
    if 8 * length(pushed) >= size do
      :array.from_list(:array.to_list(array) ++ :lists.reverse(pushed), nil)
    else
      {array, _} =
        List.foldr(pushed, {array, size}, fn value, {array, i} ->
          {:array.set(i, value, array), i + 1}
        end)

      array
    end
  end

  # ---------------------------------------------------------------------
  # Maps

  @doc """
  Allocates a map holding `pairs` in order, and returns its value. When two
  keys are `==`, the map keeps the first key and the last value. Raises
  `bad_key` for a key that can change. Calls `charge` as `key/2` does.
  """
  def new_map(heap, pairs, charge \\ nil) do
    {entries, next} =
      Enum.reduce(pairs, {%{}, 0}, fn {k, v}, acc -> insert(acc, k, v, charge) end)

    heap
    |> store(Enum.map(pairs, &elem(&1, 1)))
    |> alloc({:map, entries, next, :erlang.get(@stamp)}, 1 + Kernel.map_size(entries))
  end

  @doc "Returns the number of entries in the map `id`."
  def map_size(heap, id), do: Kernel.map_size(entries(heap, id))

  @doc """
  Returns `{:ok, value}` for `key` in the map `id`, or `:error`. Raises
  `bad_key` for a key that can change. Calls `charge` as `key/2` does.
  """
  def map_fetch(heap, id, key, charge \\ nil) do
    case Map.fetch(entries(heap, id), key(key, charge)) do
      {:ok, {_key, value, _order}} -> {:ok, value}
      :error -> :error
    end
  end

  @doc """
  Returns the value for `key` in the map `id`. Raises `missing_key` when
  it is absent. Calls `charge` as `key/2` does.
  """
  def map_get(heap, id, key, charge \\ nil) do
    case map_fetch(heap, id, key, charge) do
      {:ok, value} -> value
      :error -> missing_key(heap, key)
    end
  end

  defp missing_key(heap, key),
    do: raise_error(:missing_key, "the map has no key #{Glebe.Ops.show(key, heap, limit: 200)}")

  @doc """
  Returns element `key` of the list `id`, or the value for `key` in the map
  `id`, as `list_get/3` and `map_get/4` do.
  """
  def get(heap, id, key, charge) do
    case :erlang.get(id) do
      {:list, array, [], _} ->
        :array.get(index!(key, :array.size(array), "list"), array)

      {:list, _, _, _} ->
        list_get(heap, id, key)

      {:map, entries, _, _} ->
        case Map.fetch(entries, key(key, charge)) do
          {:ok, {_key, value, _order}} -> value
          :error -> missing_key(heap, key)
        end
    end
  end

  @doc """
  Sets element `key` of the list `id`, or `key` in the map `id`, to
  `value`, as `list_set/4` and `map_put/5` do.
  """
  def set(heap, id, key, value, charge) do
    case :erlang.get(id) do
      {:list, _, _, _} ->
        list_set(heap, id, key, value)

      {:map, _, _, _} ->
        map_put(heap, id, key, value, charge)
    end
  end

  @doc """
  Sets `key` to `value` in the map `id`. A key already present keeps its
  first-written form and its place in the order. Calls `charge` as
  `key/2` does.
  """
  def map_put(heap, id, key, value, charge \\ nil) do
    {:map, entries, next, s} = old = :erlang.get(id)
    size = Kernel.map_size(entries)
    {entries, next} = insert({entries, next}, key, value, charge)
    put(id, s, old, {:map, entries, next, s})
    heap = store_one(heap, value)
    %{heap | allocated: heap.allocated + Kernel.map_size(entries) - size}
  end

  @doc "Removes `key` from the map `id`, if present. Calls `charge` as `key/2` does."
  def map_delete(heap, id, key, charge \\ nil) do
    {:map, entries, next, s} = old = :erlang.get(id)
    put(id, s, old, {:map, Map.delete(entries, key(key, charge)), next, s})
    heap
  end

  @doc "Returns the entries of the map `id` as `{key, value}` pairs in insertion order."
  def map_entries(heap, id) do
    for {key, value, _order} <- :lists.keysort(3, Map.values(entries(heap, id))),
        do: {key, value}
  end

  @doc """
  Returns `{:ok, {key, value}}` with the entry for the normalized key
  `norm` in the map `id`, or `:error`.
  """
  def map_fetch_normalized(heap, id, norm) do
    case Map.fetch(entries(heap, id), norm) do
      {:ok, {key, value, _order}} -> {:ok, {key, value}}
      :error -> :error
    end
  end

  @doc "Returns the normalized keys of the map `id`, in no particular order."
  def map_normalized_keys(heap, id), do: Map.keys(entries(heap, id))

  @doc """
  Returns the form of `key` the map stores entries under, so keys that are
  `==` have the same form. A float with a whole-number value becomes its
  integer, inside tuples too. Raises `bad_key` for a list or map, or a
  tuple holding one.

  `charge`, if given, is called with 1 before each tuple element is
  normalized, so a turn pays for walking a nested key, and for the
  hashing of the result, which takes as long. A key that isn't a tuple
  calls it no times.
  """
  def key(key, charge \\ nil)

  def key(key, _charge) when is_float(key) do
    if key == Float.round(key), do: trunc(key), else: key
  end

  def key({:tup, items, size}, charge) do
    normalized =
      Enum.map(Tuple.to_list(items), fn item ->
        if charge, do: charge.(1)
        key(item, charge)
      end)

    {:tup, List.to_tuple(normalized), size}
  end

  def key({:obj, _}, _charge),
    do: raise_error(:bad_key, "a list or map can't be a map key, because it can change")

  def key(key, _charge), do: key

  defp insert({entries, next}, key, value, charge) do
    norm = key(key, charge)

    case Map.fetch(entries, norm) do
      {:ok, {first, _old, order}} -> {Map.put(entries, norm, {first, value, order}), next}
      :error -> {Map.put(entries, norm, {key, value, next}), next + 1}
    end
  end

  defp entries(_heap, id) do
    {:map, entries, _next, _} = :erlang.get(id)
    entries
  end

  # ---------------------------------------------------------------------
  # Boxes

  @doc "Allocates a box holding `value`, and returns its value."
  def new_box(heap, value),
    do: heap |> store_one(value) |> alloc({:box, value, :erlang.get(@stamp)}, 1)

  @doc "Returns the value in the box `id`."
  def box_get(_heap, id) do
    {:box, value, _} = :erlang.get(id)
    value
  end

  @doc "Sets the value in the box `id`."
  def box_set(heap, id, value) do
    {:box, _, s} = old = :erlang.get(id)
    put(id, s, old, {:box, value, s})
    store_one(heap, value)
  end

  # ---------------------------------------------------------------------
  # Objects built at ids reserved in advance, for `Glebe.Value.unpack/2`

  @doc """
  Reserves `n` object ids and returns the first. Each must be given an
  object by `fill_list/3`, `fill_map/3` or `fill_box/3` before anything
  reads it.
  """
  def reserve(n) do
    id = next_id()
    :erlang.put(@next, id + n)
    id
  end

  @doc "Makes the reserved id `id` a list holding `items`, as `new_list/2` does."
  def fill_list(heap, id, items) do
    :erlang.put(id, {:list, :array.from_list(items, nil), [], :erlang.get(@stamp)})
    heap = store(heap, items)
    %{heap | allocated: heap.allocated + 1 + length(items)}
  end

  @doc """
  Makes the reserved id `id` a map holding `pairs`, as `new_map/3` does.
  Assumes that no two keys in `pairs` are equal.
  """
  def fill_map(heap, id, pairs) do
    {entries, size, stored} = fill_entries(pairs, [], 0, 0)
    :erlang.put(id, {:map, :maps.from_list(entries), size, :erlang.get(@stamp)})
    %{heap | stored: heap.stored + stored, allocated: heap.allocated + 1 + size + stored}
  end

  # Returns the entries of a map holding `pairs`, with their number and
  # the size of their values.
  defp fill_entries([{k, v} | pairs], entries, order, stored) do
    entry = {key(k), {k, v, order}}
    fill_entries(pairs, [entry | entries], order + 1, stored + Glebe.Ops.size(v))
  end

  defp fill_entries([], entries, size, stored), do: {entries, size, stored}

  @doc "Makes the reserved id `id` a box holding `value`, as `new_box/2` does."
  def fill_box(heap, id, value) do
    :erlang.put(id, {:box, value, :erlang.get(@stamp)})
    heap = store_one(heap, value)
    %{heap | allocated: heap.allocated + 1}
  end

  # ---------------------------------------------------------------------
  # Collection

  @doc """
  Returns true when enough was allocated since the last collection to make
  tracing worth its cost: more than that collection traced, and at least a
  fixed minimum. Each collection then costs about as much as the
  allocation since the one before, however large the heap is. Sizes count
  one per object plus one per element or entry.
  """
  def collect?(heap), do: heap.allocated > max(heap.kept, @min_allocated)

  @doc """
  Erases every object in the process that `roots`, a list of values, don't
  reach, and returns the heap with its counters reset. Ids don't change.
  Must not be called during a turn, whose locals and log hold objects the
  roots may not reach.
  """
  def collect(heap, roots) do
    {live, traced} = Enum.reduce(roots, {%{}, 0}, &mark/2)

    # Sweep the whole dictionary. It holds the objects the last collection
    # kept plus those allocated since, so this costs about as much as the
    # marking did.
    for key <- :erlang.get_keys(), is_integer(key), not is_map_key(live, key) do
      :erlang.erase(key)
    end

    %{heap | allocated: 0, kept: traced}
  end

  @doc "Returns the ids of the objects in the calling process, in order."
  def ids, do: :erlang.get_keys() |> Enum.filter(&is_integer/1) |> Enum.sort()

  # Adds the ids of the objects `value` reaches to `live`, and counts each
  # object and each element or entry walked in `traced`.
  defp mark({:obj, id}, {live, traced} = acc) do
    if is_map_key(live, id) do
      acc
    else
      acc = {Map.put(live, id, true), traced + 1}

      case :erlang.get(id) do
        {:list, array, pushed, _} ->
          acc = :array.foldl(fn _i, v, acc -> mark(v, step(acc)) end, acc, array)
          Enum.reduce(pushed, acc, fn v, acc -> mark(v, step(acc)) end)

        {:map, entries, _, _} ->
          Enum.reduce(entries, acc, fn {_, {_, v, _}}, acc -> mark(v, step(acc)) end)

        {:box, value, _} ->
          mark(value, acc)
      end
    end
  end

  # Count each tuple element walked, so `kept` covers tracing tuples. A
  # tuple's size is capped, and each place a tuple is stored counts its size
  # as allocated, so each collection still costs about as much as the
  # allocation since the one before.
  defp mark({:tup, elements, _}, acc) do
    elements |> Tuple.to_list() |> Enum.reduce(acc, &mark(&1, step(&2)))
  end

  defp mark({:fn, _, _, captures}, acc), do: mark(captures, acc)
  defp mark({:ref, _, _}, acc), do: acc
  defp mark({:bytes, _}, acc), do: acc
  defp mark({:secret, _}, acc), do: acc

  defp mark(value, acc) when is_tuple(value) do
    # Search anything else compound for objects too.
    value |> Tuple.to_list() |> Enum.reduce(acc, &mark/2)
  end

  defp mark(_value, acc), do: acc

  defp step({live, traced}), do: {live, traced + 1}

  @doc """
  Returns `acc`, a `MapSet`, with the hash of every function and actor
  definition value that `roots`, a list of values, reach through the
  objects in the calling process.
  """
  def code_hashes(roots, acc) do
    {_seen, acc} = Enum.reduce(roots, {%{}, acc}, &code/2)
    acc
  end

  @doc """
  Returns `acc`, a `MapSet`, with the hash of every function and actor
  definition value in any object in the calling process, reachable or
  not, and in the running turn's undo log.
  """
  def all_code_hashes(acc) do
    acc = Glebe.Collector.hashes(:erlang.get(@log), acc)

    for key <- :erlang.get_keys(), is_integer(key), reduce: acc do
      acc -> Glebe.Collector.hashes(:erlang.get(key), acc)
    end
  end

  defp code({:obj, id}, {seen, acc} = state) do
    if is_map_key(seen, id) do
      state
    else
      state = {Map.put(seen, id, true), acc}

      case :erlang.get(id) do
        {:list, array, pushed, _} ->
          state = :array.foldl(fn _i, v, state -> code(v, state) end, state, array)
          Enum.reduce(pushed, state, &code/2)

        {:map, entries, _, _} ->
          Enum.reduce(entries, state, fn {_, {k, v, _}}, state -> code(v, code(k, state)) end)

        {:box, value, _} ->
          code(value, state)
      end
    end
  end

  defp code({:tup, elements, _}, state),
    do: elements |> Tuple.to_list() |> Enum.reduce(state, &code/2)

  defp code({:fn, hash, _, captures}, {seen, acc}),
    do: code(captures, {seen, MapSet.put(acc, hash)})

  defp code({:def, hash, _}, {seen, acc}), do: {seen, MapSet.put(acc, hash)}
  defp code(_value, state), do: state

  # ---------------------------------------------------------------------
  # Turns

  @doc """
  Starts logging changes for a turn, and returns a checkpoint for
  `rollback/1`. Turns don't nest.
  """
  def begin do
    :erlang.put(@stamp, :erlang.unique_integer())
    :erlang.put(@log, [])
    next_id()
  end

  @doc "Ends the turn `begin/0` started, keeping its changes."
  def commit do
    :erlang.erase(@stamp)
    :erlang.erase(@log)
    :ok
  end

  @doc """
  Ends the turn `begin/0` started, undoing its changes: puts back each
  object it wrote, and erases each object it allocated. Values that refer
  to those objects must not outlive the turn.
  """
  def rollback(checkpoint) do
    Enum.each(:erlang.erase(@log), fn {id, old} -> :erlang.put(id, old) end)
    :erlang.erase(@stamp)
    drop_since(checkpoint)
  end

  @doc """
  Runs `fun` and returns its result, then erases the objects it
  allocated, even if it throws. Values that refer to those objects must
  not outlive the call.
  """
  def scratch(fun) do
    mark = next_id()

    try do
      fun.()
    after
      drop_since(mark)
    end
  end

  defp next_id do
    case :erlang.get(@next) do
      :undefined -> 0
      id -> id
    end
  end

  # Erases the objects allocated since `next_id/0` returned `mark`, and
  # reuses their ids.
  defp drop_since(mark) do
    next = next_id()
    if next > mark, do: Enum.each(mark..(next - 1)//1, &:erlang.erase/1)
    :erlang.put(@next, mark)
    :ok
  end

  # ---------------------------------------------------------------------

  # Counts the sizes of the tuples and functions among `values`, which are
  # being stored in an object.
  defp store(heap, values) do
    case Enum.reduce(values, 0, fn v, acc -> acc + Glebe.Ops.size(v) end) do
      0 -> heap
      n -> %{heap | stored: heap.stored + n, allocated: heap.allocated + n}
    end
  end

  defp store_one(heap, value) do
    case Glebe.Ops.size(value) do
      0 -> heap
      n -> %{heap | stored: heap.stored + n, allocated: heap.allocated + n}
    end
  end

  defp alloc(heap, contents, size) do
    id = next_id()
    :erlang.put(@next, id + 1)
    :erlang.put(id, contents)
    {{:obj, id}, %{heap | allocated: heap.allocated + size}}
  end

  # Replaces the object `id`, whose contents are `old` with stamp `s`, by
  # `new`, which carries `s` too. Log `old` on the turn's first write to it.
  defp put(id, s, old, new) do
    case :erlang.get(@stamp) do
      ^s ->
        :erlang.put(id, new)

      :undefined ->
        :erlang.put(id, new)

      stamp ->
        :erlang.put(@log, [{id, old} | :erlang.get(@log)])
        :erlang.put(id, :erlang.setelement(tuple_size(new), new, stamp))
    end

    :ok
  end
end
