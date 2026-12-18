defmodule Glebe.Heap do
  @moduledoc """
  Holds one actor's lists, maps and boxes.

  A list or map value is `{:obj, id}`, and its contents live here under
  `id`. A box holds one captured local variable and never appears as a
  value itself; a closure refers to it as `{:obj, id}` too. Every other
  value is a plain term (see `Glebe.Ops`).

  A heap is an immutable struct, so keeping the heap from before a turn
  copies nothing, and a failed turn goes back to it.

  Functions that read or change an object take its id and assume it names
  an object of the right kind; the interpreter only passes ids it got from
  values it has checked. Errors the program can cause are thrown with
  `Glebe.Error.raise_error/2`.
  """

  import Glebe.Error, only: [raise_error: 2]

  # `objects` maps an id to its contents:
  #
  #   {:list, array}               an :array of values
  #   {:map, entries, next_order}  entries maps a normalized key to
  #                                {key as first written, value, order}
  #   {:box, value}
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
  defstruct objects: %{}, next: 0, allocated: 0, kept: 0, stored: 0

  @type t :: %__MODULE__{}
  @type id :: non_neg_integer

  # Collect no more often than once per this much allocation, so a small
  # heap isn't traced after every turn.
  @min_allocated 1024

  @doc "Returns an empty heap."
  def new, do: %__MODULE__{}

  @doc "Returns `:list`, `:map` or `:box` for the object `id`."
  def kind(heap, id), do: elem(Map.fetch!(heap.objects, id), 0)

  # ---------------------------------------------------------------------
  # Lists

  @doc "Allocates a list holding `items`, and returns its value."
  def new_list(heap, items) do
    heap
    |> store(items)
    |> alloc({:list, :array.from_list(items, nil)}, 1 + length(items))
  end

  @doc "Returns the number of elements in the list `id`."
  def list_size(heap, id), do: :array.size(list(heap, id))

  @doc "Returns the elements of the list `id` as an Elixir list."
  def list_items(heap, id), do: :array.to_list(list(heap, id))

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
    array = list(heap, id)
    i = index!(index, :array.size(array), "list")
    heap |> store_one(value) |> put(id, {:list, :array.set(i, value, array)})
  end

  @doc "Appends `value` to the list `id`."
  def list_push(heap, id, value) do
    array = list(heap, id)

    heap =
      heap |> store_one(value) |> put(id, {:list, :array.set(:array.size(array), value, array)})

    %{heap | allocated: heap.allocated + 1}
  end

  @doc """
  Removes the last element of the list `id` and returns `{element, heap}`.
  Assumes the list isn't empty.
  """
  def list_pop(heap, id) do
    array = list(heap, id)
    last = :array.size(array) - 1
    {:array.get(last, array), put(heap, id, {:list, :array.resize(last, array)})}
  end

  @doc """
  Replaces the elements of the list `id` with `items`. Every holder of the
  list sees the change. Counts the new elements as allocated.
  """
  def list_replace(heap, id, items) do
    heap = heap |> store(items) |> put(id, {:list, :array.from_list(items, nil)})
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

  defp list(heap, id) do
    {:list, array} = Map.fetch!(heap.objects, id)
    array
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
    |> alloc({:map, entries, next}, 1 + Kernel.map_size(entries))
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
    case Map.fetch!(heap.objects, id) do
      {:list, array} ->
        :array.get(index!(key, :array.size(array), "list"), array)

      {:map, entries, _} ->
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
    case Map.fetch!(heap.objects, id) do
      {:list, array} ->
        i = index!(key, :array.size(array), "list")
        heap |> store_one(value) |> put(id, {:list, :array.set(i, value, array)})

      {:map, _, _} ->
        map_put(heap, id, key, value, charge)
    end
  end

  @doc """
  Sets `key` to `value` in the map `id`. A key already present keeps its
  first-written form and its place in the order. Calls `charge` as
  `key/2` does.
  """
  def map_put(heap, id, key, value, charge \\ nil) do
    {:map, entries, next} = Map.fetch!(heap.objects, id)
    size = Kernel.map_size(entries)
    {entries, next} = insert({entries, next}, key, value, charge)
    heap = heap |> store_one(value) |> put(id, {:map, entries, next})
    %{heap | allocated: heap.allocated + Kernel.map_size(entries) - size}
  end

  @doc "Removes `key` from the map `id`, if present. Calls `charge` as `key/2` does."
  def map_delete(heap, id, key, charge \\ nil) do
    {:map, entries, next} = Map.fetch!(heap.objects, id)
    put(heap, id, {:map, Map.delete(entries, key(key, charge)), next})
  end

  @doc "Returns the entries of the map `id` as `{key, value}` pairs in insertion order."
  def map_entries(heap, id) do
    entries(heap, id)
    |> Map.values()
    |> Enum.sort_by(fn {_key, _value, order} -> order end)
    |> Enum.map(fn {key, value, _order} -> {key, value} end)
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

  defp entries(heap, id) do
    {:map, entries, _next} = Map.fetch!(heap.objects, id)
    entries
  end

  # ---------------------------------------------------------------------
  # Boxes

  @doc "Allocates a box holding `value`, and returns its value."
  def new_box(heap, value), do: heap |> store_one(value) |> alloc({:box, value}, 1)

  @doc "Returns the value in the box `id`."
  def box_get(heap, id) do
    {:box, value} = Map.fetch!(heap.objects, id)
    value
  end

  @doc "Sets the value in the box `id`."
  def box_set(heap, id, value), do: heap |> store_one(value) |> put(id, {:box, value})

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
  Returns the heap with only the objects reachable from `roots`, a list of
  values. Ids don't change.
  """
  def collect(heap, roots) do
    {live, traced} = Enum.reduce(roots, {%{}, 0}, &mark(&1, heap.objects, &2))
    %{heap | objects: live, allocated: 0, kept: traced}
  end

  # Adds the objects `value` reaches to `live`, and counts each object and
  # each element or entry walked in `traced`.
  defp mark({:obj, id}, objects, {live, traced} = acc) do
    if Map.has_key?(live, id) do
      acc
    else
      contents = Map.fetch!(objects, id)
      acc = {Map.put(live, id, contents), traced + 1}

      case contents do
        {:list, array} ->
          :array.foldl(fn _i, v, acc -> mark(v, objects, step(acc)) end, acc, array)

        {:map, entries, _} ->
          Enum.reduce(entries, acc, fn {_, {_, v, _}}, acc -> mark(v, objects, step(acc)) end)

        {:box, value} ->
          mark(value, objects, acc)
      end
    end
  end

  # Count each tuple element walked, so `kept` covers tracing tuples. A
  # tuple's size is capped, and each place a tuple is stored counts its size
  # as allocated, so each collection still costs about as much as the
  # allocation since the one before.
  defp mark({:tup, elements, _}, objects, acc) do
    elements |> Tuple.to_list() |> Enum.reduce(acc, &mark(&1, objects, step(&2)))
  end

  defp mark({:fn, _, _, captures}, objects, acc), do: mark(captures, objects, acc)
  defp mark({:ref, _, _}, _objects, acc), do: acc

  defp mark(value, objects, acc) when is_tuple(value) do
    # Search anything else compound for objects too.
    value |> Tuple.to_list() |> Enum.reduce(acc, &mark(&1, objects, &2))
  end

  defp mark(_value, _objects, acc), do: acc

  defp step({live, traced}), do: {live, traced + 1}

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
    id = heap.next

    heap = %{
      heap
      | objects: Map.put(heap.objects, id, contents),
        next: id + 1,
        allocated: heap.allocated + size
    }

    {{:obj, id}, heap}
  end

  defp put(heap, id, contents), do: %{heap | objects: Map.put(heap.objects, id, contents)}
end
