# Compares `Glebe.Heap.Tree` built with 16 and with 32 children per node,
# and OTP's `:array`, one operation at a time and outside the heap.
#
#     heavy --budget 10m -- mix run bench/tree.exs
#
# The two widths are lib/glebe/heap/tree.ex compiled twice under other
# names, with its `@bits` line rewritten. Each time is the median over
# the rounds, in ns per operation, or per element for `to_list`, `foldl`
# and `from_list`. `words` is the garbage one `set` leaves, in words
# reclaimed.
#
# `get`, `set` and the updates visit indexes a large prime apart, so a
# large tree is not read in order. `update` is `Tree.update/6` adding 1,
# and `get+set` the same in two walks. `push` and `drop` start from a
# tree of the size given. `drop` takes whole leaves off a tree, and is
# per element; for `:array` it is a resize by one.

source = File.read!(Path.join(__DIR__, "../lib/glebe/heap/tree.ex"))

loops = ~S"""
defmodule LOOPS do
  alias TREE, as: T

  def build(items), do: T.from_list(items)
  def to_list(t, n), do: T.to_list(t, n)
  def foldl(t, n), do: T.foldl(t, n, 0, fn v, acc -> v + acc end)

  def get(_t, _n, _i, 0, acc), do: acc
  def get(t, n, i, k, acc), do: get(t, n, rem(i + 7919, n), k - 1, acc + T.get(t, n, i))

  def set(t, _n, _i, 0), do: t
  def set(t, n, i, k), do: set(T.set(t, n, i, k), n, rem(i + 7919, n), k - 1)

  def update(t, _n, _i, 0), do: t

  def update(t, n, i, k),
    do: update(T.update(t, n, i, 1, &add/2, :stop), n, rem(i + 7919, n), k - 1)

  def get_set(t, _n, _i, 0), do: t

  def get_set(t, n, i, k) do
    case add(T.get(t, n, i), 1) do
      :stop -> t
      new -> get_set(T.set(t, n, i, new), n, rem(i + 7919, n), k - 1)
    end
  end

  defp add(a, b) when is_integer(a) and is_integer(b), do: a + b
  defp add(_, _), do: :stop

  def push(t, _n, 0), do: t
  def push(t, n, k), do: push(T.push(t, n, k), n + 1, k - 1)

  def drop(t, _n, k, acc) when k <= 0, do: {t, acc}

  def drop(t, n, k, acc) do
    leaf = T.last_leaf(t, n)
    rest = n - tuple_size(leaf)
    drop(T.drop_last_leaf(t, n, rest), rest, k - (n - rest), acc + :erlang.element(1, leaf))
  end
end
"""

for bits <- [4, 5] do
  name = "BenchTree#{Bitwise.bsl(1, bits)}"

  source
  |> String.replace("defmodule Glebe.Heap.Tree do", "defmodule #{name} do")
  |> String.replace("@bits 4", "@bits #{bits}")
  |> Code.compile_string()

  loops
  |> String.replace("LOOPS", "#{name}Loops")
  |> String.replace("TREE", name)
  |> Code.compile_string()
end

defmodule ArrayLoops do
  def build(items), do: :array.from_list(items, nil)
  def to_list(t, _n), do: :array.to_list(t)
  def foldl(t, _n), do: :array.foldl(fn _i, v, acc -> v + acc end, 0, t)

  def get(_t, _n, _i, 0, acc), do: acc
  def get(t, n, i, k, acc), do: get(t, n, rem(i + 7919, n), k - 1, acc + :array.get(i, t))

  def set(t, _n, _i, 0), do: t
  def set(t, n, i, k), do: set(:array.set(i, k, t), n, rem(i + 7919, n), k - 1)

  def update(t, n, i, k), do: get_set(t, n, i, k)

  def get_set(t, _n, _i, 0), do: t

  def get_set(t, n, i, k) do
    case add(:array.get(i, t), 1) do
      :stop -> t
      new -> get_set(:array.set(i, new, t), n, rem(i + 7919, n), k - 1)
    end
  end

  defp add(a, b) when is_integer(a) and is_integer(b), do: a + b
  defp add(_, _), do: :stop

  def push(t, _n, 0), do: t
  def push(t, n, k), do: push(:array.set(n, k, t), n + 1, k - 1)

  def drop(t, _n, 0, acc), do: {t, acc}

  def drop(t, n, k, acc),
    do: drop(:array.resize(n - 1, t), n - 1, k - 1, acc + :array.get(n - 1, t))
end

defmodule TreeBench do
  @rounds 9

  # Returns the median time of `fun` in ns, and the words it leaves as
  # garbage, both divided by `per`. Runs `fun` in a process of its own.
  def measure(per, setup, fun) do
    parent = self()

    spawn_link(fn ->
      state = setup.()
      fun.(state)

      times =
        for _ <- 1..@rounds do
          :erlang.garbage_collect()
          {t, _} = :timer.tc(fn -> fun.(state) end)
          t
        end

      :erlang.garbage_collect()
      {_, before, _} = :erlang.statistics(:garbage_collection)
      fun.(state)
      :erlang.garbage_collect()
      {_, later, _} = :erlang.statistics(:garbage_collection)
      time = times |> Enum.sort() |> Enum.at(div(@rounds, 2))
      send(parent, {:measured, time * 1000 / per, (later - before) / per})
    end)

    receive do
      {:measured, ns, words} -> {ns, words}
    end
  end
end

kinds = [{"tree 16", BenchTree16Loops}, {"tree 32", BenchTree32Loops}, {":array", ArrayLoops}]
sizes = [100, 1000, 30_000, 1_000_000]
ops = 200_000

IO.puts(
  Enum.join(
    ~w(size kind get set words update get+set push drop to_list foldl from_list),
    "\t"
  )
)

for n <- sizes, {label, m} <- kinds do
  items = Enum.to_list(1..n)
  tree = fn -> m.build(items) end
  short = min(div(n, 2), 1000)
  repeat = div(ops, short)
  passes = max(div(2_000_000, n), 1)
  times = fn count, fun -> for _ <- 1..count, do: fun.() end

  results = [
    TreeBench.measure(ops, tree, fn t -> m.get(t, n, 0, ops, 0) end),
    TreeBench.measure(ops, tree, fn t -> m.set(t, n, 0, ops) end),
    TreeBench.measure(ops, tree, fn t -> m.update(t, n, 0, ops) end),
    TreeBench.measure(ops, tree, fn t -> m.get_set(t, n, 0, ops) end),
    TreeBench.measure(short * repeat, tree, fn t ->
      times.(repeat, fn -> m.push(t, n, short) end)
    end),
    TreeBench.measure(short * repeat, tree, fn t ->
      times.(repeat, fn -> m.drop(t, n, short, 0) end)
    end),
    TreeBench.measure(n * passes, tree, fn t -> times.(passes, fn -> m.to_list(t, n) end) end),
    TreeBench.measure(n * passes, tree, fn t -> times.(passes, fn -> m.foldl(t, n) end) end),
    TreeBench.measure(n * passes, fn -> items end, fn items ->
      times.(passes, fn -> m.build(items) end)
    end)
  ]

  [get, {set, words} | rest] = results
  cells = [elem(get, 0), set, words | Enum.map(rest, &elem(&1, 0))]

  IO.puts(
    Enum.join([n, label | Enum.map(cells, &:erlang.float_to_binary(&1 * 1.0, decimals: 1))], "\t")
  )
end
