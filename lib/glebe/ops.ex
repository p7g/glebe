defmodule Glebe.Ops do
  @moduledoc """
  Applies Glebe's operators to values. The checker uses it to compute
  constant expressions, and the interpreter uses it at run time, so the two
  always agree.

  A value is one of:

    * an integer, a float, a string (a binary), `true`, `false` or `nil`;
    * a symbol, `{:sym, name}`;
    * a tuple, list or map, `{:tuple, items}`, `{:list, items}` or
      `{:map, pairs}`, where `pairs` is a list of `{key, value}`;
    * a range, `{:range, from, to, inclusive?}`, with integer ends;
    * any other term, such as a function, which is equal only to itself
      and counts as true.

  Functions that can fail return `{:ok, value}`, or `{:error, kind,
  message}` where `kind` is the error kind the operation raises:
  `:arithmetic` or `:type`. `&&` and `||` are not here, because they return
  one of their operands; `short_circuits?/2` returns which one.
  """

  @doc """
  Applies the binary operator `op` to `a` and `b`.

  Arithmetic takes numbers, and `+` also joins two strings. An integer and
  a float give a float, and `/` always gives a float. `%` rounds toward
  negative infinity. Dividing by zero, or a float result too large to
  represent, is an `:arithmetic` error.

  `==` and `!=` never fail; see `equal?/2`. Ordering takes two numbers, two
  strings or two tuples; see `compare/2`.
  """
  def binary(:+, a, b) when is_binary(a) and is_binary(b), do: {:ok, a <> b}
  def binary(:+, a, b) when is_number(a) and is_number(b), do: arithmetic(fn -> a + b end)
  def binary(:+, a, b), do: type_error(:+, "two numbers or two strings", [a, b])

  def binary(op, a, b) when op in [:-, :*] do
    with :ok <- numbers(op, a, b), do: arithmetic(fn -> apply(Kernel, op, [a, b]) end)
  end

  def binary(:/, a, b) do
    with :ok <- numbers(:/, a, b), :ok <- nonzero(b), do: arithmetic(fn -> a / b end)
  end

  def binary(:%, a, b) do
    with :ok <- numbers(:%, a, b), :ok <- nonzero(b), do: arithmetic(fn -> modulo(a, b) end)
  end

  def binary(:==, a, b), do: {:ok, equal?(a, b)}
  def binary(:!=, a, b), do: {:ok, not equal?(a, b)}

  def binary(op, a, b) when op in [:<, :<=, :>, :>=] do
    case compare(a, b) do
      {:ok, order} -> {:ok, order in orders(op)}
      {:error, x, y} -> {:error, :type, "`#{op}` can't order #{describe(x)} and #{describe(y)}"}
    end
  end

  @doc """
  Applies the unary operator `op`. `:-` takes a number. `:!` takes any
  value and returns whether it counts as false.
  """
  def unary(:-, a) when is_number(a), do: {:ok, -a}
  def unary(:-, a), do: type_error(:-, "a number", [a])
  def unary(:!, a), do: {:ok, not truthy?(a)}

  @doc """
  Returns whether `value` counts as true in a condition. `false`, `nil`,
  zero, the empty string, and empty tuples, lists, maps and ranges count as
  false; everything else counts as true.
  """
  def truthy?(value) when value in [false, nil, ""], do: false
  def truthy?(value) when is_number(value), do: value != 0
  def truthy?({kind, items}) when kind in [:tuple, :list, :map], do: items != []
  def truthy?({:range, from, to, true}), do: from <= to
  def truthy?({:range, from, to, false}), do: from < to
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
  any order, and ranges by their ends. Values of different kinds are never
  equal, and any other term is equal only to itself.
  """
  def equal?(a, b) when is_number(a) and is_number(b), do: a == b

  def equal?({kind, xs}, {kind, ys}) when kind in [:tuple, :list] do
    length(xs) == length(ys) and Enum.all?(Enum.zip(xs, ys), fn {x, y} -> equal?(x, y) end)
  end

  def equal?({:map, xs}, {:map, ys}) do
    # Keys in a map are distinct, so two maps of the same size are equal
    # when every entry of one has an equal entry in the other. This is
    # quadratic, which is fine for the small maps in constants.
    length(xs) == length(ys) and
      Enum.all?(xs, fn {k, v} ->
        Enum.any?(ys, fn {k2, v2} -> equal?(k, k2) and equal?(v, v2) end)
      end)
  end

  def equal?(a, b), do: a === b

  @doc """
  Returns `{:ok, order}` where `order` is `:lt`, `:eq` or `:gt`, or
  `{:error, x, y}` naming the pair of values that can't be ordered.

  Numbers order by value. Strings order by code point. Tuples order by
  their first pair of elements that aren't `==`, and a tuple that matches
  the start of a longer one comes first; only that pair needs to be
  orderable. Nothing else can be ordered.
  """
  def compare(a, b) when is_number(a) and is_number(b), do: {:ok, order(a, b)}

  # Erlang compares binaries byte by byte, and UTF-8 byte order is code
  # point order.
  def compare(a, b) when is_binary(a) and is_binary(b), do: {:ok, order(a, b)}
  def compare({:tuple, xs}, {:tuple, ys}), do: compare_items(xs, ys)
  def compare(a, b), do: {:error, a, b}

  defp compare_items([], []), do: {:ok, :eq}
  defp compare_items([], _), do: {:ok, :lt}
  defp compare_items(_, []), do: {:ok, :gt}

  defp compare_items([x | xs], [y | ys]) do
    if equal?(x, y), do: compare_items(xs, ys), else: compare(x, y)
  end

  defp order(a, b) do
    cond do
      a < b -> :lt
      a > b -> :gt
      true -> :eq
    end
  end

  defp orders(:<), do: [:lt]
  defp orders(:<=), do: [:lt, :eq]
  defp orders(:>), do: [:gt]
  defp orders(:>=), do: [:gt, :eq]

  defp numbers(_op, a, b) when is_number(a) and is_number(b), do: :ok
  defp numbers(op, a, b), do: type_error(op, "numbers", [a, b])

  defp nonzero(b) when b == 0, do: {:error, :arithmetic, "division by zero"}
  defp nonzero(_), do: :ok

  # Floored modulo: the result takes the sign of the divisor.
  defp modulo(a, b) when is_integer(a) and is_integer(b), do: Integer.mod(a, b)

  defp modulo(a, b) do
    r = :math.fmod(a, b)
    if r != 0 and r < 0 != b < 0, do: r + b, else: r
  end

  # The BEAM raises on a float result too large to represent, so a result
  # here is always finite.
  defp arithmetic(fun) do
    {:ok, fun.()}
  rescue
    ArithmeticError -> {:error, :arithmetic, "the result is too large to represent"}
  end

  defp type_error(op, takes, operands) do
    got = operands |> Enum.map(&describe/1) |> Enum.join(" and ")
    {:error, :type, "`#{op}` takes #{takes}, not #{got}"}
  end

  defp describe(value) when is_number(value), do: "a number"
  defp describe(value) when is_binary(value), do: "a string"
  defp describe(value) when is_boolean(value), do: "a boolean"
  defp describe(nil), do: "nil"
  defp describe({:sym, _}), do: "a symbol"
  defp describe({:tuple, _}), do: "a tuple"
  defp describe({:list, _}), do: "a list"
  defp describe({:map, _}), do: "a map"
  defp describe({:range, _, _, _}), do: "a range"
  defp describe(_), do: "a function"
end
