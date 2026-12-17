defmodule Glebe.Ops do
  @moduledoc """
  Applies Glebe's operators to scalar values. The checker uses it to compute
  constant expressions, and the interpreter uses it at run time, so the two
  always agree.

  A scalar is an integer, a float, a string (a binary), `true`, `false`,
  `nil` or a symbol, `{:sym, name}`.

  Each function returns `{:ok, value}`, or `{:error, kind, message}` where
  `kind` is the error kind the operation raises: `:arithmetic` or `:type`.
  `&&` and `||` are not here, because they don't evaluate their right
  operand when the left one decides the result; `logical/3` applies them
  once both operands are known.
  """

  @doc """
  Applies the binary operator `op` to `a` and `b`.

  Arithmetic takes numbers. An integer and a float give a float, and `/`
  always gives a float. `%` rounds toward negative infinity. Dividing by
  zero, or a float result too large to represent, is an `:arithmetic`
  error. Ordering takes numbers. `==` and `!=` compare numbers by value, so
  `1 == 1.0`, and other scalars exactly.
  """
  def binary(op, a, b) when op in [:+, :-, :*] do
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
    with :ok <- numbers(op, a, b), do: {:ok, apply(Kernel, op, [a, b])}
  end

  @doc """
  Applies the unary operator `op`: `:-` takes a number and `:!` a boolean.
  """
  def unary(:-, a) when is_number(a), do: {:ok, -a}
  def unary(:-, _), do: type_error(:-, "numbers")
  def unary(:!, a) when is_boolean(a), do: {:ok, not a}
  def unary(:!, _), do: type_error(:!, "booleans")

  @doc """
  Applies `&&` or `||` to two booleans.
  """
  def logical(op, a, b) when is_boolean(a) and is_boolean(b),
    do: {:ok, if(op == :&&, do: a and b, else: a or b)}

  def logical(op, _, _), do: type_error(op, "booleans")

  @doc """
  Returns true when `&&` or `||` returns its left operand `a` without
  evaluating its right one.
  """
  def short_circuits?(:&&, false), do: true
  def short_circuits?(:||, true), do: true
  def short_circuits?(_, _), do: false

  defp equal?(a, b) when is_number(a) and is_number(b), do: a == b
  defp equal?(a, b), do: a === b

  defp numbers(_op, a, b) when is_number(a) and is_number(b), do: :ok
  defp numbers(op, _, _), do: type_error(op, "numbers")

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

  defp type_error(op, what), do: {:error, :type, "`#{op}` takes #{what}"}
end
