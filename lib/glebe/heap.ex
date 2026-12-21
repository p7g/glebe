defmodule Glebe.Heap do
  @moduledoc """
  Holds one actor's lists, maps and boxes.

  A list or map value is `{:obj, id}`, and its contents live here under
  `id`. A box holds one captured local variable and never appears as a
  value itself; a closure refers to it as `{:obj, id}` too. Every other
  value is a plain term (see `Glebe.Ops`).

  Objects are changed in place: each lives in the process dictionary under
  its integer id, so a process holds one heap, and no function takes a
  heap. The heap's counters (see below) live in the process dictionary
  too. Ids come from one counter per process and are never reused while a
  value can still refer to them.

  A function that stores a value in an object returns true when the value
  is a tuple or a function, or holds one, and false otherwise. Storing
  such a value has a cost in fuel, which the caller charges with
  `Glebe.Turn.charge_stored/0`.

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

  alias Glebe.Heap.Tree

  # The process dictionary maps an object's id to its contents:
  #
  #   {:list, items, stamp}               a list of at most @small values,
  #                                       in a tuple
  #   {:list, root, count, pushed, size, stamp}
  #                                       a longer list: the `count` values
  #                                       of the tree `root` (see
  #                                       `Glebe.Heap.Tree`), followed by
  #                                       the values in `pushed`, newest
  #                                       first. `size` counts both.
  #   {:map, entries, next_order, stamp}  entries maps a normalized key to
  #                                       {key as first written, value, order}
  #   {:box, value, stamp}
  #
  # A short list is a tuple because reading a tuple element calls nothing
  # and setting one copies the tuple, which for a few elements is less
  # than a tree copies. The copy grows with the list, and at 32 elements
  # it costs what setting an element of a tree of 33 does (19 ns against
  # about 25), so longer lists are trees. A list that grows past @small
  # becomes a tree and stays one until `list_replace/2` gives it few
  # elements again, so a list that pushes and pops around the limit
  # doesn't change form each time.
  #
  # `List.push` on a longer list adds to `pushed`, which costs one list
  # cell, where adding to the tree copies a node for each of its levels:
  # 26 to 39 ns from 100 to 30,000 elements. A loop that builds a list by
  # pushing and then reads all of it, the most common use of a list,
  # never builds the tree. Reading or setting an element that is in
  # `pushed`, other than one of the newest few, moves `pushed` into the
  # tree first (see `settled/1`).
  #
  # `stamp` is the stamp of the turn that last wrote or allocated the
  # object, or :undefined outside a turn. A write whose stamp differs from
  # the running turn's is that turn's first write to the object, so it logs
  # the old contents.
  #
  # Three counters live under their own keys, each an integer, or absent
  # for zero. A write that changes one reads and stores a small integer,
  # where a struct holding all three had to be read, rebuilt and stored.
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
  @type id :: non_neg_integer

  # Collect no more often than once per this much allocation, so a small
  # heap isn't traced after every turn.
  @min_allocated 1024

  # The most elements a list holds as a tuple.
  @small 32

  # An element among this many newest of a longer list's `pushed` is read
  # and set where it is. One further back is reached by moving `pushed`
  # into the tree. A pop that finds `pushed` empty refills it with a
  # leaf of the tree, so a loop that pops and then reads or sets the
  # new last element stays in `pushed`: moving the leaf back each time
  # would cost a tree write per element.
  @near 16

  # Process dictionary keys. Objects use integer keys, and nothing else in
  # the library does.
  @next :glebe_next_id
  @stamp :glebe_stamp
  @log :glebe_log
  @allocated :glebe_allocated
  @kept :glebe_kept
  @stored :glebe_stored

  # A value `Glebe.Ops.size/1` counts as 0 whatever it holds.
  defguardp is_leaf(value)
            when not is_tuple(value) or (elem(value, 0) != :tup and elem(value, 0) != :fn)

  @doc """
  Returns true for a map key that is its own normalized form (see
  `key/2`) and costs nothing to normalize: an integer, a string, nil, a
  boolean or a symbol.
  """
  defguard is_plain_key(key)
           when is_integer(key) or is_binary(key) or is_atom(key) or
                  (is_tuple(key) and tuple_size(key) == 3 and elem(key, 0) == :sym)

  @doc "Returns the size allocated since the last collection."
  def allocated, do: counter(@allocated)

  @doc "Returns the size the last collection traced."
  def kept, do: counter(@kept)

  @doc "Returns the total size of the tuples and functions stored in objects."
  def stored, do: counter(@stored)

  defp counter(key) do
    case :erlang.get(key) do
      :undefined -> 0
      count -> count
    end
  end

  defp bump(key, n) do
    case :erlang.get(key) do
      :undefined -> :erlang.put(key, n)
      count -> :erlang.put(key, count + n)
    end
  end

  @doc "Returns `:list`, `:map` or `:box` for the object `id`."
  def kind(id), do: elem(:erlang.get(id), 0)

  # ---------------------------------------------------------------------
  # Lists

  @doc "Allocates a list holding `items`, and returns its value."
  def new_list(items) do
    store(items)
    n = length(items)
    alloc(list_object(items, n, :erlang.get(@stamp)), 1 + n)
  end

  # Returns the object for a list of the `n` values in `items`.
  defp list_object(items, n, stamp) when n <= @small, do: {:list, List.to_tuple(items), stamp}
  defp list_object(items, n, stamp), do: {:list, Tree.from_list(items), n, [], n, stamp}

  @doc "Returns the number of elements in the list `id`."
  def list_size(id) do
    case :erlang.get(id) do
      {:list, items, _} -> tuple_size(items)
      {:list, _, _, _, size, _} -> size
    end
  end

  @doc "Returns the elements of the list `id` as an Elixir list."
  def list_items(id) do
    case :erlang.get(id) do
      {:list, items, _} -> Tuple.to_list(items)
      {:list, root, count, pushed, _, _} -> Tree.to_list(root, count, :lists.reverse(pushed))
    end
  end

  @doc """
  Expands to a read of the element or entry `key` of the object `id`
  that calls no function where it can, so compiled code reads a short
  list or a map without saving anything on the stack. `key` must be a
  variable. It expands to one of three expressions:

    * `found`, with the variable `value` bound to the element or entry,
      when the object is a short list and `key` is an integer from 0 up
      to its last index, or a map that has `key`, an integer, a string,
      nil, a boolean or a symbol;
    * `long`, with the variable `object` bound to the object's contents,
      when it is a longer list, for `long_element/4` to read;
    * `other` for anything else.
  """
  defmacro read_element(id, key, value, object, found: found, long: long, other: other) do
    quote generated: true do
      case :erlang.get(unquote(id)) do
        {:list, items, _}
        when is_integer(unquote(key)) and unquote(key) >= 0 and unquote(key) < tuple_size(items) ->
          unquote(value) = :erlang.element(unquote(key) + 1, items)
          unquote(found)

        {:map, %{^unquote(key) => {_, unquote(value), _}}, _, _}
        when unquote(__MODULE__).is_plain_key(unquote(key)) ->
          unquote(found)

        {:list, _, _, _, _, _} = unquote(object) ->
          unquote(long)

        _ ->
          unquote(other)
      end
    end
  end

  @doc """
  Returns element `key` of the longer list `id`, whose contents are
  `object`, or `default` where `get/3` would raise.
  """
  def long_element({:list, root, count, _, size, _} = object, id, key, _default)
      when is_integer(key) and key >= 0 and key < size do
    if key < count, do: Tree.get(root, count, key), else: pushed_element(object, id, key)
  end

  def long_element(_object, _id, _key, default), do: default

  # Returns element `i` of the longer list `id`, whose contents are
  # `object`, where `i` is not in the tree.
  defp pushed_element({:list, _, _, pushed, size, _}, _id, i) when size - i <= @near,
    do: :lists.nth(size - i, pushed)

  defp pushed_element(_object, id, i) do
    {:list, root, count, [], _, _} = settled(id)
    Tree.get(root, count, i)
  end

  # Returns `pushed` with its element `n`, counting from 1, replaced by
  # `value`.
  defp replace_nth([_ | rest], 1, value), do: [value | rest]
  defp replace_nth([first | rest], n, value), do: [first | replace_nth(rest, n - 1, value)]

  # Sets element `i` of the longer list `id`, whose contents are `old`,
  # to `value`, where `i` is not in the tree.
  defp set_pushed({:list, root, count, pushed, size, s} = old, id, i, value)
       when size - i <= @near do
    put(id, s, old, {:list, root, count, replace_nth(pushed, size - i, value), size, s})
  end

  defp set_pushed(_old, id, i, value) do
    {:list, root, size, [], size, s} = old = settled(id)
    put(id, s, old, {:list, Tree.set(root, size, i, value), size, [], size, s})
  end

  @doc """
  Returns element `index` of the list `id`. A negative index counts from
  the end. Raises `index` when it is out of range, and `type` when it isn't
  an integer.
  """
  def list_get(id, index), do: get_element(:erlang.get(id), id, index)

  defp get_element({:list, items, _}, _id, index),
    do: :erlang.element(index!(index, tuple_size(items), "list") + 1, items)

  defp get_element({:list, root, count, _, size, _} = object, id, index) do
    i = index!(index, size, "list")
    if i < count, do: Tree.get(root, count, i), else: pushed_element(object, id, i)
  end

  @doc """
  Sets element `index` of the list `id` to `value`. Raises as `list_get/2`.
  Returns whether it stored a tuple or a function.
  """
  def list_set(id, index, value), do: set_element(:erlang.get(id), id, index, value)

  defp set_element({:list, items, s} = old, id, index, value) do
    i = index!(index, tuple_size(items), "list")
    put(id, s, old, {:list, :erlang.setelement(i + 1, items, value), s})
    count_stored(value)
  end

  defp set_element({:list, root, count, pushed, size, s} = old, id, index, value) do
    i = index!(index, size, "list")

    if i < count do
      put(id, s, old, {:list, Tree.set(root, count, i, value), count, pushed, size, s})
    else
      set_pushed(old, id, i, value)
    end

    count_stored(value)
  end

  @doc """
  Appends `value` to the object `id` if it is a list. Returns whether it
  stored a tuple or a function, or `:error` when the object isn't a list.
  """
  def list_push(id, value) do
    case :erlang.get(id) do
      {:list, items, s} = old when tuple_size(items) < @small ->
        put(id, s, old, {:list, :erlang.append_element(items, value), s})
        count_pushed(value)

      {:list, items, s} = old ->
        # A tree of at most 32 elements is one or two tuples of them.
        root = Tree.from_list(Tuple.to_list(items))
        put(id, s, old, {:list, root, @small, [value], @small + 1, s})
        count_pushed(value)

      {:list, root, count, pushed, size, s} = old ->
        put(id, s, old, {:list, root, count, [value | pushed], size + 1, s})
        count_pushed(value)

      _ ->
        :error
    end
  end

  # Counts `value`, which a list gained as a new element, and returns
  # true when it has a size.
  defp count_pushed(value) when is_leaf(value) do
    bump(@allocated, 1)
    false
  end

  defp count_pushed(value) do
    n = Glebe.Ops.size(value)
    if n > 0, do: bump(@stored, n)
    bump(@allocated, n + 1)
    n > 0
  end

  @doc """
  Removes the last element of the list `id` and returns it. Assumes the
  list isn't empty.
  """
  def list_pop(id) do
    case :erlang.get(id) do
      {:list, items, s} = old ->
        n = tuple_size(items)
        put(id, s, old, {:list, :erlang.delete_element(n, items), s})
        :erlang.element(n, items)

      {:list, root, count, [value | pushed], size, s} = old ->
        put(id, s, old, {:list, root, count, pushed, size - 1, s})
        value

      {:list, root, size, [], size, s} = old ->
        # Take the whole last leaf off the tree and keep the elements
        # that stay in `pushed`, so the next pops each drop a list cell.
        # Taking one element off the tree copies a node for each of its
        # levels, which made a pop cost 101 ns where this costs 33.
        [value | pushed] = :lists.reverse(:erlang.tuple_to_list(Tree.last_leaf(root, size)))
        last = size - 1
        count = last - length(pushed)
        put(id, s, old, {:list, Tree.drop_last_leaf(root, size, count), count, pushed, last, s})
        value
    end
  end

  @doc """
  Replaces the elements of the list `id` with `items`. Every holder of the
  list sees the change. Counts the new elements as allocated. Returns
  whether it stored a tuple or a function.
  """
  def list_replace(id, items) do
    old = :erlang.get(id)
    s = :erlang.element(tuple_size(old), old)
    n = length(items)
    put(id, s, old, list_object(items, n, s))
    stored? = store(items)
    bump(@allocated, n)
    stored?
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

  # Returns the object of the longer list `id` with every element in its
  # tree.
  defp settled(id) do
    case :erlang.get(id) do
      {:list, _, _, [], _, _} = object ->
        object

      {:list, root, count, pushed, size, s} ->
        # Store the object in its new form without logging it. The form
        # holds the same elements, so a rollback that leaves it in place
        # undoes nothing less, and it keeps its stamp, so the turn's
        # first real write to it is still logged.
        object = {:list, append(root, count, pushed, size), size, [], size, s}
        :erlang.put(id, object)
        object
    end
  end

  # Returns the root of the tree `root` of `count` elements followed by
  # the values of `pushed`, oldest last, `size` elements in all.
  defp append(root, count, pushed, size) do
    # Build the tree again when `pushed` is a large part of the result,
    # which costs less per element than adding each one.
    if 8 * (size - count) >= count do
      Tree.from_list(Tree.to_list(root, count, :lists.reverse(pushed)))
    else
      {root, _} =
        List.foldr(pushed, {root, count}, fn value, {root, count} ->
          {Tree.push(root, count, value), count + 1}
        end)

      root
    end
  end

  # ---------------------------------------------------------------------
  # Maps

  @doc """
  Allocates a map holding `pairs` in order, and returns its value. When two
  keys are `==`, the map keeps the first key and the last value. Raises
  `bad_key` for a key that can change. Calls `charge` as `key/2` does.
  """
  def new_map(pairs, charge \\ nil) do
    {entries, next} =
      Enum.reduce(pairs, {%{}, 0}, fn {k, v}, acc -> insert(acc, k, v, charge) end)

    store(Enum.map(pairs, &elem(&1, 1)))
    alloc({:map, entries, next, :erlang.get(@stamp)}, 1 + Kernel.map_size(entries))
  end

  @doc "Returns the number of entries in the map `id`."
  def map_size(id), do: Kernel.map_size(entries(id))

  @doc """
  Returns `{:ok, value}` for `key` in the map `id`, or `:error`. Raises
  `bad_key` for a key that can change. Calls `charge` as `key/2` does.
  """
  def map_fetch(id, key, charge \\ nil) do
    case Map.fetch(entries(id), key(key, charge)) do
      {:ok, {_key, value, _order}} -> {:ok, value}
      :error -> :error
    end
  end

  @doc """
  Returns the value for `key` in the map `id`. Raises `missing_key` when
  it is absent. Calls `charge` as `key/2` does.
  """
  def map_get(id, key, charge \\ nil) do
    case map_fetch(id, key, charge) do
      {:ok, value} -> value
      :error -> missing_key(key)
    end
  end

  defp missing_key(key),
    do: raise_error(:missing_key, "the map has no key #{Glebe.Ops.show(key, limit: 200)}")

  @doc """
  Returns element `key` of the list `id`, or the value for `key` in the map
  `id`, as `list_get/2` and `map_get/3` do.
  """
  def get(id, key, charge) do
    case :erlang.get(id) do
      {:map, entries, _, _} ->
        case Map.fetch(entries, key(key, charge)) do
          {:ok, {_key, value, _order}} -> value
          :error -> missing_key(key)
        end

      list ->
        get_element(list, id, key)
    end
  end

  @doc """
  Sets element `key` of the list `id`, or `key` in the map `id`, to
  `value`, as `list_set/3` and `map_put/4` do.
  """
  def set(id, key, value, charge) do
    case :erlang.get(id) do
      {:map, _, _, _} = object -> put_entry(object, id, key, value, charge)
      list -> set_element(list, id, key, value)
    end
  end

  @doc """
  Sets `key` to `value` in the map `id`. A key already present keeps its
  first-written form and its place in the order. Calls `charge` as
  `key/2` does. Returns whether it stored a tuple or a function.
  """
  def map_put(id, key, value, charge \\ nil),
    do: put_entry(:erlang.get(id), id, key, value, charge)

  defp put_entry({:map, entries, next, s} = old, id, key, value, charge) do
    size = Kernel.map_size(entries)
    {entries, next} = insert({entries, next}, key, value, charge)
    put(id, s, old, {:map, entries, next, s})
    if Kernel.map_size(entries) != size, do: bump(@allocated, 1)
    count_stored(value)
  end

  @doc "Removes `key` from the map `id`, if present. Calls `charge` as `key/2` does."
  def map_delete(id, key, charge \\ nil) do
    {:map, entries, next, s} = old = :erlang.get(id)
    put(id, s, old, {:map, Map.delete(entries, key(key, charge)), next, s})
  end

  @doc "Returns the entries of the map `id` as `{key, value}` pairs in insertion order."
  def map_entries(id) do
    for {key, value, _order} <- :lists.keysort(3, Map.values(entries(id))),
        do: {key, value}
  end

  @doc """
  Returns `{:ok, {key, value}}` with the entry for the normalized key
  `norm` in the map `id`, or `:error`.
  """
  def map_fetch_normalized(id, norm) do
    case Map.fetch(entries(id), norm) do
      {:ok, {key, value, _order}} -> {:ok, {key, value}}
      :error -> :error
    end
  end

  @doc "Returns the normalized keys of the map `id`, in no particular order."
  def map_normalized_keys(id), do: Map.keys(entries(id))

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
    # A string, an integer, nil or a boolean is its own normalized form.
    norm = if is_binary(key) or is_integer(key) or is_atom(key), do: key, else: key(key, charge)

    case entries do
      %{^norm => {first, _old, order}} -> {%{entries | norm => {first, value, order}}, next}
      _ -> {Map.put(entries, norm, {key, value, next}), next + 1}
    end
  end

  defp entries(id) do
    {:map, entries, _next, _} = :erlang.get(id)
    entries
  end

  # ---------------------------------------------------------------------
  # Reads and writes that can't raise or charge

  @doc """
  Returns the element or entry `key` of the list or map `id`, or `default`
  where `get/3` would raise or charge for the key.
  """
  def try_get(id, key, default) do
    case :erlang.get(id) do
      {:list, items, _} when is_integer(key) and key >= 0 and key < tuple_size(items) ->
        :erlang.element(key + 1, items)

      {:map, entries, _, _} when is_plain_key(key) ->
        case entries do
          %{^key => {_key, value, _order}} -> value
          _ -> default
        end

      object ->
        long_element(object, id, key, default)
    end
  end

  @doc """
  Does what `set/4` does and returns true, where that neither raises nor
  has a cost. Otherwise changes nothing and returns false.
  """
  def try_set(id, key, value) when is_leaf(value) do
    case :erlang.get(id) do
      {:list, items, s} = old when is_integer(key) and key >= 0 and key < tuple_size(items) ->
        put(id, s, old, {:list, :erlang.setelement(key + 1, items, value), s})
        true

      {:list, root, count, pushed, size, s} = old
      when is_integer(key) and key >= 0 and key < size ->
        if key < count do
          put(id, s, old, {:list, Tree.set(root, count, key, value), count, pushed, size, s})
        else
          set_pushed(old, id, key, value)
        end

        true

      {:map, _, _, _} = old when is_plain_key(key) ->
        put_entry(old, id, key, value, nil)
        true

      _ ->
        false
    end
  end

  def try_set(_id, _key, _value), do: false

  @doc """
  Sets the element or entry `key` of the list or map `id` to
  `combine.(current, value)`, where `current` is what it holds, and
  returns `:ok`. Returns `slow` and changes nothing where `try_get/3` or
  `try_set/3` would refuse, when the map has no `key`, or when `combine`
  returns `slow`. Assumes `combine` returns nothing else that is a tuple.
  """
  def try_update(id, key, value, combine, slow) do
    # Find the element once for the read and the write. A read with
    # `try_get/3` and then a write with `try_set/3` reads the process
    # dictionary and checks the key twice: on a list of 4 elements that
    # takes 25 ns where this takes 21.
    case :erlang.get(id) do
      {:list, items, s} = old when is_integer(key) and key >= 0 and key < tuple_size(items) ->
        case combine.(:erlang.element(key + 1, items), value) do
          ^slow ->
            slow

          new ->
            put(id, s, old, {:list, :erlang.setelement(key + 1, items, new), s})
        end

      {:list, root, count, pushed, size, s} = old when is_integer(key) and key >= 0 ->
        if key < count do
          # Read and write the element in one walk down the tree.
          case Tree.update(root, count, key, value, combine, slow) do
            ^slow -> slow
            root -> put(id, s, old, {:list, root, count, pushed, size, s})
          end
        else
          # The index is out of range, or the element was pushed since
          # the tree was built and the slow path moves it into the tree.
          slow
        end

      {:map, entries, next, s} = old when is_plain_key(key) ->
        case entries do
          %{^key => {first, current, order}} ->
            case combine.(current, value) do
              ^slow -> slow
              new -> put(id, s, old, {:map, %{entries | key => {first, new, order}}, next, s})
            end

          _ ->
            slow
        end

      _ ->
        slow
    end
  end

  @doc """
  Returns the value at `key` of the object `id` if it is a map, `default`
  if it is a map without the key, and `none` where `map_fetch/3` would
  raise or charge for the key.
  """
  def try_map_get(id, key, default, none) do
    case :erlang.get(id) do
      {:map, entries, _, _} when is_plain_key(key) ->
        case entries do
          %{^key => {_key, value, _order}} -> value
          _ -> default
        end

      _ ->
        none
    end
  end

  @doc "Returns the number of elements of the object `id` if it is a list, or `default`."
  def try_list_size(id, default) do
    case :erlang.get(id) do
      {:list, items, _} -> tuple_size(items)
      {:list, _, _, _, size, _} -> size
      _ -> default
    end
  end

  # ---------------------------------------------------------------------
  # Boxes

  @doc "Allocates a box holding `value`, and returns its value."
  def new_box(value) do
    count_stored(value)
    alloc({:box, value, :erlang.get(@stamp)}, 1)
  end

  @doc """
  Expands to the value in the box `id`, as `box_get/1` returns it. It
  calls no function, so compiled code can read a box without saving
  anything on the stack.
  """
  defmacro box_value(id) do
    quote do
      :erlang.element(2, :erlang.get(unquote(id)))
    end
  end

  @doc "Returns the value in the box `id`."
  def box_get(id) do
    {:box, value, _} = :erlang.get(id)
    value
  end

  @doc "Sets the value in the box `id`. Returns whether it stored a tuple or a function."
  def box_set(id, value) do
    {:box, _, s} = old = :erlang.get(id)
    put(id, s, old, {:box, value, s})
    count_stored(value)
  end

  # ---------------------------------------------------------------------
  # Objects built at ids reserved in advance, for `Glebe.Value.unpack/1`

  @doc """
  Reserves `n` object ids and returns the first. Each must be given an
  object by `fill_list/2`, `fill_map/2` or `fill_box/2` before anything
  reads it.
  """
  def reserve(n) do
    id = next_id()
    :erlang.put(@next, id + n)
    id
  end

  @doc """
  Returns `{stored, n}` when the list `id` holds only numbers, symbols,
  booleans and nil, and nil otherwise. `stored` is the list's `n`
  elements in the form the heap keeps them in, for `fill_stored/2` to
  store as they are in another process. Such elements hold no object,
  no code and no binary that `Glebe.Value.pack/3` would copy, so nothing
  in them needs rewriting on the way.
  """
  def list_stored(id) do
    case :erlang.get(id) do
      {:list, items, _} ->
        n = tuple_size(items)
        if plain_items?(items, n), do: {{:items, items}, n}

      {:list, _, _, _, _, _} ->
        {:list, root, size, [], size, _} = settled(id)
        if plain_tree?(root, size), do: {{:tree, root, size}, size}
    end
  end

  # A value that is the same term in every process and has no size (see
  # `Glebe.Ops.size/1`).
  defguardp is_plain(value)
            when is_number(value) or is_atom(value) or
                   (is_tuple(value) and tuple_size(value) == 3 and elem(value, 0) == :sym)

  defp plain_items?(_items, 0), do: true

  defp plain_items?(items, i) when is_plain(:erlang.element(i, items)),
    do: plain_items?(items, i - 1)

  defp plain_items?(_items, _i), do: false

  defp plain_tree?(root, count) do
    Tree.foldl(root, count, true, fn
      value, true when is_plain(value) -> true
      _value, _ -> throw(:not_plain)
    end)
  catch
    :not_plain -> false
  end

  @doc """
  Makes the reserved id `id` a list holding the elements `stored`, which
  `list_stored/1` returned, and counts them as `fill_list/2` does.
  """
  def fill_stored(id, {:items, items}) do
    :erlang.put(id, {:list, items, :erlang.get(@stamp)})
    bump(@allocated, 1 + tuple_size(items))
    :ok
  end

  def fill_stored(id, {:tree, root, n}) do
    :erlang.put(id, {:list, root, n, [], n, :erlang.get(@stamp)})
    bump(@allocated, 1 + n)
    :ok
  end

  @doc "Makes the reserved id `id` a list holding `items`, as `new_list/1` does."
  def fill_list(id, items) do
    n = length(items)
    :erlang.put(id, list_object(items, n, :erlang.get(@stamp)))
    store(items)
    bump(@allocated, 1 + n)
    :ok
  end

  @doc """
  Makes the reserved id `id` a map holding `pairs`, as `new_map/2` does.
  Assumes that no two keys in `pairs` are equal.
  """
  def fill_map(id, pairs) do
    {entries, size, stored} = fill_entries(pairs, [], 0, 0)
    :erlang.put(id, {:map, :maps.from_list(entries), size, :erlang.get(@stamp)})
    if stored > 0, do: bump(@stored, stored)
    bump(@allocated, 1 + size + stored)
    :ok
  end

  # Returns the entries of a map holding `pairs`, with their number and
  # the size of their values.
  defp fill_entries([{k, v} | pairs], entries, order, stored) do
    entry = {key(k), {k, v, order}}
    fill_entries(pairs, [entry | entries], order + 1, stored + Glebe.Ops.size(v))
  end

  defp fill_entries([], entries, size, stored), do: {entries, size, stored}

  @doc "Makes the reserved id `id` a box holding `value`, as `new_box/1` does."
  def fill_box(id, value) do
    :erlang.put(id, {:box, value, :erlang.get(@stamp)})
    count_stored(value)
    bump(@allocated, 1)
    :ok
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
  def collect?, do: allocated() > max(kept(), @min_allocated)

  @doc """
  Erases every object in the process that `roots`, a list of values, don't
  reach, and resets the counters. Ids don't change.
  Must not be called during a turn, whose locals and log hold objects the
  roots may not reach.
  """
  def collect(roots) do
    {live, traced} = Enum.reduce(roots, {%{}, 0}, &mark/2)

    # Sweep the whole dictionary. It holds the objects the last collection
    # kept plus those allocated since, so this costs about as much as the
    # marking did.
    for key <- :erlang.get_keys(), is_integer(key), not is_map_key(live, key) do
      :erlang.erase(key)
    end

    :erlang.put(@allocated, 0)
    :erlang.put(@kept, traced)
    :ok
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
        {:list, items, _} ->
          Enum.reduce(Tuple.to_list(items), acc, fn v, acc -> mark(v, step(acc)) end)

        {:list, root, count, pushed, _, _} ->
          acc = Tree.foldl(root, count, acc, fn v, acc -> mark(v, step(acc)) end)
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
        {:list, items, _} ->
          Enum.reduce(Tuple.to_list(items), state, &code/2)

        {:list, root, count, pushed, _, _} ->
          state = Tree.foldl(root, count, state, &code/2)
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
    {next_id(), allocated(), stored()}
  end

  @doc "Ends the turn `begin/0` started, keeping its changes."
  def commit do
    :erlang.erase(@stamp)
    :erlang.erase(@log)
    :ok
  end

  @doc """
  Ends the turn `begin/0` started, undoing its changes: puts back each
  object it wrote, erases each object it allocated, and sets the counters
  to what they were. Values that refer to those objects must not outlive
  the turn.
  """
  def rollback({mark, allocated, stored}) do
    Enum.each(:erlang.erase(@log), fn {id, old} -> :erlang.put(id, old) end)
    :erlang.erase(@stamp)
    :erlang.put(@allocated, allocated)
    :erlang.put(@stored, stored)
    drop_since(mark)
  end

  @doc """
  Runs `fun` and returns its result, then erases the objects it
  allocated and sets the counters to what they were, even if it throws.
  Values that refer to those objects must not outlive the call.
  """
  def scratch(fun) do
    mark = next_id()
    allocated = allocated()
    stored = stored()

    try do
      fun.()
    after
      drop_since(mark)
      :erlang.put(@allocated, allocated)
      :erlang.put(@stored, stored)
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
  # being stored in an object, and returns true when any has a size.
  defp store(values) do
    case Enum.reduce(values, 0, fn v, acc -> acc + Glebe.Ops.size(v) end) do
      0 ->
        false

      n ->
        bump(@stored, n)
        bump(@allocated, n)
        true
    end
  end

  # Counts `value`, which is being stored in an object, and returns true
  # when it has a size.
  defp count_stored(value) when is_leaf(value), do: false

  defp count_stored(value) do
    case Glebe.Ops.size(value) do
      0 ->
        false

      n ->
        bump(@stored, n)
        bump(@allocated, n)
        true
    end
  end

  defp alloc(contents, size) do
    id = next_id()
    :erlang.put(@next, id + 1)
    :erlang.put(id, contents)
    bump(@allocated, size)
    {:obj, id}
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
