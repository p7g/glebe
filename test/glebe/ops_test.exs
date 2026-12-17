defmodule Glebe.OpsTest do
  use ExUnit.Case, async: true

  alias Glebe.Ops

  test "arithmetic on integers keeps integers, except /" do
    assert Ops.binary(:+, 2, 3) == {:ok, 5}
    assert Ops.binary(:*, 10 ** 20, 10 ** 20) == {:ok, 10 ** 40}
    assert Ops.binary(:/, 7, 2) == {:ok, 3.5}
    assert Ops.binary(:/, 4, 2) == {:ok, 2.0}
  end

  test "an integer and a float give a float" do
    assert Ops.binary(:-, 3, 0.5) == {:ok, 2.5}
  end

  test "% rounds toward negative infinity" do
    assert Ops.binary(:%, -1, 7) == {:ok, 6}
    assert Ops.binary(:%, 1, -7) == {:ok, -6}
    assert Ops.binary(:%, 7.5, 2) == {:ok, 1.5}
    assert Ops.binary(:%, -7.5, 2) == {:ok, 0.5}
  end

  test "dividing by zero and float overflow are arithmetic errors" do
    assert Ops.binary(:/, 1, 0) == {:error, :arithmetic, "division by zero"}
    assert Ops.binary(:%, 1, 0.0) == {:error, :arithmetic, "division by zero"}

    assert Ops.binary(:*, 1.0e308, 10) ==
             {:error, :arithmetic, "the result is too large to represent"}
  end

  test "== compares numbers by value and other scalars exactly" do
    assert Ops.binary(:==, 1, 1.0) == {:ok, true}
    assert Ops.binary(:==, {:sym, "a"}, {:sym, "a"}) == {:ok, true}
    assert Ops.binary(:==, 1, true) == {:ok, false}
    assert Ops.binary(:!=, "a", "b") == {:ok, true}
  end

  test "ordering takes numbers" do
    assert Ops.binary(:<, 1, 1.5) == {:ok, true}
    assert Ops.binary(:<, "a", "b") == {:error, :type, "`<` takes numbers"}
  end

  test "logical operators take booleans" do
    assert Ops.logical(:&&, true, false) == {:ok, false}
    assert Ops.logical(:||, 1, true) == {:error, :type, "`||` takes booleans"}
    assert Ops.unary(:!, nil) == {:error, :type, "`!` takes booleans"}
    assert Ops.short_circuits?(:&&, false)
    refute Ops.short_circuits?(:||, false)
  end
end
