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

  test "+ joins two strings, and won't mix a string with anything else" do
    assert Ops.binary(:+, "no task ", "7") == {:ok, "no task 7"}

    assert Ops.binary(:+, "n", 1) ==
             {:error, :type, "`+` takes two numbers or two strings, not a string and a number"}

    assert Ops.binary(:-, "a", "b") ==
             {:error, :type, "`-` takes numbers, not a string and a string"}
  end

  test "ordering takes two numbers or two strings, by code point" do
    assert Ops.binary(:<, 1, 1.5) == {:ok, true}
    assert Ops.binary(:<, "B", "a") == {:ok, true}
    assert Ops.binary(:<, "z", "é") == {:ok, true}
    assert Ops.binary(:<, "1", 2) == {:error, :type, "`<` can't order a string and a number"}
  end

  test "tuples order by their first pair of elements that differ" do
    assert Ops.binary(:<, {:tuple, [1, {:sym, "a"}]}, {:tuple, [2, {:sym, "b"}]}) == {:ok, true}
    assert Ops.binary(:<, {:tuple, [{:map, []}, 1]}, {:tuple, [{:map, []}, 2]}) == {:ok, true}
    assert Ops.binary(:<, {:tuple, [1]}, {:tuple, [1, 0]}) == {:ok, true}
    assert Ops.binary(:>=, {:tuple, [1, "b"]}, {:tuple, [1.0, "b"]}) == {:ok, true}

    assert Ops.binary(:<, {:tuple, [1, {:sym, "a"}]}, {:tuple, [1, {:sym, "b"}]}) ==
             {:error, :type, "`<` can't order a symbol and a symbol"}

    assert Ops.binary(:<, {:list, [1]}, {:list, [2]}) ==
             {:error, :type, "`<` can't order a list and a list"}
  end

  test "== compares collections by contents" do
    assert Ops.equal?({:list, [1, {:tuple, [2, "a"]}]}, {:list, [1.0, {:tuple, [2, "a"]}]})
    refute Ops.equal?({:list, [1]}, {:tuple, [1]})
    assert Ops.equal?({:map, [{"a", 1}, {"b", 2}]}, {:map, [{"b", 2.0}, {"a", 1}]})
    refute Ops.equal?({:map, [{"a", 1}]}, {:map, [{"a", 2}]})
    assert Ops.equal?({:fn_ref, "m", "f"}, {:fn_ref, "m", "f"})
    refute Ops.equal?({:fn_ref, "m", "f"}, {:fn_ref, "m", "g"})
  end

  test "false, nil, zero and empty values count as false" do
    for v <- [
          false,
          nil,
          0,
          0.0,
          "",
          {:list, []},
          {:map, []},
          {:tuple, []},
          {:range, 1, 1, false}
        ] do
      refute Ops.truthy?(v), inspect(v)
    end

    for v <- [
          true,
          1,
          -0.5,
          " ",
          {:sym, "a"},
          {:list, [nil]},
          {:range, 1, 1, true},
          {:fn_ref, "m", "f"}
        ] do
      assert Ops.truthy?(v), inspect(v)
    end

    assert Ops.unary(:!, "") == {:ok, true}
  end

  test "&& and || stop at the operand that decides the result" do
    assert Ops.short_circuits?(:&&, nil)
    refute Ops.short_circuits?(:&&, 1)
    assert Ops.short_circuits?(:||, "a")
    refute Ops.short_circuits?(:||, {:list, []})
  end
end
