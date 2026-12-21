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

  describe "a list against an Elixir list" do
    @w Heap.Tree.width()
    @sizes Enum.uniq(
             [0, 1, 31, 32, 33, 34] ++
               for(power <- 1..3, d <- -1..1, do: @w ** power + d) ++
               for(d <- -1..1, do: 2 * @w * @w + d)
           )

    # Checks that the list `id` holds exactly `model`, and that a longer
    # list's object is well formed.
    defp same!(id, model) do
      assert Heap.list_items(id) == model
      assert Heap.list_size(id) == length(model)

      case :erlang.get(id) do
        {:list, items, _} ->
          assert tuple_size(items) <= 32

        {:list, root, count, pushed, size, _} ->
          assert Heap.Tree.valid?(root, count)
          assert count + length(pushed) == size
      end
    end

    defp index(count) do
      case :rand.uniform(5) do
        1 -> 0
        2 -> count - 1
        3 -> -1
        _ -> :rand.uniform(count) - 1
      end
    end

    # Applies one random operation to the list `id` and to `model`, and
    # returns the new model.
    defp step(id, model, n) do
      count = length(model)
      choice = :rand.uniform(12)

      cond do
        count == 0 or choice <= 3 ->
          Heap.list_push(id, n)
          model ++ [n]

        choice <= 5 ->
          assert Heap.list_pop(id) == List.last(model)
          List.delete_at(model, -1)

        choice == 6 ->
          i = index(count)
          Heap.list_set(id, i, {:set, n})
          List.replace_at(model, i, {:set, n})

        choice == 7 ->
          i = Integer.mod(index(count), count)
          assert Heap.try_set(id, i, n)
          refute Heap.try_set(id, count, n)
          List.replace_at(model, i, n)

        choice <= 9 ->
          i = Integer.mod(index(count), count)
          combine = fn old, value -> if is_integer(old), do: old + value, else: :slow end

          case Heap.try_update(id, i, 1000, combine, :slow) do
            :slow ->
              # The element isn't an integer, or was pushed and not yet
              # moved into the tree.
              if is_integer(Enum.at(model, i)), do: Heap.list_get(id, i)
              model

            _ ->
              List.update_at(model, i, &(&1 + 1000))
          end

        choice == 10 ->
          i = index(count)
          assert Heap.list_get(id, i) == Enum.at(model, i)
          at = Integer.mod(i, count)
          assert Heap.try_get(id, at, :none) == Enum.at(model, at)
          assert Heap.try_get(id, count, :none) == :none
          model

        choice == 11 ->
          items = for i <- 0..(:rand.uniform(2 * 40) - 1)//1, do: {:new, n, i}
          Heap.list_replace(id, items)
          items

        true ->
          {packed, _count} = Glebe.Value.pack({:obj, id}, Glebe.Value.max_message())
          {:obj, copy} = Glebe.Value.unpack(packed)
          assert Heap.list_items(copy) == model
          model
      end
    end

    test "random operations, in turns that end or fail, leave the same elements" do
      for start <- @sizes, seed <- 1..3 do
        :rand.seed(:exsss, {seed, start, 11})
        model = Enum.to_list(0..(start - 1)//1)
        {:obj, id} = Heap.new_list(model)
        same!(id, model)

        Enum.reduce(1..25, model, fn turn, model ->
          checkpoint = Heap.begin()

          during =
            Enum.reduce(1..:rand.uniform(12), model, fn n, model ->
              model = step(id, model, turn * 100 + n)
              same!(id, model)
              model
            end)

          if :rand.uniform(3) == 1 do
            Heap.rollback(checkpoint)
            same!(id, model)
            model
          else
            Heap.commit()
            during
          end
        end)
      end
    end

    test "popping a list that was built whole gives its elements, last first" do
      for size <- @sizes, size > 32 do
        model = Enum.to_list(1..size)
        {:obj, id} = Heap.new_list(model)

        Enum.reduce(size..1//-1, model, fn n, model ->
          assert Heap.list_pop(id) == n
          model = List.delete_at(model, -1)
          same!(id, model)
          model
        end)
      end
    end

    test "the elements a pop leaves outside the tree read and set like any others" do
      for size <- @sizes, size > 40, back <- [1, 2, 15, 16, 17, 20] do
        model = Enum.to_list(1..size)
        {:obj, id} = Heap.new_list(model)
        assert Heap.list_pop(id) == size
        model = List.delete_at(model, -1)
        i = size - 1 - back

        assert Heap.list_get(id, i) == Enum.at(model, i)
        assert Heap.try_get(id, i, :none) == Enum.at(model, i)
        same!(id, model)

        Heap.list_set(id, i, :set)
        model = List.replace_at(model, i, :set)
        same!(id, model)

        assert Heap.list_pop(id) == List.last(model)
        model = List.delete_at(model, -1)
        assert Heap.try_set(id, i - 1, :tried)
        model = List.replace_at(model, i - 1, :tried)
        same!(id, model)

        Heap.list_push(id, :pushed)
        model = model ++ [:pushed]
        assert Heap.list_get(id, i) == Enum.at(model, i)
        same!(id, model)
      end
    end

    test "a failed turn that popped puts the elements back" do
      for size <- @sizes, size > 32, pops <- [1, 2, 17, 33, size] do
        {:obj, id} = Heap.new_list(Enum.to_list(1..size))
        before = :erlang.get(id)

        checkpoint = Heap.begin()
        for _ <- 1..pops, do: Heap.list_pop(id)
        if pops < size, do: Heap.list_set(id, -1, :changed)
        Heap.list_push(id, :pushed)
        Heap.rollback(checkpoint)

        assert :erlang.get(id) == before

        # Elements popped in a turn that ends stay popped when the next
        # turn fails.
        Heap.begin()
        Heap.list_pop(id)
        Heap.commit()
        checkpoint = Heap.begin()
        if size > 1, do: Heap.list_pop(id)
        Heap.rollback(checkpoint)
        same!(id, Enum.to_list(1..(size - 1)))
      end
    end

    test "a failed turn puts back every element of a long list" do
      for size <- [33, @w * @w + 1, 3000] do
        model = Enum.to_list(1..size)
        {:obj, id} = Heap.new_list(model)
        before = :erlang.get(id)

        checkpoint = Heap.begin()
        for i <- 0..(size - 1), do: Heap.list_set(id, i, :changed)
        for i <- 1..40, do: Heap.list_push(id, i)
        assert Heap.list_get(id, -1) == 40
        for _ <- 1..(size + 20), do: Heap.list_pop(id)
        assert Heap.list_size(id) == 20
        Heap.rollback(checkpoint)

        assert Heap.list_items(id) == model
        assert :erlang.get(id) == before
      end
    end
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
