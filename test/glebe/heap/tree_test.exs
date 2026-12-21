defmodule Glebe.Heap.TreeTest do
  use ExUnit.Case, async: true

  alias Glebe.Heap.Tree

  @w Tree.width()

  # The counts at which a tree's shape changes, and their neighbors.
  @boundaries Enum.uniq(
                [0, 1, 2, 32, 33] ++
                  for(power <- 1..3, d <- -1..1, do: @w ** power + d) ++
                  for(power <- 1..2, d <- -1..1, do: 2 * @w ** power + d)
              )

  defp items(count), do: Enum.to_list(0..(count - 1)//1)

  # Checks that `root` is the tree of exactly `model`.
  defp same!(root, model) do
    count = length(model)
    assert Tree.valid?(root, count)
    assert Tree.to_list(root, count) == model
    # A tree's layout depends only on its elements.
    assert root == Tree.from_list(model)
    root
  end

  test "a tree built from a list holds its elements in order" do
    for count <- @boundaries ++ [@w ** 4 - 1, @w ** 4, @w ** 4 + 1] do
      model = items(count)
      root = Tree.from_list(model)
      assert Tree.valid?(root, count)
      assert Tree.to_list(root, count) == model
      assert Tree.to_list(root, count, [:a, :b]) == model ++ [:a, :b]
      assert Tree.foldl(root, count, [], &[&1 | &2]) == Enum.reverse(model)

      for i <- model, do: assert(Tree.get(root, count, i) == i)
    end
  end

  test "the tree of at most a node's width of elements is one tuple" do
    assert Tree.from_list([]) == {}
    assert Tree.from_list(items(@w)) == List.to_tuple(items(@w))
    assert tuple_size(Tree.from_list(items(@w + 1))) == 2
  end

  test "pushing each element builds the tree that the whole list builds" do
    last = @w ** 3 + @w + 2

    full =
      Enum.reduce(0..(last - 1), {}, fn i, root ->
        root = Tree.push(root, i, i)
        if rem(i, 7) == 0 or (i + 1) in @boundaries, do: same!(root, items(i + 1))
        root
      end)

    same!(full, items(last))
  end

  # Takes the last leaf off the tree of `model` and returns the new root
  # and model.
  defp drop_leaf!(root, model) do
    count = length(model)
    leaf = Tree.last_leaf(root, count)
    rest = count - tuple_size(leaf)
    assert rest == div(count - 1, @w) * @w
    assert Tuple.to_list(leaf) == Enum.drop(model, rest)
    model = Enum.take(model, rest)
    {same!(Tree.drop_last_leaf(root, count, rest), model), model}
  end

  test "the last leaf comes off a tree of any size" do
    last = @w ** 3 + @w + 2

    Enum.reduce(0..(last - 1), {}, fn i, root ->
      root = Tree.push(root, i, i)
      drop_leaf!(root, items(i + 1))
      root
    end)
  end

  test "taking leaf after leaf off empties the tree" do
    model = items(@w ** 3 + @w + 2)
    assert {} == drop_leaves(Tree.from_list(model), model)
  end

  defp drop_leaves(root, []), do: root

  defp drop_leaves(root, model) do
    {root, model} = drop_leaf!(root, model)
    drop_leaves(root, model)
  end

  test "pushing and taking leaves off across four levels keeps the tree well formed" do
    count = @w ** 4 - 2
    model = items(count)

    {root, model} =
      Enum.reduce(1..5, {Tree.from_list(model), model}, fn _, {root, model} ->
        value = {:pushed, length(model)}
        {Tree.push(root, length(model), value), model ++ [value]}
      end)

    same!(root, model)

    Enum.reduce(1..3, {root, model}, fn _, {root, model} -> drop_leaf!(root, model) end)
  end

  # Applies `steps` random operations to the tree and to an Elixir list,
  # and compares the two after each.
  defp run(seed, start, steps) do
    :rand.seed(:exsss, {seed, start, 7})
    model = for i <- items(start), do: {:start, i}

    Enum.reduce(1..steps, {Tree.from_list(model), model}, fn step, {root, model} ->
      count = length(model)
      choice = :rand.uniform(10)

      {root, model} =
        cond do
          count == 0 or choice <= 2 ->
            {Tree.push(root, count, step), model ++ [step]}

          choice <= 4 ->
            drop_leaf!(root, model)

          choice <= 7 ->
            i = index(count)
            {Tree.set(root, count, i, {:set, step}), List.replace_at(model, i, {:set, step})}

          choice <= 9 ->
            i = index(count)
            combine = fn old, value -> [old | value] end
            root = Tree.update(root, count, i, step, combine, :stop)
            {root, List.update_at(model, i, &[&1 | step])}

          true ->
            i = index(count)
            assert Tree.update(root, count, i, step, fn _, _ -> :stop end, :stop) == :stop
            assert Tree.get(root, count, i) == Enum.at(model, i)
            {root, model}
        end

      same!(root, model)
      {root, model}
    end)
  end

  # Returns a random index, often one at either end.
  defp index(count) do
    case :rand.uniform(4) do
      1 -> 0
      2 -> count - 1
      _ -> :rand.uniform(count) - 1
    end
  end

  test "random sets, pushes, dropped leaves and updates match an Elixir list" do
    for start <- @boundaries, seed <- 1..3, do: run(seed, start, 120)
  end

  test "an operation leaves the tree it was given unchanged" do
    count = @w * @w + 3
    root = Tree.from_list(items(count))
    copy = Tree.from_list(items(count))

    Tree.set(root, count, 5, :x)
    Tree.push(root, count, :x)
    Tree.last_leaf(root, count)
    Tree.drop_last_leaf(root, count, count - 3)
    Tree.update(root, count, 5, 1, &+/2, :stop)
    assert root == copy
  end

  describe "valid?" do
    test "takes an element that is a tuple as an element" do
      model = for i <- items(@w * @w + 5), do: {i, {}}
      assert Tree.valid?(Tree.from_list(model), length(model))
    end

    test "refuses a count the tree doesn't have" do
      for count <- @boundaries do
        root = Tree.from_list(items(count))
        refute Tree.valid?(root, count + 1)
        refute Tree.valid?(root, count + @w)
        refute Tree.valid?(root, count * @w + 1)
        if count > 0, do: refute(Tree.valid?(root, count - 1))
      end
    end

    test "refuses a count that isn't an integer in range" do
      refute Tree.valid?({}, -1)
      refute Tree.valid?({}, 0.0)
      refute Tree.valid?({}, nil)
      refute Tree.valid?(Tree.from_list([1]), Tree.max_count() + 1)
    end

    test "refuses a root or a node that isn't a tuple" do
      refute Tree.valid?([], 0)
      refute Tree.valid?([1, 2], 2)
      refute Tree.valid?(%{}, 0)

      count = @w * @w + 5
      root = Tree.from_list(items(count))
      refute Tree.valid?(put_elem(root, 0, :not_a_node), count)
      refute Tree.valid?(put_elem(root, 1, put_elem(elem(root, 1), 0, [1, 2])), count)
    end

    test "refuses a node of the wrong width" do
      count = 2 * @w * @w + 5
      root = Tree.from_list(items(count))
      leaf = fn at -> root |> elem(at) |> elem(0) end
      with_leaf = fn at, leaf -> put_elem(root, at, put_elem(elem(root, at), 0, leaf)) end

      assert Tree.valid?(with_leaf.(0, leaf.(0)), count)
      # A leaf that should be full and is short, or holds one too many.
      refute Tree.valid?(with_leaf.(0, Tuple.delete_at(leaf.(0), 0)), count)
      refute Tree.valid?(with_leaf.(0, Tuple.insert_at(leaf.(0), @w, :extra)), count)
      # Something past the last element, in the last leaf and beside it.
      refute Tree.valid?(with_leaf.(2, Tuple.insert_at(leaf.(2), 5, :extra)), count)
      refute Tree.valid?(put_elem(root, 2, Tuple.insert_at(elem(root, 2), 1, {:extra})), count)
      refute Tree.valid?(Tuple.insert_at(root, 3, {{:extra}}), count)
      # An empty node where the tree ends.
      refute Tree.valid?(Tuple.insert_at(root, 3, {}), count)
      # An inner node that should be full and is short.
      refute Tree.valid?(put_elem(root, 0, Tuple.delete_at(elem(root, 0), 0)), count)
    end

    test "refuses a tree with a level too many or too few" do
      count = @w + 5
      root = Tree.from_list(items(count))
      refute Tree.valid?({root}, count)
      refute Tree.valid?(List.to_tuple(items(count)), count)
      refute Tree.valid?({List.to_tuple(items(@w))}, @w)
    end
  end
end
