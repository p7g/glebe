defmodule Glebe.Heap.Tree do
  import Bitwise

  # A node has 2 ** @bits children.
  @bits 4
  @width 1 <<< @bits
  @mask @width - 1

  # The deepest tree holds 2 ** 48 elements, more than fit in memory.
  @levels div(48, @bits)
  @max_count 1 <<< (@bits * @levels)

  @moduledoc """
  A sequence of values kept as a tree of tuples, for the lists that
  `Glebe.Heap` doesn't keep as one tuple.

  ## Layout

  A tree is a pair of terms, `root` and `count`, which the caller keeps
  side by side. `count` is the number of elements, a non-negative
  integer, and `root` is a node.

  A node is a tuple. A node at level 0 is a leaf, and holds elements. A
  node at level `l > 0` holds nodes of level `l - 1`. The root's level is
  the smallest `l` for which `#{@width} ** (l + 1) >= count`, so a tree of at
  most #{@width} elements is a single leaf, and the empty tree is `{}`.
  Nothing in a node records its level: an element may itself be a tuple,
  so the level of each node is known only from `count`.

  Elements are in index order, left to right. A node of level `l` that
  has a node to its right in the tree is full: it has #{@width} children, and
  so holds `#{@width} ** (l + 1)` elements. The nodes on the right edge hold
  what is left, each at least one child. No node other than the empty
  root has zero children, and nothing is stored past element
  `count - 1`.

  For example, if a node had 4 children and not #{@width}, the elements 0
  to 21 are:

      {{{0, 1, 2, 3}, {4, 5, 6, 7}, {8, 9, 10, 11}, {12, 13, 14, 15}},
       {{16, 17, 18, 19}, {20, 21}}}

  Element `i` of a tree whose root has level `l` is found by reading, at
  each level from `l` down to 0, child `(i >>> (#{@bits} * level)) &&& #{@mask}` of
  the node reached so far.

  The layout depends on nothing but the element values and `count`: two
  trees with the same elements are the same term, however they were
  built.

  ## Trust

  Every function but `valid?/2` assumes `root` and `count` are a tree as
  described, and that an index is an integer from 0 to `count - 1`. Check
  a tree that arrives from outside the node with `valid?/2` first.
  """

  @doc "Returns the number of children of a full node."
  def width, do: @width

  @doc "Returns the largest `count` a tree can have."
  def max_count, do: @max_count

  # Returns @bits times the level of the root of a tree of `count`
  # elements.
  for level <- 0..(@levels - 2) do
    defp top(count) when count <= unquote(1 <<< (@bits * (level + 1))),
      do: unquote(@bits * level)
  end

  defp top(_count), do: unquote(@bits * (@levels - 1))

  @doc "Returns the root of the tree holding `items`, an Elixir list, in order."
  def from_list(items), do: build(nodes(items))

  defp build([root]), do: root
  defp build(nodes), do: build(nodes(nodes))

  # Returns the nodes that hold `items` as their children, in order: full
  # ones, then one with what is left. Returns one empty node for no
  # items.
  full = Macro.generate_arguments(@width, __MODULE__)

  defp nodes([unquote_splicing(full) | rest]) when rest != [],
    do: [{unquote_splicing(full)} | nodes(rest)]

  defp nodes(items), do: [:erlang.list_to_tuple(items)]

  @doc """
  Returns the elements of the tree as an Elixir list, in order, followed
  by the list `tail`.
  """
  def to_list(root, count, tail \\ []), do: to_list_in(root, top(count), tail)

  defp to_list_in({unquote_splicing(full)}, 0, tail), do: [unquote_splicing(full) | tail]
  defp to_list_in(leaf, 0, tail), do: leaf_to_list(leaf, tuple_size(leaf), tail)
  defp to_list_in(node, shift, tail), do: children_to_list(node, tuple_size(node), shift, tail)

  defp leaf_to_list(_leaf, 0, tail), do: tail

  defp leaf_to_list(leaf, at, tail),
    do: leaf_to_list(leaf, at - 1, [:erlang.element(at, leaf) | tail])

  defp children_to_list(_node, 0, _shift, tail), do: tail

  defp children_to_list(node, at, shift, tail) do
    tail = to_list_in(:erlang.element(at, node), shift - @bits, tail)
    children_to_list(node, at - 1, shift, tail)
  end

  @doc """
  Returns `fun.(element, acc)` applied to each element in order, where
  `acc` is the result for the element before, or `acc` for the first.
  """
  def foldl(root, count, acc, fun), do: fold_in(root, top(count), 1, acc, fun)

  defp fold_in(node, _shift, at, acc, _fun) when at > tuple_size(node), do: acc

  defp fold_in(leaf, 0, at, acc, fun),
    do: fold_in(leaf, 0, at + 1, fun.(:erlang.element(at, leaf), acc), fun)

  defp fold_in(node, shift, at, acc, fun) do
    acc = fold_in(:erlang.element(at, node), shift - @bits, 1, acc, fun)
    fold_in(node, shift, at + 1, acc, fun)
  end

  @doc "Returns element `i`."
  def get(root, count, i)

  # Read through the levels with no loop: one clause for each level the
  # root can have, each a nest of `element/2` calls, which are
  # instructions and not function calls.
  for level <- 0..(@levels - 1) do
    read =
      Enum.reduce(level..0//-1, quote(do: var!(root)), fn
        0, node ->
          quote do: :erlang.element((var!(i) &&& unquote(@mask)) + 1, unquote(node))

        at, node ->
          quote do
            :erlang.element(
              (var!(i) >>> unquote(@bits * at) &&& unquote(@mask)) + 1,
              unquote(node)
            )
          end
      end)

    def get(root, count, i) when count <= unquote(1 <<< (@bits * (level + 1))),
      do: unquote(read)
  end

  @doc "Returns the root of the tree with element `i` replaced by `value`."
  def set(root, count, i, value), do: set_in(root, top(count), i, value)

  defp set_in(leaf, 0, i, value), do: :erlang.setelement((i &&& @mask) + 1, leaf, value)

  defp set_in(node, shift, i, value) do
    at = (i >>> shift &&& @mask) + 1
    :erlang.setelement(at, node, set_in(:erlang.element(at, node), shift - @bits, i, value))
  end

  @doc """
  Returns the root of the tree with element `i` replaced by
  `combine.(element, value)`, or `stop` when `combine` returns `stop`.
  Assumes `stop` is not a tuple.
  """
  def update(root, count, i, value, combine, stop),
    do: update_in(root, top(count), i, value, combine, stop)

  defp update_in(leaf, 0, i, value, combine, stop) do
    at = (i &&& @mask) + 1

    case combine.(:erlang.element(at, leaf), value) do
      ^stop -> stop
      new -> :erlang.setelement(at, leaf, new)
    end
  end

  defp update_in(node, shift, i, value, combine, stop) do
    at = (i >>> shift &&& @mask) + 1

    case update_in(:erlang.element(at, node), shift - @bits, i, value, combine, stop) do
      child when is_tuple(child) -> :erlang.setelement(at, node, child)
      stop -> stop
    end
  end

  @doc """
  Returns the root of the tree of `count + 1` elements that ends with
  `value`. Assumes `count` is less than `max_count/0`.
  """
  def push(root, count, value) do
    shift = top(count)

    if count == 1 <<< (shift + @bits) do
      # Every node is full. Put a new root above the old one.
      {root, path(shift, value)}
    else
      push_in(root, shift, count, value)
    end
  end

  defp push_in(leaf, 0, _count, value), do: :erlang.append_element(leaf, value)

  defp push_in(node, shift, count, value) do
    at = (count >>> shift &&& @mask) + 1

    if at <= tuple_size(node) do
      child = push_in(:erlang.element(at, node), shift - @bits, count, value)
      :erlang.setelement(at, node, child)
    else
      :erlang.append_element(node, path(shift - @bits, value))
    end
  end

  # Returns the node at level `shift / @bits` that holds only `value`.
  defp path(0, value), do: {value}
  defp path(shift, value), do: {path(shift - @bits, value)}

  @doc """
  Returns the last leaf: the tuple of the elements from the last index
  that is a multiple of `width/0` to the end. Assumes `count` is at
  least 1.
  """
  def last_leaf(root, count), do: last_leaf_in(root, top(count))

  defp last_leaf_in(leaf, 0), do: leaf

  defp last_leaf_in(node, shift),
    do: last_leaf_in(:erlang.element(tuple_size(node), node), shift - @bits)

  @doc """
  Returns the root of the tree without the elements of `last_leaf/2`,
  which are `count - rest` elements, where `rest` is the number of
  elements that stay. Assumes `count` is at least 1.
  """
  def drop_last_leaf(root, count, rest) do
    case top(count) do
      0 -> {}
      shift -> first(drop_leaf_in(root, shift), shift - top(rest))
    end
  end

  defp drop_leaf_in(node, @bits), do: :erlang.delete_element(tuple_size(node), node)

  defp drop_leaf_in(node, shift) do
    at = tuple_size(node)

    case drop_leaf_in(:erlang.element(at, node), shift - @bits) do
      {} -> :erlang.delete_element(at, node)
      child -> :erlang.setelement(at, node, child)
    end
  end

  # Returns the node `shift / @bits` levels below `node` along its first
  # children. A tree that lost its last leaf may need fewer levels, and
  # then each node above the new root holds one child.
  defp first(node, 0), do: node
  defp first(node, shift), do: first(:erlang.element(1, node), shift - @bits)

  @doc """
  Returns whether `root` and `count` are a tree as the module's doc
  describes: `count` an integer from 0 to `max_count/0`, every node a
  tuple, every node with a node to its right full, the nodes on the
  right edge holding exactly the rest, and so nothing past element
  `count - 1`. Accepts any two terms, and takes time in proportion to
  the number of nodes. Doesn't look at the elements.
  """
  def valid?(root, count) when is_integer(count) and count >= 0 and count <= @max_count,
    do: valid_in?(root, top(count), count)

  def valid?(_root, _count), do: false

  # Returns whether `node` is a node at level `shift / @bits` holding
  # exactly `n` elements.
  defp valid_in?(node, _shift, _n) when not is_tuple(node), do: false
  defp valid_in?(leaf, 0, n), do: tuple_size(leaf) == n

  defp valid_in?(node, shift, n) do
    children = (n + (1 <<< shift) - 1) >>> shift
    tuple_size(node) == children and valid_children?(node, 1, children, shift, n)
  end

  defp valid_children?(node, at, at, shift, n) do
    valid_in?(:erlang.element(at, node), shift - @bits, n - ((at - 1) <<< shift))
  end

  defp valid_children?(node, at, children, shift, n) do
    valid_in?(:erlang.element(at, node), shift - @bits, 1 <<< shift) and
      valid_children?(node, at + 1, children, shift, n)
  end
end
