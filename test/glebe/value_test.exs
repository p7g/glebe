defmodule Glebe.ValueTest do
  use ExUnit.Case, async: true

  alias Glebe.{Heap, Ops, Value}

  # Packs `value` from `heap` and unpacks it into a heap that already holds
  # an object, so ids differ between the two heaps.
  defp copy(value, heap) do
    {packed, _count} = Value.pack(value, heap, Value.max_message())
    {_other, target} = Heap.new_list(Heap.new(), [:other])
    {copied, target} = Value.unpack(packed, target)
    {copied, target}
  end

  defp glebe_error(fun) do
    fun.()
  catch
    {:glebe_error, kind, message} -> {:error, kind, message}
  end

  test "a string cut from a larger one packs as a copy of its own bytes" do
    whole = String.duplicate(String.duplicate("line of text ", 10) <> "\n", 1000)
    [first | _] = String.split(whole, "\n")
    assert :binary.referenced_byte_size(first) > byte_size(first)

    {list, heap} = Heap.new_list(Heap.new(), [first, whole])
    {{_root, {{:list, [cut, kept]}}}, _count} = Value.pack(list, heap, Value.max_message())
    assert cut == first
    assert :binary.referenced_byte_size(cut) == byte_size(cut)
    assert :binary.referenced_byte_size(kept) == byte_size(whole)
  end

  test "values without lists, maps or boxes pack to themselves" do
    ref = {:ref, self(), []}
    tuple = Ops.tuple([1, {:sym, "a"}, "s", ref, {:range, 1, 3, true}, nil])
    {packed, count} = Value.pack(tuple, Heap.new(), Value.max_message())
    assert packed == {tuple, {}}
    assert count == 7
    assert {^tuple, %Heap{}} = Value.unpack(packed, Heap.new())
  end

  test "lists and maps arrive as fresh objects with the same contents" do
    heap = Heap.new()
    {inner, heap} = Heap.new_list(heap, [1, 2])
    {map, heap} = Heap.new_map(heap, [{"b", inner}, {1.0, Ops.tuple([inner])}])
    {map_copy, target} = copy(map, heap)

    assert {:obj, id} = map_copy
    assert Value.to_elixir(map_copy, target) == %{"b" => [1, 2], 1.0 => {[1, 2]}}
    # The first-written key and the insertion order survive.
    assert [{"b", _}, {1.0, _}] = Heap.map_entries(target, id)
  end

  test "objects shared within the value stay shared, and cycles survive" do
    heap = Heap.new()
    {shared, heap} = Heap.new_list(heap, [])
    {outer, heap} = Heap.new_list(heap, [shared, shared])
    {:obj, outer_id} = outer
    heap = Heap.list_push(heap, outer_id, outer)
    {{:obj, id}, target} = copy(outer, heap)

    [a, b, self_ref] = Heap.list_items(target, id)
    assert a == b
    assert self_ref == {:obj, id}

    # A write through one copy of the shared list shows through the other.
    {:obj, a_id} = a
    target = Heap.list_push(target, a_id, 7)
    {:obj, b_id} = b
    assert Heap.list_items(target, b_id) == [7]
  end

  test "a closure's captured box is copied, and the copy is its own" do
    heap = Heap.new()
    {box, heap} = Heap.new_box(heap, 5)
    {list, heap} = Heap.new_list(heap, [box])
    closure = {:fn, <<0>>, 0, Ops.tuple([box, list])}
    {{:fn, _, 0, {:tup, {box_copy, list_copy}, _}}, target} = copy(closure, heap)

    {:obj, box_id} = box_copy
    {:obj, list_id} = list_copy
    assert Heap.box_get(target, box_id) == 5
    # The list holds the same box as the closure.
    assert Heap.list_items(target, list_id) == [box_copy]
  end

  test "counting stops at the message limit, and charges cover the count" do
    max = Value.max_message()
    {fits, heap} = Heap.new_list(Heap.new(), List.duplicate(0, max - 1))
    {:ok, charged} = Agent.start_link(fn -> [] end)
    charge = fn n -> Agent.update(charged, &[n | &1]) end
    {_packed, count} = Value.pack(fits, heap, max, charge)

    assert count == max
    assert Enum.sum(Agent.get(charged, & &1)) == max
    assert Enum.all?(Agent.get(charged, & &1), &(&1 <= 1024))

    {too_large, heap} = Heap.new_list(heap, List.duplicate(0, max))

    assert glebe_error(fn -> Value.pack(too_large, heap, max) end) ==
             {:error, :bad_value, "a message holds at most #{max} values"}
  end

  test "a charge that throws stops the walk" do
    {list, heap} = Heap.new_list(Heap.new(), List.duplicate(0, 5000))

    assert catch_throw(
             Value.pack(list, heap, Value.max_message(), fn _ -> throw(:glebe_fuel) end)
           ) == :glebe_fuel
  end

  test "the count covers each value walked, and a tuple's elements each time" do
    heap = Heap.new()
    tuple = Ops.tuple([1, 2])
    {box, heap} = Heap.new_box(heap, 3)
    {map, heap} = Heap.new_map(heap, [{"a", box}])
    {list, heap} = Heap.new_list(heap, [tuple, tuple, map, map])

    # The list, its 4 items, each tuple's 2 elements, the map's key and
    # value once, and the box's value.
    {_packed, count} = Value.pack(list, heap, Value.max_message())
    assert count == 1 + 4 + 2 * 2 + 2 + 1
  end

  test "unpacking counts the memory that building the value counts" do
    tuple = Ops.tuple([1, 2])
    {box, built} = Heap.new_box(Heap.new(), tuple)
    {map, built} = Heap.new_map(built, [{"a", box}, {1.0, tuple}, {"b", tuple}])
    {list, built} = Heap.new_list(built, [map, tuple, "s"])

    {packed, _count} = Value.pack(list, built, Value.max_message())
    {_copy, unpacked} = Value.unpack(packed, Heap.new())
    assert {unpacked.allocated, unpacked.stored} == {built.allocated, built.stored}
  end

  test "a rollback erases the objects that unpacking built" do
    {inner, heap} = Heap.new_list(Heap.new(), [1])
    {map, heap} = Heap.new_map(heap, [{"a", inner}])
    {packed, _count} = Value.pack(map, heap, Value.max_message())
    before = Heap.ids()

    checkpoint = Heap.begin()
    {{:obj, id}, _heap} = Value.unpack(packed, heap)
    assert length(Heap.ids()) == length(before) + 2
    Heap.rollback(checkpoint)

    assert Heap.ids() == before
    # The next object reuses the first unpacked object's id.
    assert {{:obj, ^id}, _heap} = Heap.new_list(heap, [])
  end

  test "unpacking leaves the heap's other objects alone" do
    {list, heap} = Heap.new_list(Heap.new(), [1])
    {other, target} = Heap.new_list(Heap.new(), [:kept])
    {packed, _} = Value.pack(list, heap, Value.max_message())
    {_copy, target} = Value.unpack(packed, target)
    {:obj, other_id} = other
    assert Heap.list_items(target, other_id) == [:kept]
  end

  test "references show and describe as references" do
    ref = {:ref, self(), []}
    assert Ops.show(ref, Heap.new()) == "<reference>"
    assert Ops.describe(ref, Heap.new()) == "a reference"
    assert Ops.equal?(ref, {:ref, self(), []}, Heap.new(), fn _ -> :ok end)
    refute Ops.equal?(ref, {:ref, self(), [make_ref()]}, Heap.new(), fn _ -> :ok end)
  end
end
