defmodule Glebe.Compile.Rt do
  @moduledoc """
  Holds what the code `Glebe.Compile.Beam` generates calls at run time: the
  slow paths of the operators, and the fast paths of heap reads and writes.

  A function named `fast_*` returns `slow/0`'s atom instead of charging
  fuel or raising, so generated code can call it without first writing
  its fuel count to the process dictionary.
  """

  import Glebe.Error, only: [raise_error: 2]
  alias Glebe.{Code, Compile, Cost, Heap, Ops, Turn}

  @left Turn.left_key()
  @slow :"$glebe_slow"

  # The process dictionary keys of the running turn's stamp and of the heap
  # counters, which `Glebe.Heap` and `Glebe.Turn` own. The fast paths read
  # them directly: when an object's stamp is the turn's, the turn has
  # logged the object already, so a write only has to store the new form.
  @stamp :glebe_stamp
  @heap :glebe_heap

  # A value `Glebe.Ops.size/1` counts as 0, so storing it charges nothing.
  defguardp is_leaf(value)
            when not is_tuple(value) or (elem(value, 0) != :tup and elem(value, 0) != :fn)

  @doc "Returns the atom a `fast_*` function returns when it can't do the work."
  def slow, do: @slow

  @doc """
  Moves fuel from the reserve after the count `left` went below zero, and
  returns the new count. Throws as `Glebe.Turn.refill/0` does.
  """
  def refill(left) do
    :erlang.put(@left, left)
    Turn.refill()
    :erlang.get(@left)
  end

  def truthy(value), do: Ops.truthy?(value, nil)
  def binary(op, a, b), do: Ops.binary(op, a, b, Turn.heap())
  def unary(op, a), do: Ops.unary(op, a, Turn.heap())

  def equal(a, b), do: Compile.equal?(a, b)
  def not_equal(a, b), do: not Compile.equal?(a, b)

  for {op, accept} <- [<: [:lt], <=: [:lt, :eq], >: [:gt], >=: [:gt, :eq]] do
    def compare(unquote(op), a, b) do
      if is_number(a) and is_number(b),
        do: unquote(op)(a, b),
        else:
          Ops.compare(unquote(op), a, b, Turn.heap(), &Cost.charge_compare/1) in unquote(accept)
    end
  end

  def sub(a, b), do: Ops.binary(:-, a, b, Turn.heap())
  def mul(a, b), do: Ops.binary(:*, a, b, Turn.heap())
  def mod(a, b), do: Ops.binary(:%, a, b, Turn.heap())

  def new_box(value), do: Turn.alloc(&Heap.new_box(&1, value))
  def box_get({:obj, id}), do: Heap.box_get(nil, id)

  def box_set({:obj, id}, value) do
    Turn.put_heap(Heap.box_set(Turn.heap(), id, value))
    value
  end

  def new_list(items), do: Turn.alloc(&Heap.new_list(&1, items))
  def new_map(pairs), do: Turn.alloc(&Heap.new_map(&1, pairs, fn n -> Cost.charge_key(n) end))

  def range(a, b, inclusive?) when is_integer(a) and is_integer(b), do: {:range, a, b, inclusive?}
  def range(_a, _b, _inclusive?), do: raise_error(:type, "a range's ends must be integers")

  @doc "Returns the `n` elements `value` unpacks into, as a list."
  def unpack(value, n) do
    items = Compile.elements(value)

    if length(items) != n do
      raise_error(:type, "can't unpack #{length(items)} values into #{n} names")
    end

    items
  end

  def raise_value(error) do
    Compile.check_error!(error)
    throw({:glebe_raise, error})
  end

  def set(container, key, value) do
    Compile.set(container, key, value)
    value
  end

  def call_entry(hash, index, args), do: Code.call(hash, index, args)

  @doc """
  Calls the function value `f` with `args`, as `Glebe.Code.apply_value/2`
  does. A function in a module `Glebe.Compile.Beam` loaded is called
  through that module's `dx/3`, which skips the entry's wrappers.
  """
  def call_value({:fn, hash, index, captures} = f, args) do
    case :persistent_term.get({Glebe.Compile.Beam, hash}, nil) do
      nil -> Code.apply_value(f, args)
      module -> module.dx(index, args, captures)
    end
  end

  def call_value(f, args), do: Code.apply_value(f, args)

  @doc "Sets the box to `value` and returns `:ok`, or returns the slow atom."
  def fast_box_set({:obj, id}, value) when is_leaf(value) do
    {:box, _, s} = :erlang.get(id)

    case :erlang.get(@stamp) do
      ^s -> :erlang.put(id, {:box, value, s})
      # The turn's first write to the box: log it. Storing a leaf changes
      # no counter, so the heap `box_set/3` returns is the one in place.
      _ -> Heap.box_set(Turn.heap(), id, value)
    end

    :ok
  end

  def fast_box_set(_box, _value), do: @slow
  def call_builtin(module, name, args), do: Glebe.Builtins.Impl.call(module, name, args)

  # ---------------------------------------------------------------------
  # Fast paths

  @doc "Returns `container[key]`, or the slow atom."
  def fast_get({:obj, id}, key) do
    case :erlang.get(id) do
      {:list, array, [], _} when is_integer(key) and key >= 0 ->
        if key < :array.size(array), do: :array.get(key, array), else: @slow

      {:map, entries, _, _} when is_integer(key) or is_binary(key) or is_atom(key) ->
        case entries do
          %{^key => {_, value, _}} -> value
          _ -> @slow
        end

      _ ->
        @slow
    end
  end

  def fast_get({:tup, elements, _}, key)
      when is_integer(key) and key >= 0 and key < tuple_size(elements),
      do: :erlang.element(key + 1, elements)

  def fast_get(_container, _key), do: @slow

  @doc "Sets `container[key]` to `value` and returns `:ok`, or returns the slow atom."
  def fast_set({:obj, id}, key, value) when is_leaf(value) do
    case :erlang.get(id) do
      {:list, array, [], s} when is_integer(key) and key >= 0 ->
        cond do
          key >= :array.size(array) ->
            @slow

          s === :erlang.get(@stamp) ->
            :erlang.put(id, {:list, :array.set(key, value, array), [], s})
            :ok

          true ->
            Turn.put_heap(Heap.list_set(Turn.heap(), id, key, value))
            :ok
        end

      {:map, entries, next, s} when is_integer(key) or is_binary(key) or is_atom(key) ->
        stamp = :erlang.get(@stamp)

        case entries do
          # Replace the value of a key the map has. The entry count stays,
          # so no counter changes.
          %{^key => {first, _, order}} when s === stamp ->
            :erlang.put(id, {:map, %{entries | key => {first, value, order}}, next, s})

          _ ->
            Turn.put_heap(Heap.map_put(Turn.heap(), id, key, value, nil))
        end

        :ok

      _ ->
        @slow
    end
  end

  def fast_set(_container, _key, _value), do: @slow

  @doc "Appends `value` to `list` and returns nil, or returns the slow atom."
  def fast_push({:obj, id}, value) when is_leaf(value) do
    case :erlang.get(id) do
      {:list, array, pushed, s} ->
        if s === :erlang.get(@stamp) do
          :erlang.put(id, {:list, array, [value | pushed], s})
          heap = :erlang.get(@heap)
          :erlang.put(@heap, %{heap | allocated: heap.allocated + 1})
        else
          Turn.put_heap(Heap.list_push(Turn.heap(), id, value))
        end

        nil

      _ ->
        @slow
    end
  end

  def fast_push(_list, _value), do: @slow

  @doc "Returns the length of `list`, or the slow atom."
  def fast_len({:obj, id}) do
    case :erlang.get(id) do
      {:list, array, [], _} -> :array.size(array)
      {:list, array, pushed, _} -> :array.size(array) + length(pushed)
      _ -> @slow
    end
  end

  def fast_len(_list), do: @slow

  @doc "Returns `Map.get(map, key, default)`, or the slow atom."
  def fast_map_get({:obj, id}, key, default)
      when is_integer(key) or is_binary(key) or is_atom(key) do
    case :erlang.get(id) do
      {:map, entries, _, _} ->
        case entries do
          %{^key => {_, value, _}} -> value
          _ -> default
        end

      _ ->
        @slow
    end
  end

  def fast_map_get(_map, _key, _default), do: @slow
end
