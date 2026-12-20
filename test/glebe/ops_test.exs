defmodule Glebe.OpsTest do
  use ExUnit.Case, async: true

  alias Glebe.{Heap, Ops}

  # Returns the result of `fun`, or {:error, kind, message} for a language
  # error it throws.
  defp run(fun) do
    fun.()
  catch
    {:glebe_error, kind, message} -> {:error, kind, message}
  end

  defp op(op, a, b), do: run(fn -> Ops.binary(op, a, b) end)

  defp sym(name), do: Ops.symbol(name)
  defp tup(items), do: Ops.tuple(items)

  test "arithmetic on integers keeps integers, except /" do
    assert op(:+, 2, 3) == 5
    assert op(:*, 10 ** 20, 10 ** 20) == 10 ** 40
    assert op(:/, 7, 2) == 3.5
    assert op(:/, 4, 2) == 2.0
    assert op(:-, 3, 0.5) == 2.5
  end

  test "% rounds toward negative infinity" do
    assert op(:%, -1, 7) == 6
    assert op(:%, 1, -7) == -6
    assert op(:%, 7.5, 2) == 1.5
    assert op(:%, -7.5, 2) == 0.5
  end

  test "dividing by zero and float overflow are arithmetic errors" do
    assert op(:/, 1, 0) == {:error, :arithmetic, "division by zero"}
    assert op(:%, 1, 0.0) == {:error, :arithmetic, "division by zero"}
    assert op(:*, 1.0e308, 10) == {:error, :arithmetic, "the result is too large to represent"}
  end

  test "+ joins two strings, and won't mix a string with anything else" do
    assert op(:+, "no task ", "7") == "no task 7"

    assert op(:+, "n", 1) ==
             {:error, :type,
              "`+` takes two numbers, two strings or two bytes values, not a string and a number"}

    assert op(:-, "a", "b") == {:error, :type, "`-` takes numbers, not a string and a string"}
  end

  test "ordering takes two numbers or two strings, by code point" do
    assert op(:<, 1, 1.5)
    assert op(:<, "B", "a")
    assert op(:<, "z", "é")
    assert op(:<=, 1, 1.0)
    assert op(:<, "1", 2) == {:error, :type, "`<` can't order a string and a number"}
  end

  test "tuples order by their first pair of elements that differ" do
    empty = Heap.new_map([])
    assert op(:<, tup([1, sym("a")]), tup([2, sym("b")]))
    assert op(:<, tup([empty, 1]), tup([empty, 2]))
    assert op(:<, tup([1]), tup([1, 0]))
    assert op(:>=, tup([1, "b"]), tup([1.0, "b"]))

    assert op(:<, tup([1, sym("a")]), tup([1, sym("b")])) ==
             {:error, :type, "`<` can't order a symbol and a symbol"}
  end

  test "lists and maps can't be ordered" do
    a = Heap.new_list([1])
    b = Heap.new_list([2])
    assert op(:<, a, b) == {:error, :type, "`<` can't order a list and a list"}
  end

  test "== compares lists, maps and tuples by contents" do
    inner = Heap.new_map([{"a", 1}])
    a = Heap.new_list([1, tup([2, inner])])
    inner2 = Heap.new_map([{"a", 1.0}])
    b = Heap.new_list([1.0, tup([2, inner2])])
    assert Ops.equal?(a, b)

    m1 = Heap.new_map([{"a", 1}, {"b", 2}])
    m2 = Heap.new_map([{"b", 2}, {"a", 1}])
    m3 = Heap.new_map([{"a", 1}, {"b", 3}])
    assert Ops.equal?(m1, m2)
    refute Ops.equal?(m1, m3)
    refute Ops.equal?(m1, a)
    refute Ops.equal?(tup([1]), 1)
  end

  test "== terminates on lists that contain themselves" do
    a = Heap.new_list([1])
    b = Heap.new_list([1])
    {:obj, ida} = a
    {:obj, idb} = b
    Heap.list_push(ida, a)
    Heap.list_push(idb, b)
    assert Ops.equal?(a, b)
    Heap.list_push(idb, 2)
    refute Ops.equal?(a, b)
    assert Ops.show(a) == "[1, [...]]"
  end

  test "false, nil, zero and empty values count as false" do
    list = Heap.new_list([])
    map = Heap.new_map([])
    full = Heap.new_list([nil])

    for v <- [false, nil, 0, 0.0, "", list, map, tup([]), {:range, 1, 1, false}] do
      refute Ops.truthy?(v), inspect(v)
    end

    for v <- [
          true,
          1,
          -0.5,
          " ",
          sym("a"),
          full,
          {:range, 1, 1, true},
          {:fn, nil, 0, {:tup, {}, 0}}
        ] do
      assert Ops.truthy?(v), inspect(v)
    end

    assert Ops.unary(:!, "") == true
  end

  test "&& and || stop at the operand that decides the result" do
    assert Ops.short_circuits?(:&&, nil)
    refute Ops.short_circuits?(:&&, 1)
    assert Ops.short_circuits?(:||, "a")
    refute Ops.short_circuits?(:||, 0)
  end

  test "show writes values as source" do
    m = Heap.new_map([{"a", tup([1])}, {sym("k"), nil}])
    assert Ops.show(m) == ~s|{"a": (1,), :k: nil}|
    assert Ops.show(1.5) == "1.5"
  end
end
