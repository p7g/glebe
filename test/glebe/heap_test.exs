defmodule Glebe.HeapTest do
  use ExUnit.Case, async: true

  alias Glebe.Heap

  defp run(fun) do
    fun.()
  catch
    {:glebe_error, kind, message} -> {:error, kind, message}
  end

  test "lists read, write and grow, and count negative indexes from the end" do
    {:obj, id} = Heap.new_list([:a, :b])
    Heap.list_push(id, :c)
    Heap.list_set(id, -1, :z)
    assert Heap.list_items(id) == [:a, :b, :z]
    assert Heap.list_get(id, -3) == :a

    assert run(fn -> Heap.list_get(id, 3) end) ==
             {:error, :index, "index 3 is out of range for a list of 3 elements"}

    assert run(fn -> Heap.list_get(id, "0") end) ==
             {:error, :type, "a list index must be an integer"}
  end

  test "pushed elements read, pop, set and roll back like any others" do
    {:obj, id} = Heap.new_list([1])
    Enum.each(2..40, &Heap.list_push(id, &1))
    assert Heap.list_items(id) == Enum.to_list(1..40)
    assert 40 == Heap.list_pop(id)
    assert Heap.list_size(id) == 39
    assert Heap.list_get(id, -1) == 39
    Heap.list_push(id, :x)
    Heap.list_set(id, 0, :first)
    assert :x == Heap.list_pop(id)
    assert 39 == Heap.list_pop(id)
    assert Heap.list_items(id) == [:first | Enum.to_list(2..38)]

    # A turn that pushes, reads and fails leaves the list as it was.
    checkpoint = Heap.begin()
    Heap.list_push(id, :a)
    assert Heap.list_get(id, -1) == :a
    Heap.list_push(id, :b)
    Heap.rollback(checkpoint)
    assert Heap.list_items(id) == [:first | Enum.to_list(2..38)]

    # Elements pushed in one turn and read in the next survive that
    # turn's rollback.
    Heap.begin()
    Heap.list_push(id, :kept)
    Heap.commit()
    checkpoint = Heap.begin()
    assert Heap.list_get(id, -1) == :kept
    Heap.list_push(id, :dropped)
    Heap.rollback(checkpoint)
    assert Heap.list_items(id) == [:first | Enum.to_list(2..38)] ++ [:kept]
  end

  test "collect traces pushed elements" do
    inner = Heap.new_list([1])
    {:obj, id} = outer = Heap.new_list([])
    Heap.list_push(id, inner)
    {:obj, inner_id} = inner
    Heap.collect([outer])
    assert inner_id in Heap.ids()
  end

  test "maps keep insertion order and the first-written key" do
    {:obj, id} = Heap.new_map([{1.0, "a"}, {"b", 2}])
    Heap.map_put(id, 1, "c")
    assert Heap.map_entries(id) == [{1.0, "c"}, {"b", 2}]
    assert Heap.map_get(id, 1) == "c"

    Heap.map_delete(id, 1.0)
    Heap.map_put(id, 1, "d")
    assert Heap.map_entries(id) == [{"b", 2}, {1, "d"}]

    assert run(fn -> Heap.map_get(id, "x") end) ==
             {:error, :missing_key, ~s(the map has no key "x")}
  end

  test "whole-number floats match integers as keys, inside tuples too" do
    {:obj, id} = Heap.new_map([{{:tup, {1, 2.0}, 2}, :v}])
    assert Heap.map_fetch(id, {:tup, {1.0, 2}, 2}) == {:ok, :v}
    assert Heap.map_fetch(id, 1.5) == :error
  end

  test "a list or map can't be a key" do
    list = Heap.new_list([])
    {:obj, id} = Heap.new_map([])

    assert run(fn -> Heap.map_put(id, {:tup, {1, list}, 2}, 1) end) ==
             {:error, :bad_key, "a list or map can't be a map key, because it can change"}
  end

  test "collect keeps what the roots reach, through lists, maps, boxes and tuples" do
    garbage = Heap.new_list([1])
    inner = Heap.new_list([2])
    map = Heap.new_map([{"k", {:tup, {inner}, 1}}])
    box = Heap.new_box(map)
    {:obj, box_id} = box

    Heap.collect([{:fn, "v", 0, {:tup, {box}, 1}}])
    assert Heap.ids() == [1, 2, 3]
    refute elem(garbage, 1) in Heap.ids()
    assert Heap.box_get(box_id) == map

    # Three objects, one list element, one map entry and two tuple elements.
    assert Heap.kept() == 7 and Heap.allocated() == 0
  end

  test "collect frees what a later turn dropped, and keeps ids of survivors" do
    {:obj, id} = list = Heap.new_list([])
    child = Heap.new_list([1])
    Heap.list_push(id, child)
    Heap.collect([list])
    assert Heap.ids() == [0, 1]

    Heap.list_pop(id)
    Heap.collect([list])
    assert Heap.ids() == [0]
    assert Heap.list_items(id) == []
  end

  test "collect? waits until allocation outgrows what the last collection traced" do
    big = Heap.new_list(Enum.to_list(1..5000))
    Heap.collect([big])
    assert Heap.kept() == 5001

    # Many small lists don't trigger a trace of the big one until they add
    # up to its size.
    Enum.each(1..2500, fn i -> Heap.new_list([i]) end)
    Heap.new_list([])
    assert Heap.allocated() == 5001
    refute Heap.collect?()
    Heap.new_box(nil)
    assert Heap.collect?()
  end

  test "a small heap waits for a minimum of allocation" do
    Heap.new_list(Enum.to_list(1..1023))
    refute Heap.collect?()
    {:obj, id} = Heap.new_box(nil)
    assert Heap.allocated() == 1025
    assert Heap.collect?()
    assert Heap.box_get(id) == nil
  end

  test "a cyclic structure survives collection" do
    {:obj, id} = list = Heap.new_list([])
    Heap.list_push(id, list)
    Heap.collect([list])
    assert Heap.list_items(id) == [list]
  end
end
