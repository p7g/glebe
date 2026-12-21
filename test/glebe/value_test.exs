defmodule Glebe.ValueTest do
  use ExUnit.Case, async: true

  alias Glebe.{Heap, Ops, Value}

  # Returns a copy of `value`, packed and then unpacked after another
  # object was allocated, so the copy's ids differ from the original's.
  defp copy(value) do
    {packed, _count} = Value.pack(value, Value.max_message())
    Heap.new_list([:other])
    Value.unpack(packed)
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

    list = Heap.new_list([first, whole])
    {{_root, {{:list, [cut, kept]}}}, _count} = Value.pack(list, Value.max_message())
    assert cut == first
    assert :binary.referenced_byte_size(cut) == byte_size(cut)
    assert :binary.referenced_byte_size(kept) == byte_size(whole)
  end

  describe "a list of numbers, symbols, booleans and nil" do
    @plain [1, 2.5, Ops.symbol("a"), Ops.symbol("a_longer_symbol"), true, false, nil, 10 ** 30]

    test "packs as the heap keeps it, short or long, and counts each element" do
      short = Heap.new_list(@plain)
      assert {{{:obj, 0}, {{:items, items}}}, count} = Value.pack(short, Value.max_message())
      assert Tuple.to_list(items) == @plain
      assert count == 1 + length(@plain)

      many = List.flatten(List.duplicate(@plain, 10))
      long = Heap.new_list(many)
      assert {{{:obj, 0}, {{:tree, _, 80}}}, count} = Value.pack(long, Value.max_message())
      assert count == 1 + length(many)
    end

    test "arrives with the same elements, and the copy is its own" do
      for items <- [[], @plain, List.flatten(List.duplicate(@plain, 10))] do
        {:obj, id} = list = Heap.new_list(items)
        # Leave elements pushed and popped since the list was built.
        Heap.list_push(id, 7)
        Heap.list_push(id, 8)
        Heap.list_pop(id)
        {:obj, copy_id} = copy(list)

        assert Heap.list_items(copy_id) == items ++ [7]
        Heap.list_set(copy_id, 0, :changed)
        Heap.list_push(copy_id, 9)
        assert Heap.list_items(id) == items ++ [7]
      end
    end

    test "counts the memory that building it counts" do
      counters = fn -> {Heap.allocated(), Heap.stored()} end

      for items <- [@plain, List.flatten(List.duplicate(@plain, 10))] do
        {allocated, stored} = counters.()
        list = Heap.new_list(items)
        {built_allocated, built_stored} = counters.()
        {packed, _count} = Value.pack(list, Value.max_message())
        Value.unpack(packed)
        {unpacked_allocated, unpacked_stored} = counters.()

        assert {unpacked_allocated - built_allocated, unpacked_stored - built_stored} ==
                 {built_allocated - allocated, built_stored - stored}
      end
    end

    test "is erased by a rollback of the turn that unpacked it" do
      {packed, _count} = Value.pack(Heap.new_list(@plain), Value.max_message())
      before = Heap.ids()
      checkpoint = Heap.begin()
      Value.unpack(packed)
      Heap.rollback(checkpoint)
      assert Heap.ids() == before
    end
  end

  test "a list that holds anything else packs element by element" do
    others = [
      "s",
      {:bytes, "b"},
      Ops.tuple([1]),
      Heap.new_list([]),
      {:ref, self(), []},
      {:range, 1, 3, true}
    ]

    for other <- others, items <- [[1, other], List.duplicate(1, 40) ++ [other]] do
      list = Heap.new_list(items)
      {{_root, objects}, _count} = Value.pack(list, Value.max_message())
      assert {:list, packed} = elem(objects, 0)
      assert length(packed) == length(items)
    end
  end

  test "values without lists, maps or boxes pack to themselves" do
    ref = {:ref, self(), []}
    tuple = Ops.tuple([1, Ops.symbol("a"), "s", ref, {:range, 1, 3, true}, nil])
    {packed, count} = Value.pack(tuple, Value.max_message())
    assert packed == {tuple, {}}
    assert count == 7
    assert Value.unpack(packed) == tuple
  end

  test "lists and maps arrive as fresh objects with the same contents" do
    inner = Heap.new_list([1, 2])
    map = Heap.new_map([{"b", inner}, {1.0, Ops.tuple([inner])}])
    map_copy = copy(map)

    assert {:obj, id} = map_copy
    assert map_copy != map
    assert Value.to_elixir(map_copy) == %{"b" => [1, 2], 1.0 => {[1, 2]}}
    # The first-written key and the insertion order survive.
    assert [{"b", _}, {1.0, _}] = Heap.map_entries(id)
  end

  test "objects shared within the value stay shared, and cycles survive" do
    shared = Heap.new_list([])
    outer = Heap.new_list([shared, shared])
    {:obj, outer_id} = outer
    Heap.list_push(outer_id, outer)
    {:obj, id} = copy(outer)

    [a, b, self_ref] = Heap.list_items(id)
    assert a == b
    assert self_ref == {:obj, id}

    # A write through one copy of the shared list shows through the other.
    {:obj, a_id} = a
    Heap.list_push(a_id, 7)
    {:obj, b_id} = b
    assert Heap.list_items(b_id) == [7]
    # The original shared list is unchanged.
    assert Heap.list_items(elem(shared, 1)) == []
  end

  test "a closure's captured box is copied, and the copy is its own" do
    box = Heap.new_box(5)
    list = Heap.new_list([box])
    closure = {:fn, <<0>>, 0, Ops.tuple([box, list])}
    {:fn, _, 0, {:tup, {box_copy, list_copy}, _}} = copy(closure)

    {:obj, box_id} = box_copy
    {:obj, list_id} = list_copy
    assert box_copy != box
    assert Heap.box_get(box_id) == 5
    # The list holds the same box as the closure.
    assert Heap.list_items(list_id) == [box_copy]
  end

  test "counting stops at the message limit, and charges cover the count" do
    max = Value.max_message()
    fits = Heap.new_list(List.duplicate(0, max - 1))
    {:ok, charged} = Agent.start_link(fn -> [] end)
    charge = fn n -> Agent.update(charged, &[n | &1]) end
    {_packed, count} = Value.pack(fits, max, charge)

    assert count == max
    assert Enum.sum(Agent.get(charged, & &1)) == max
    assert Enum.all?(Agent.get(charged, & &1), &(&1 <= 1024))

    too_large = Heap.new_list(List.duplicate(0, max))

    assert glebe_error(fn -> Value.pack(too_large, max) end) ==
             {:error, :bad_value, "a message holds at most #{max} values"}
  end

  test "a charge that throws stops the walk" do
    list = Heap.new_list(List.duplicate(0, 5000))

    assert catch_throw(Value.pack(list, Value.max_message(), fn _ -> throw(:glebe_fuel) end)) ==
             :glebe_fuel
  end

  test "the count covers each value walked, and a tuple's elements each time" do
    tuple = Ops.tuple([1, 2])
    box = Heap.new_box(3)
    map = Heap.new_map([{"a", box}])
    list = Heap.new_list([tuple, tuple, map, map])

    # The list, its 4 items, each tuple's 2 elements, the map's key and
    # value once, and the box's value.
    {_packed, count} = Value.pack(list, Value.max_message())
    assert count == 1 + 4 + 2 * 2 + 2 + 1
  end

  test "unpacking counts the memory that building the value counts" do
    counters = fn -> {Heap.allocated(), Heap.stored()} end
    {allocated, stored} = counters.()

    tuple = Ops.tuple([1, 2])
    box = Heap.new_box(tuple)
    map = Heap.new_map([{"a", box}, {1.0, tuple}, {"b", tuple}])
    list = Heap.new_list([map, tuple, "s"])
    {built_allocated, built_stored} = counters.()

    {packed, _count} = Value.pack(list, Value.max_message())
    Value.unpack(packed)
    {unpacked_allocated, unpacked_stored} = counters.()

    assert {unpacked_allocated - built_allocated, unpacked_stored - built_stored} ==
             {built_allocated - allocated, built_stored - stored}
  end

  test "a rollback erases the objects that unpacking built" do
    inner = Heap.new_list([1])
    map = Heap.new_map([{"a", inner}])
    {packed, _count} = Value.pack(map, Value.max_message())
    before = Heap.ids()

    checkpoint = Heap.begin()
    {:obj, id} = Value.unpack(packed)
    assert length(Heap.ids()) == length(before) + 2
    Heap.rollback(checkpoint)

    assert Heap.ids() == before
    # The next object reuses the first unpacked object's id.
    assert {:obj, ^id} = Heap.new_list([])
  end

  test "unpacking leaves the heap's other objects alone" do
    list = Heap.new_list([1])
    {:obj, other_id} = Heap.new_list([:kept])
    {packed, _} = Value.pack(list, Value.max_message())
    Value.unpack(packed)
    assert Heap.list_items(other_id) == [:kept]
  end

  test "references show and describe as references" do
    ref = {:ref, self(), []}
    assert Ops.show(ref) == "<reference>"
    assert Ops.describe(ref) == "a reference"
    assert Ops.equal?(ref, {:ref, self(), []}, fn _ -> :ok end)
    refute Ops.equal?(ref, {:ref, self(), [make_ref()]}, fn _ -> :ok end)
  end
end
