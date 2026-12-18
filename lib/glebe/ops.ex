defmodule Glebe.Ops do
  @moduledoc """
  Applies Glebe's operators to values. The checker uses it to compute
  constant expressions, and the interpreter uses it at run time, so the two
  always agree.

  A value is one of:

    * an integer, a float, a string (a binary), `true`, `false` or `nil`;
    * a symbol, `{:sym, name}`, with `name` a binary;
    * a tuple, `{:tup, elements}`, with `elements` an Elixir tuple;
    * a list or map, `{:obj, id}`, whose contents are in a `Glebe.Heap`;
    * a range, `{:range, from, to, inclusive?}`, with integer ends;
    * a function, `{:fn, ...}`, an actor definition, `{:def, ...}`, or any
      other term, which is equal only to itself and counts as true.

  Functions that read lists or maps take the heap that holds them. Errors
  are thrown with `Glebe.Error.raise_error/2`: `arithmetic` for division by
  zero or a float too large to represent, and `type` for an operand of the
  wrong kind. `&&` and `||` are not here, because they return one of their
  operands; `short_circuits?/3` returns which one.
  """

  import Glebe.Error, only: [raise_error: 2]
  alias Glebe.Heap

  # Integers hold at most this many bits, besides their sign. Arithmetic on
  # unbounded integers takes more than linear time in their size, which a
  # price per operator can't cover, and 1,024 bits keeps every operator
  # under a microsecond.
  @int_bits 1024
  @int_limit Bitwise.bsl(1, @int_bits)
  # The largest integer the 64-bit BEAM holds without a bignum.
  @small_max Bitwise.bsl(1, 59) - 1

  @doc "Returns the most bits an integer may hold, besides its sign."
  def int_bits, do: @int_bits

  @doc "Returns whether `n` is an integer Glebe can hold: below 2^1024 in magnitude."
  def int_fits?(n) when is_integer(n), do: n < @int_limit and n > -@int_limit

  @doc """
  Returns the result of the binary operator `op` on `a` and `b`.

  Arithmetic takes numbers, and `+` also joins two strings. An integer
  result larger than 1,024 bits raises `arithmetic`. An integer and
  a float give a float, and `/` always gives a float. `%` rounds toward
  negative infinity. `==` and `!=` never raise; see `equal?/3`. Ordering
  takes two numbers, two strings or two tuples; see `compare/3`.
  """
  def binary(:+, a, b, _heap) when is_number(a) and is_number(b), do: arithmetic(fn -> a + b end)
  def binary(:+, a, b, _heap) when is_binary(a) and is_binary(b), do: a <> b
  def binary(:+, a, b, heap), do: type_error(:+, "two numbers or two strings", [a, b], heap)

  def binary(op, a, b, heap) when op in [:-, :*] do
    numbers!(op, a, b, heap)
    arithmetic(fn -> apply(Kernel, op, [a, b]) end)
  end

  def binary(:/, a, b, heap) do
    numbers!(:/, a, b, heap)
    nonzero!(b)
    arithmetic(fn -> a / b end)
  end

  def binary(:%, a, b, heap) do
    numbers!(:%, a, b, heap)
    nonzero!(b)
    arithmetic(fn -> modulo(a, b) end)
  end

  def binary(:==, a, b, heap), do: equal?(a, b, heap)
  def binary(:!=, a, b, heap), do: not equal?(a, b, heap)
  def binary(:<, a, b, heap), do: compare(:<, a, b, heap) == :lt
  def binary(:<=, a, b, heap), do: compare(:<=, a, b, heap) != :gt
  def binary(:>, a, b, heap), do: compare(:>, a, b, heap) == :gt
  def binary(:>=, a, b, heap), do: compare(:>=, a, b, heap) != :lt

  @doc """
  Returns the result of the unary operator `op` on `a`. `:-` takes a
  number. `:!` takes any value and returns whether it counts as false.
  """
  def unary(:-, a, _heap) when is_number(a), do: -a
  def unary(:-, a, heap), do: type_error(:-, "a number", [a], heap)
  def unary(:!, a, heap), do: not truthy?(a, heap)

  @doc """
  Returns whether `value` counts as true in a condition. `false`, `nil`,
  zero, the empty string, and empty tuples, lists, maps and ranges count as
  false; everything else counts as true.
  """
  def truthy?(value, _heap) when value in [false, nil, ""], do: false
  def truthy?(value, _heap) when is_number(value), do: value != 0
  def truthy?({:tup, elements}, _heap), do: tuple_size(elements) > 0
  def truthy?({:range, from, to, true}, _heap), do: from <= to
  def truthy?({:range, from, to, false}, _heap), do: from < to

  def truthy?({:obj, id}, heap) do
    case Heap.kind(heap, id) do
      :list -> Heap.list_size(heap, id) > 0
      :map -> Heap.map_size(heap, id) > 0
    end
  end

  def truthy?(_value, _heap), do: true

  @doc """
  Returns true when `&&` or `||` returns its left operand `a` without
  evaluating its right one. Otherwise the operator returns its right
  operand.
  """
  def short_circuits?(:&&, a, heap), do: not truthy?(a, heap)
  def short_circuits?(:||, a, heap), do: truthy?(a, heap)

  @doc """
  Returns whether `a == b`. Numbers compare by value, so `1 == 1.0`.
  Tuples and lists compare element by element, maps by their entries in
  any order, and ranges by their ends. Values of different kinds are never
  equal, and any other term is equal only to itself. Terminates on cyclic
  lists and maps.
  """
  def equal?(a, b, heap), do: equal?(a, b, heap, MapSet.new())

  defp equal?(a, b, _heap, _seen) when is_number(a) and is_number(b), do: a == b

  defp equal?({:tup, xs}, {:tup, ys}, heap, seen) do
    tuple_size(xs) == tuple_size(ys) and
      all_equal?(Tuple.to_list(xs), Tuple.to_list(ys), heap, seen)
  end

  defp equal?({:obj, id}, {:obj, id}, _heap, _seen), do: true

  defp equal?({:obj, a}, {:obj, b}, heap, seen) do
    # Assume a pair already being compared further up is equal. A
    # difference anywhere else still makes the whole comparison false, and
    # the assumption makes comparing cyclic structures terminate.
    if MapSet.member?(seen, {a, b}) do
      true
    else
      seen = MapSet.put(seen, {a, b})

      case {Heap.kind(heap, a), Heap.kind(heap, b)} do
        {:list, :list} ->
          Heap.list_size(heap, a) == Heap.list_size(heap, b) and
            all_equal?(Heap.list_items(heap, a), Heap.list_items(heap, b), heap, seen)

        {:map, :map} ->
          Heap.map_size(heap, a) == Heap.map_size(heap, b) and
            Enum.all?(Heap.map_normalized_keys(heap, a), fn norm ->
              {:ok, {_, x}} = Heap.map_fetch_normalized(heap, a, norm)

              case Heap.map_fetch_normalized(heap, b, norm) do
                {:ok, {_, y}} -> equal?(x, y, heap, seen)
                :error -> false
              end
            end)

        _ ->
          false
      end
    end
  end

  defp equal?(a, b, _heap, _seen), do: a === b

  defp all_equal?(xs, ys, heap, seen) do
    Enum.zip(xs, ys) |> Enum.all?(fn {x, y} -> equal?(x, y, heap, seen) end)
  end

  @doc """
  Returns `:lt`, `:eq` or `:gt`. Raises `type` naming the operator `op`
  when the values can't be ordered.

  Numbers order by value. Strings order by code point. Tuples order by
  their first pair of elements that aren't `==`, and a tuple that matches
  the start of a longer one comes first; only that pair needs to be
  orderable. Nothing else can be ordered.
  """
  def compare(op, a, b, heap) when is_number(a) and is_number(b), do: order(a, b, op, heap)

  # Erlang compares binaries byte by byte, and UTF-8 byte order is code
  # point order.
  def compare(op, a, b, heap) when is_binary(a) and is_binary(b), do: order(a, b, op, heap)

  def compare(op, {:tup, xs}, {:tup, ys}, heap),
    do: compare_items(op, Tuple.to_list(xs), Tuple.to_list(ys), heap)

  def compare(op, a, b, heap) do
    raise_error(:type, "`#{op}` can't order #{describe(a, heap)} and #{describe(b, heap)}")
  end

  defp compare_items(_op, [], [], _heap), do: :eq
  defp compare_items(_op, [], _, _heap), do: :lt
  defp compare_items(_op, _, [], _heap), do: :gt

  defp compare_items(op, [x | xs], [y | ys], heap) do
    if equal?(x, y, heap), do: compare_items(op, xs, ys, heap), else: compare(op, x, y, heap)
  end

  defp order(a, b, _op, _heap) do
    cond do
      a < b -> :lt
      a > b -> :gt
      true -> :eq
    end
  end

  @doc """
  Returns `value` written as Glebe source, as the `inspect` built-in does.
  A list or map that contains itself is shown as `[...]` or `{...}` where
  it repeats.

  Options:

    * `:limit` - the most bytes to write. Past it the text ends with
      `...`, and the rest of `value` isn't visited. Default: no limit.
    * `:charge` - a function called with the size of each piece of text
      as it is written, before the next piece. Default: none.
  """
  def show(value, heap, opts \\ []) do
    state = {0, Keyword.get(opts, :limit, :infinity), Keyword.get(opts, :charge)}
    {text, _state} = show(value, heap, MapSet.new(), state)
    IO.iodata_to_binary(text)
  end

  defp show(nil, _heap, _seen, state), do: emit("nil", state)

  defp show(value, _heap, _seen, state) when is_boolean(value) or is_integer(value),
    do: emit(to_string(value), state)

  defp show(value, _heap, _seen, state) when is_float(value),
    do: emit(Float.to_string(value), state)

  defp show(value, _heap, _seen, state) when is_binary(value),
    do: emit(Kernel.inspect(value), state)

  defp show({:sym, name}, _heap, _seen, state), do: emit(":" <> name, state)
  defp show({:range, a, b, true}, _heap, _seen, state), do: emit("#{a}..=#{b}", state)
  defp show({:range, a, b, false}, _heap, _seen, state), do: emit("#{a}..#{b}", state)

  defp show({:tup, {one}}, heap, seen, state) do
    {open, state} = emit("(", state)
    {inner, state} = show(one, heap, seen, state)
    {close, state} = emit(",)", state)
    {[open, inner, close], state}
  end

  defp show({:tup, elements}, heap, seen, state) do
    show_all(Tuple.to_list(elements), "(", ")", state, &show(&1, heap, seen, &2))
  end

  defp show({:obj, id}, heap, seen, state) do
    kind = Heap.kind(heap, id)

    cond do
      MapSet.member?(seen, id) and kind == :list ->
        emit("[...]", state)

      MapSet.member?(seen, id) ->
        emit("{...}", state)

      kind == :list ->
        seen = MapSet.put(seen, id)
        show_all(Heap.list_items(heap, id), "[", "]", state, &show(&1, heap, seen, &2))

      true ->
        seen = MapSet.put(seen, id)

        show_all(Heap.map_entries(heap, id), "{", "}", state, fn {k, v}, state ->
          {key, state} = show(k, heap, seen, state)
          {colon, state} = emit(": ", state)
          {value, state} = show(v, heap, seen, state)
          {[key, colon, value], state}
        end)
    end
  end

  defp show(_value, _heap, _seen, state), do: emit("<function>", state)

  # Writes `items` with `show_item`, between `open` and `close` and
  # separated by commas. Stops visiting items once the limit is reached.
  defp show_all(items, open, close, state, show_item) do
    {first, state} = emit(open, state)

    {parts, state} =
      items
      |> Enum.with_index()
      |> Enum.reduce_while({[], state}, fn {item, i}, {parts, state} ->
        if full?(state) do
          {:halt, {parts, state}}
        else
          {comma, state} = if i == 0, do: {[], state}, else: emit(", ", state)
          {text, state} = show_item.(item, state)
          {:cont, {[parts, comma, text], state}}
        end
      end)

    {last, state} = emit(close, state)
    {[first, parts, last], state}
  end

  defp full?({used, limit, _charge}), do: used >= limit

  # Drops a character cut off at the end of `prefix`, so the text stays
  # valid UTF-8.
  defp whole_chars(prefix) do
    case :unicode.characters_to_binary(prefix) do
      {:incomplete, whole, _rest} -> whole
      whole when is_binary(whole) -> whole
    end
  end

  # Returns `text`, cut to the limit, and the state after writing it. Once
  # the limit is reached, ends the text with `...` and writes nothing more.
  defp emit(text, {used, limit, charge} = state) do
    size = byte_size(text)

    cond do
      used >= limit ->
        {[], state}

      used + size > limit ->
        {[whole_chars(binary_part(text, 0, limit - used)), "..."], {limit, limit, charge}}

      true ->
        if charge, do: charge.(size)
        {text, {used + size, limit, charge}}
    end
  end

  @doc """
  Returns a short description of the kind of `value`, such as "a number"
  or "a list", for error messages.
  """
  def describe(value, _heap) when is_number(value), do: "a number"
  def describe(value, _heap) when is_binary(value), do: "a string"
  def describe(value, _heap) when is_boolean(value), do: "a boolean"
  def describe(nil, _heap), do: "nil"
  def describe({:sym, _}, _heap), do: "a symbol"
  def describe({:tup, _}, _heap), do: "a tuple"
  def describe({:range, _, _, _}, _heap), do: "a range"
  def describe({:obj, id}, heap), do: "a #{Heap.kind(heap, id)}"
  def describe({:def, _, _}, _heap), do: "an actor definition"
  def describe(_value, _heap), do: "a function"

  # ---------------------------------------------------------------------

  defp numbers!(_op, a, b, _heap) when is_number(a) and is_number(b), do: :ok
  defp numbers!(op, a, b, heap), do: type_error(op, "numbers", [a, b], heap)

  defp nonzero!(b) when b == 0, do: raise_error(:arithmetic, "division by zero")
  defp nonzero!(_), do: :ok

  # Floored modulo: the result takes the sign of the divisor.
  defp modulo(a, b) when is_integer(a) and is_integer(b), do: Integer.mod(a, b)

  defp modulo(a, b) do
    r = :math.fmod(a, b)
    if r != 0 and r < 0 != b < 0, do: r + b, else: r
  end

  # The BEAM raises on a float result too large to represent, so a result
  # here is always finite.
  defp arithmetic(fun) do
    # Compare with the largest small integer first, because comparing with
    # a bignum such as the limit takes about 12 ns and most results are
    # small. Only a result that is already a bignum pays for that.
    case fun.() do
      n when is_integer(n) and (n > @small_max or n < -@small_max) ->
        if int_fits?(n),
          do: n,
          else: raise_error(:arithmetic, "the result is larger than #{@int_bits} bits")

      n ->
        n
    end
  rescue
    ArithmeticError -> raise_error(:arithmetic, "the result is too large to represent")
  end

  defp type_error(op, takes, operands, heap) do
    got = Enum.map_join(operands, " and ", &describe(&1, heap))
    raise_error(:type, "`#{op}` takes #{takes}, not #{got}")
  end
end
