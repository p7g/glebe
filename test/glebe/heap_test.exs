defmodule Glebe.HeapTest do
  use ExUnit.Case, async: true

  alias Glebe.Heap

  defp run(fun) do
    fun.()
  catch
    {:glebe_error, kind, message} -> {:error, kind, message}
  end

  test "lists read, write and grow, and count negative indexes from the end" do
    {{:obj, id}, heap} = Heap.new_list(Heap.new(), [:a, :b])
    heap = Heap.list_push(heap, id, :c)
    heap = Heap.list_set(heap, id, -1, :z)
    assert Heap.list_items(heap, id) == [:a, :b, :z]
    assert Heap.list_get(heap, id, -3) == :a

    assert run(fn -> Heap.list_get(heap, id, 3) end) ==
             {:error, :index, "index 3 is out of range for a list of 3 elements"}

    assert run(fn -> Heap.list_get(heap, id, "0") end) ==
             {:error, :type, "a list index must be an integer"}
  end

  test "pushed elements read, pop, set and roll back like any others" do
    {{:obj, id}, heap} = Heap.new_list(Heap.new(), [1])
    heap = Enum.reduce(2..40, heap, &Heap.list_push(&2, id, &1))
    assert Heap.list_items(heap, id) == Enum.to_list(1..40)
    assert {40, heap} = Heap.list_pop(heap, id)
    assert Heap.list_size(heap, id) == 39
    assert Heap.list_get(heap, id, -1) == 39
    heap = Heap.list_push(heap, id, :x)
    heap = Heap.list_set(heap, id, 0, :first)
    assert {:x, heap} = Heap.list_pop(heap, id)
    assert {39, heap} = Heap.list_pop(heap, id)
    assert Heap.list_items(heap, id) == [:first | Enum.to_list(2..38)]

    # A turn that pushes, reads and fails leaves the list as it was.
    checkpoint = Heap.begin()
    heap = Heap.list_push(heap, id, :a)
    assert Heap.list_get(heap, id, -1) == :a
    heap = Heap.list_push(heap, id, :b)
    Heap.rollback(checkpoint)
    assert Heap.list_items(heap, id) == [:first | Enum.to_list(2..38)]

    # Elements pushed in one turn and read in the next survive that
    # turn's rollback.
    Heap.begin()
    heap = Heap.list_push(heap, id, :kept)
    Heap.commit()
    checkpoint = Heap.begin()
    assert Heap.list_get(heap, id, -1) == :kept
    heap = Heap.list_push(heap, id, :dropped)
    Heap.rollback(checkpoint)
    assert Heap.list_items(heap, id) == [:first | Enum.to_list(2..38)] ++ [:kept]
  end

  test "collect traces pushed elements" do
    {inner, heap} = Heap.new_list(Heap.new(), [1])
    {{:obj, id} = outer, heap} = Heap.new_list(heap, [])
    heap = Heap.list_push(heap, id, inner)
    {:obj, inner_id} = inner
    Heap.collect(heap, [outer])
    assert inner_id in Heap.ids()
  end

  test "maps keep insertion order and the first-written key" do
    {{:obj, id}, heap} = Heap.new_map(Heap.new(), [{1.0, "a"}, {"b", 2}])
    heap = Heap.map_put(heap, id, 1, "c")
    assert Heap.map_entries(heap, id) == [{1.0, "c"}, {"b", 2}]
    assert Heap.map_get(heap, id, 1) == "c"

    heap = Heap.map_delete(heap, id, 1.0)
    heap = Heap.map_put(heap, id, 1, "d")
    assert Heap.map_entries(heap, id) == [{"b", 2}, {1, "d"}]

    assert run(fn -> Heap.map_get(heap, id, "x") end) ==
             {:error, :missing_key, ~s(the map has no key "x")}
  end

  test "whole-number floats match integers as keys, inside tuples too" do
    {{:obj, id}, heap} = Heap.new_map(Heap.new(), [{{:tup, {1, 2.0}, 2}, :v}])
    assert Heap.map_fetch(heap, id, {:tup, {1.0, 2}, 2}) == {:ok, :v}
    assert Heap.map_fetch(heap, id, 1.5) == :error
  end

  test "a list or map can't be a key" do
    {list, heap} = Heap.new_list(Heap.new(), [])
    {{:obj, id}, heap} = Heap.new_map(heap, [])

    assert run(fn -> Heap.map_put(heap, id, {:tup, {1, list}, 2}, 1) end) ==
             {:error, :bad_key, "a list or map can't be a map key, because it can change"}
  end

  test "collect keeps what the roots reach, through lists, maps, boxes and tuples" do
    heap = Heap.new()
    {garbage, heap} = Heap.new_list(heap, [1])
    {inner, heap} = Heap.new_list(heap, [2])
    {map, heap} = Heap.new_map(heap, [{"k", {:tup, {inner}, 1}}])
    {box, heap} = Heap.new_box(heap, map)
    {:obj, box_id} = box

    heap = Heap.collect(heap, [{:fn, "v", 0, {:tup, {box}, 1}}])
    assert Heap.ids() == [1, 2, 3]
    refute elem(garbage, 1) in Heap.ids()
    assert Heap.box_get(heap, box_id) == map

    # Three objects, one list element, one map entry and two tuple elements.
    assert Heap.kept() == 7 and Heap.allocated() == 0
  end

  test "collect frees what a later turn dropped, and keeps ids of survivors" do
    {{:obj, id} = list, heap} = Heap.new_list(Heap.new(), [])
    {child, heap} = Heap.new_list(heap, [1])
    heap = Heap.list_push(heap, id, child)
    heap = Heap.collect(heap, [list])
    assert Heap.ids() == [0, 1]

    {_, heap} = Heap.list_pop(heap, id)
    heap = Heap.collect(heap, [list])
    assert Heap.ids() == [0]
    assert Heap.list_items(heap, id) == []
  end

  test "collect? waits until allocation outgrows what the last collection traced" do
    {big, heap} = Heap.new_list(Heap.new(), Enum.to_list(1..5000))
    heap = Heap.collect(heap, [big])
    assert Heap.kept() == 5001

    # Many small lists don't trigger a trace of the big one until they add
    # up to its size.
    heap = Enum.reduce(1..2500, heap, fn i, h -> elem(Heap.new_list(h, [i]), 1) end)
    {_, heap} = Heap.new_list(heap, [])
    assert Heap.allocated() == 5001
    refute Heap.collect?(heap)
    {_, heap} = Heap.new_box(heap, nil)
    assert Heap.collect?(heap)
  end

  test "a small heap waits for a minimum of allocation" do
    {_, heap} = Heap.new_list(Heap.new(), Enum.to_list(1..1023))
    refute Heap.collect?(heap)
    {{:obj, id}, heap} = Heap.new_box(heap, nil)
    assert Heap.allocated() == 1025
    assert Heap.collect?(heap)
    assert Heap.box_get(heap, id) == nil
  end

  test "a cyclic structure survives collection" do
    {{:obj, id} = list, heap} = Heap.new_list(Heap.new(), [])
    heap = Heap.list_push(heap, id, list)
    heap = Heap.collect(heap, [list])
    assert Heap.list_items(heap, id) == [list]
  end
end
