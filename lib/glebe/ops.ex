defmodule Glebe.Ops do
  @moduledoc """
  Applies Glebe's operators to values. The checker uses it to compute
  constant expressions, and the interpreter uses it at run time, so the two
  always agree.

  A value is one of:

    * an integer, a float, a string (a binary), `true`, `false` or `nil`;
    * a symbol, `{:sym, number, name}`, with `name` a binary and `number`
      as `symbol_number/1` returns for it, built with `symbol/1`;
    * a tuple, `{:tup, elements, size}`, with `elements` an Elixir tuple
      and `size` as `size/1` returns, built with `tuple/1`;
    * a list or map, `{:obj, id}`, whose contents are in a `Glebe.Heap`;
    * a range, `{:range, from, to, inclusive?}`, with integer ends;
    * a function, `{:fn, hash, index, captures}`, with `captures` a tuple
      value of the values it captured;
    * an actor definition, `{:def, ...}`;
    * a reference to an actor, `{:ref, pid, gates}`, with `gates` a list
      of the revocation tokens messages through it must pass, which holds
      `{:control, token}` for a control capability, or `{:revoker, token}`
      for a revoker;
    * or any other term, which is equal only to itself and counts as true.

  Functions that read lists or maps read them from the calling process's
  heap (see `Glebe.Heap`). Errors are thrown with
  `Glebe.Error.raise_error/2`: `arithmetic` for division by
  zero or a float too large to represent, and `type` for an operand of the
  wrong kind. `&&` and `||` are not here, because they return one of their
  operands; `short_circuits?/2` returns which one.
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

  # A tuple holds at most this many elements, counting those of the tuples
  # and functions inside it. A tuple can hold another twice, so without a
  # cap forty steps build one with 2^40 leaves, and walks outside a turn,
  # such as the collector's, could never finish.
  @max_tuple 4096

  @doc """
  Returns a tuple value holding `items`, an Elixir list. Raises
  `bad_value` when its size passes 4,096.
  """
  def tuple(items), do: checked({:tup, List.to_tuple(items), sizes(items, 0)})

  @doc """
  Returns a tuple value holding the elements of `elements`, an Elixir
  tuple of one to three values, as `tuple/1` does without building a list.
  """
  def tuple_of({a} = t), do: checked({:tup, t, 1 + size(a)})
  def tuple_of({a, b} = t), do: checked({:tup, t, 2 + size(a) + size(b)})
  def tuple_of({a, b, c} = t), do: checked({:tup, t, 3 + size(a) + size(b) + size(c)})

  # Returns the number of items plus their sizes.
  defp sizes([item | items], acc), do: sizes(items, acc + 1 + size(item))
  defp sizes([], acc), do: acc

  defp checked({:tup, _, size} = tuple) when size <= @max_tuple, do: tuple

  defp checked(_tuple) do
    raise_error(
      :bad_value,
      "a tuple can hold at most #{@max_tuple} elements, counting those of the tuples and functions inside it"
    )
  end

  @doc """
  Returns the number of elements walking `value` visits: for a tuple, its
  elements plus the sizes of the tuples and functions among them; for a
  function, the size of its captures; 0 for anything else. Takes constant
  time.
  """
  def size({:tup, _, size}), do: size
  def size({:fn, _, _, {:tup, _, size}}), do: size
  def size(_value), do: 0

  @doc "Returns the symbol named `name`, a binary."
  def symbol(name), do: {:sym, symbol_number(name), name}

  @doc """
  Returns the number a symbol named `name` carries. It depends only on
  `name`, so the same name has the same number in every process and on
  every node, and it is a small integer, which the BEAM compares without
  a call.

  Two names of at most 11 characters, all lowercase letters, digits or
  underscores, never have the same number, and their numbers aren't
  negative. Any other name has a negative number, and two such names can
  have the same one. So two symbols are equal when their numbers are
  equal and either the number isn't negative or the names are equal too.
  """
  def symbol_number(name) when byte_size(name) <= 11 do
    case exact(name, 0) do
      nil -> hashed(name)
      number -> number
    end
  end

  def symbol_number(name), do: hashed(name)

  # Returns `acc` followed by the characters of `name`, each as a digit
  # from 1 to 37 of a number in base 38, or nil when `name` has a
  # character that isn't a lowercase letter, a digit or an underscore.
  # No digit is 0, so names of different lengths give different numbers.
  # Eleven digits stay under 38^11, which is less than 2^58, and the BEAM
  # holds an integer under 2^59 without a bignum. Bytes read as base 256
  # would fit only 7 characters.
  defp exact(<<c, rest::binary>>, acc) when c >= ?a and c <= ?z,
    do: exact(rest, acc * 38 + c - ?a + 1)

  defp exact(<<c, rest::binary>>, acc) when c >= ?0 and c <= ?9,
    do: exact(rest, acc * 38 + c - ?0 + 27)

  defp exact(<<?_, rest::binary>>, acc), do: exact(rest, acc * 38 + 37)
  defp exact(<<>>, acc), do: acc
  defp exact(_name, _acc), do: nil

  defp hashed(name), do: -1 - :erlang.phash2(name, 4_294_967_296)

  @doc """
  Returns the integer `n`, the result of an operator. Raises `arithmetic`
  when it is larger than 1,024 bits.
  """
  def int(n) when n > @small_max or n < -@small_max do
    if int_fits?(n),
      do: n,
      else: raise_error(:arithmetic, "the result is larger than #{@int_bits} bits")
  end

  def int(n), do: n

  @doc "Returns the most bits an integer may hold, besides its sign."
  def int_bits, do: @int_bits

  @doc "Returns whether `n` is an integer Glebe can hold: below 2^1024 in magnitude."
  def int_fits?(n) when is_integer(n), do: n < @int_limit and n > -@int_limit

  @doc """
  Returns the result of the binary operator `op` on `a` and `b`.

  Arithmetic takes numbers, and `+` also joins two strings or two bytes
  values. An integer
  result larger than 1,024 bits raises `arithmetic`. An integer and
  a float give a float, and `/` always gives a float. `%` rounds toward
  negative infinity. `==` and `!=` never raise; see `equal?/3`. Ordering
  takes two numbers, two strings, two bytes values or two tuples; see
  `compare/4`.
  """
  def binary(:+, a, b) when is_integer(a) and is_integer(b), do: int(a + b)
  def binary(:-, a, b) when is_integer(a) and is_integer(b), do: int(a - b)
  def binary(:*, a, b) when is_integer(a) and is_integer(b), do: int(a * b)
  def binary(:+, a, b) when is_number(a) and is_number(b), do: arithmetic(fn -> a + b end)
  def binary(:+, a, b) when is_binary(a) and is_binary(b), do: a <> b
  def binary(:+, {:bytes, a}, {:bytes, b}), do: {:bytes, a <> b}

  def binary(:+, a, b),
    do: type_error(:+, "two numbers, two strings or two bytes values", [a, b])

  def binary(:-, a, b) do
    numbers!(:-, a, b)
    arithmetic(fn -> a - b end)
  end

  def binary(:*, a, b) do
    numbers!(:*, a, b)
    arithmetic(fn -> a * b end)
  end

  def binary(:/, a, b) do
    numbers!(:/, a, b)
    nonzero!(b)
    arithmetic(fn -> a / b end)
  end

  def binary(:%, a, b) do
    numbers!(:%, a, b)
    nonzero!(b)
    arithmetic(fn -> modulo(a, b) end)
  end

  def binary(:==, a, b), do: equal?(a, b)
  def binary(:!=, a, b), do: not equal?(a, b)
  def binary(:<, a, b), do: compare(:<, a, b) == :lt
  def binary(:<=, a, b), do: compare(:<=, a, b) != :gt
  def binary(:>, a, b), do: compare(:>, a, b) == :gt
  def binary(:>=, a, b), do: compare(:>=, a, b) != :lt

  @doc """
  Returns the result of the unary operator `op` on `a`. `:-` takes a
  number. `:!` takes any value and returns whether it counts as false.
  """
  def unary(:-, a) when is_number(a), do: -a
  def unary(:-, a), do: type_error(:-, "a number", [a])
  def unary(:!, a), do: not truthy?(a)

  @doc """
  Returns whether `value` counts as true in a condition. `false`, `nil`,
  zero, the empty string, and empty tuples, lists, maps and ranges count as
  false; everything else counts as true.
  """
  def truthy?(value) when value in [false, nil, ""], do: false
  def truthy?(value) when is_number(value), do: value != 0
  def truthy?({:tup, elements, _}), do: tuple_size(elements) > 0
  def truthy?({:bytes, data}), do: data != ""
  def truthy?({:range, from, to, true}), do: from <= to
  def truthy?({:range, from, to, false}), do: from < to

  def truthy?({:obj, id}) do
    case Heap.kind(id) do
      :list -> Heap.list_size(id) > 0
      :map -> Heap.map_size(id) > 0
    end
  end

  def truthy?(_value), do: true

  @doc """
  Returns true when `&&` or `||` returns its left operand `a` without
  evaluating its right one. Otherwise the operator returns its right
  operand.
  """
  def short_circuits?(:&&, a), do: not truthy?(a)
  def short_circuits?(:||, a), do: truthy?(a)

  @doc """
  Returns whether `a == b`. Numbers compare by value, so `1 == 1.0`.
  Tuples and lists compare element by element, maps by their entries in
  any order, and ranges by their ends. Functions are equal when they are
  the same function with the same captured values. Values of different
  kinds are never equal, and any other term is equal only to itself.
  Terminates on cyclic lists and maps.

  `charge`, if given, is called with a number of units before work that
  grows with the values' size, so a turn pays for comparing nested values
  as it goes: 1 per pair of elements or entries, and 1 per 256 bytes of a
  pair of strings of equal length. Comparing numbers, symbols or short
  strings calls it no times.
  """
  def equal?(a, b, charge \\ nil), do: eq(a, b, nil, charge)

  defp eq(a, b, _seen, _charge) when is_number(a) and is_number(b), do: a == b

  defp eq(a, b, _seen, charge) when is_binary(a) and is_binary(b) do
    # Erlang compares the sizes first, and only equal sizes compare bytes.
    if byte_size(a) == byte_size(b), do: pay_bytes(charge, byte_size(a))
    a == b
  end

  defp eq({:bytes, a}, {:bytes, b}, _seen, charge) do
    if byte_size(a) == byte_size(b), do: pay_bytes(charge, byte_size(a))
    a == b
  end

  defp eq({:tup, xs, _}, {:tup, ys, _}, seen, charge) do
    tuple_size(xs) == tuple_size(ys) and
      all_eq?(Tuple.to_list(xs), Tuple.to_list(ys), seen, charge)
  end

  defp eq({:obj, id}, {:obj, id}, _seen, _charge), do: true

  defp eq({:obj, a}, {:obj, b}, seen, charge) do
    # Assume a pair already being compared further up is equal. A
    # difference anywhere else still makes the whole comparison false, and
    # the assumption makes comparing cyclic structures terminate.
    # Make the set of pairs only once lists or maps are compared, since
    # most comparisons are of scalars.
    seen = seen || MapSet.new()

    if MapSet.member?(seen, {a, b}) do
      true
    else
      seen = MapSet.put(seen, {a, b})

      case {Heap.kind(a), Heap.kind(b)} do
        {:list, :list} ->
          Heap.list_size(a) == Heap.list_size(b) and
            all_eq?(Heap.list_items(a), Heap.list_items(b), seen, charge)

        {:map, :map} ->
          Heap.map_size(a) == Heap.map_size(b) and
            Enum.all?(Heap.map_normalized_keys(a), fn norm ->
              pay(charge)
              {:ok, {_, x}} = Heap.map_fetch_normalized(a, norm)

              case Heap.map_fetch_normalized(b, norm) do
                {:ok, {_, y}} -> eq(x, y, seen, charge)
                :error -> false
              end
            end)

        _ ->
          false
      end
    end
  end

  defp eq({:fn, _, _, _} = a, {:fn, _, _, _} = b, _seen, charge), do: same?(a, b, charge)
  defp eq(a, b, _seen, _charge), do: a === b

  defp all_eq?([x | xs], [y | ys], seen, charge) do
    pay(charge)
    eq(x, y, seen, charge) and all_eq?(xs, ys, seen, charge)
  end

  defp all_eq?([], [], _seen, _charge), do: true

  @doc """
  Returns whether `a` and `b` are the same value, as `===` does: `is` for
  values other than lists and maps. Calls `charge` as `equal?/3` does, for
  each pair of tuple elements and captured values, and for strings.
  """
  def same?(a, b, charge \\ nil)

  # Erlang compares shared parts of one term by pointer, but two terms
  # built apart are compared in full, which is exponential in the depth of
  # a tuple that holds itself twice. Walk tuples and captures here so each
  # step is paid.
  def same?({:tup, xs, _}, {:tup, ys, _}, charge) do
    tuple_size(xs) == tuple_size(ys) and all_same?(Tuple.to_list(xs), Tuple.to_list(ys), charge)
  end

  def same?({:fn, hash, index, xs}, {:fn, hash, index, ys}, charge), do: same?(xs, ys, charge)

  def same?({:fn, _, _, _}, {:fn, _, _, _}, _charge), do: false

  def same?({:bytes, a}, {:bytes, b}, charge), do: same?(a, b, charge)

  def same?(a, b, charge) when is_binary(a) and is_binary(b) do
    if byte_size(a) == byte_size(b), do: pay_bytes(charge, byte_size(a))
    a == b
  end

  def same?(a, b, _charge), do: a === b

  defp all_same?([x | xs], [y | ys], charge) do
    pay(charge)
    same?(x, y, charge) and all_same?(xs, ys, charge)
  end

  defp all_same?([], [], _charge), do: true

  defp pay(nil), do: :ok
  defp pay(charge), do: charge.(1)

  # Comparing strings runs at about 0.03 ns per byte, so 256 bytes cost
  # about what one pair of elements does.
  defp pay_bytes(nil, _bytes), do: :ok
  defp pay_bytes(_charge, bytes) when bytes < 256, do: :ok
  defp pay_bytes(charge, bytes), do: charge.(div(bytes, 256))

  @doc """
  Returns `:lt`, `:eq` or `:gt`. Raises `type` naming the operator `op`
  when the values can't be ordered. Calls `charge` as `equal?/3` does.

  Numbers order by value. Strings order by code point, and bytes values
  byte by byte, a prefix first. Tuples order by
  their first pair of elements that aren't `==`, and a tuple that matches
  the start of a longer one comes first; only that pair needs to be
  orderable. Nothing else can be ordered.
  """
  def compare(op, a, b, charge \\ nil)

  def compare(op, a, b, _charge) when is_number(a) and is_number(b),
    do: order(a, b, op)

  # Erlang compares binaries byte by byte, and UTF-8 byte order is code
  # point order.
  def compare(op, a, b, charge) when is_binary(a) and is_binary(b) do
    pay_bytes(charge, min(byte_size(a), byte_size(b)))
    order(a, b, op)
  end

  def compare(op, {:bytes, a}, {:bytes, b}, charge), do: compare(op, a, b, charge)

  def compare(op, {:tup, xs, _}, {:tup, ys, _}, charge),
    do: compare_items(op, Tuple.to_list(xs), Tuple.to_list(ys), charge)

  def compare(op, a, b, _charge) do
    raise_error(:type, "`#{op}` can't order #{describe(a)} and #{describe(b)}")
  end

  defp compare_items(_op, [], [], _charge), do: :eq
  defp compare_items(_op, [], _, _charge), do: :lt
  defp compare_items(_op, _, [], _charge), do: :gt

  defp compare_items(op, [x | xs], [y | ys], charge) do
    pay(charge)

    if equal?(x, y, charge),
      do: compare_items(op, xs, ys, charge),
      else: compare(op, x, y, charge)
  end

  defp order(a, b, _op) do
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
  def show(value, opts \\ []) do
    state = {0, Keyword.get(opts, :limit, :infinity), Keyword.get(opts, :charge)}
    {text, _state} = show(value, MapSet.new(), state)
    IO.iodata_to_binary(text)
  end

  defp show(nil, _seen, state), do: emit("nil", state)

  defp show(value, _seen, state) when is_boolean(value) or is_integer(value),
    do: emit(to_string(value), state)

  defp show(value, _seen, state) when is_float(value),
    do: emit(Float.to_string(value), state)

  defp show(value, _seen, state) when is_binary(value),
    do: emit(Kernel.inspect(value), state)

  defp show({:sym, _, name}, _seen, state), do: emit(":" <> name, state)

  # Show at most the first 32 bytes, in hexadecimal.
  defp show({:bytes, data}, _seen, state) do
    shown = binary_part(data, 0, min(byte_size(data), 32))
    more = if byte_size(data) > 32, do: "...", else: ""
    emit("<bytes #{byte_size(data)}: #{Base.encode16(shown, case: :lower)}#{more}>", state)
  end

  defp show({:range, a, b, true}, _seen, state), do: emit("#{a}..=#{b}", state)
  defp show({:range, a, b, false}, _seen, state), do: emit("#{a}..#{b}", state)

  defp show({:tup, {one}, _}, seen, state) do
    {open, state} = emit("(", state)
    {inner, state} = show(one, seen, state)
    {close, state} = emit(",)", state)
    {[open, inner, close], state}
  end

  defp show({:tup, elements, _}, seen, state) do
    show_all(Tuple.to_list(elements), "(", ")", state, &show(&1, seen, &2))
  end

  defp show({:obj, id}, seen, state) do
    kind = Heap.kind(id)

    cond do
      MapSet.member?(seen, id) and kind == :list ->
        emit("[...]", state)

      MapSet.member?(seen, id) ->
        emit("{...}", state)

      kind == :list ->
        seen = MapSet.put(seen, id)
        show_all(Heap.list_items(id), "[", "]", state, &show(&1, seen, &2))

      true ->
        seen = MapSet.put(seen, id)

        show_all(Heap.map_entries(id), "{", "}", state, fn {k, v}, state ->
          {key, state} = show(k, seen, state)
          {colon, state} = emit(": ", state)
          {value, state} = show(v, seen, state)
          {[key, colon, value], state}
        end)
    end
  end

  defp show({:ref, _, _}, _seen, state), do: emit("<reference>", state)
  defp show({:secret, s}, _seen, state), do: emit("<secret #{s.name}>", state)
  defp show({:def, _, _}, _seen, state), do: emit("<actor definition>", state)
  defp show(_value, _seen, state), do: emit("<function>", state)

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
  def describe(value) when is_number(value), do: "a number"
  def describe(value) when is_binary(value), do: "a string"
  def describe(value) when is_boolean(value), do: "a boolean"
  def describe(nil), do: "nil"
  def describe({:sym, _, _}), do: "a symbol"
  def describe({:bytes, _}), do: "bytes"
  def describe({:tup, _, _}), do: "a tuple"
  def describe({:range, _, _, _}), do: "a range"
  def describe({:obj, id}), do: "a #{Heap.kind(id)}"
  def describe({:def, _, _}), do: "an actor definition"
  def describe({:ref, _, _}), do: "a reference"
  def describe({:secret, _}), do: "a secret"
  def describe(_value), do: "a function"

  # ---------------------------------------------------------------------

  defp numbers!(_op, a, b) when is_number(a) and is_number(b), do: :ok
  defp numbers!(op, a, b), do: type_error(op, "numbers", [a, b])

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

  defp type_error(op, takes, operands) do
    got = Enum.map_join(operands, " and ", &describe(&1))
    raise_error(:type, "`#{op}` takes #{takes}, not #{got}")
  end
end
