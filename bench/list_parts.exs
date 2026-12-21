# Times the parts of one list element read and one write alone, in plain
# Elixir loops, next to the functions of `Glebe.Heap` that compiled code
# calls for them.
#
#     heavy --budget 5m -- mix run bench/list_parts.exs
#
# Each line is the time per pass less the time per pass of an empty loop,
# the median of the rounds, and the garbage per pass in words.

defmodule ListParts.Loop do
  # Defines `name(x, y, i)`, a loop of `unquote(n)` passes that works out `body`
  # with `x`, `y` and the pass number `i`, and keeps the last value.
  defmacro loop(name, x, y, i, do: body) do
    n = 1_000_000

    quote do
      def unquote(name)(x, y), do: unquote(name)(x, y, 0, nil)

      def unquote(name)(unquote(x) = x, unquote(y) = y, unquote(i) = i, _acc)
          when i < unquote(n) do
        _ = x
        _ = y
        unquote(name)(x, y, i + 1, unquote(body))
      end

      def unquote(name)(_x, _y, _i, acc), do: acc
    end
  end
end

# A tree of tuples that holds a list's elements, with a power of two as
# the number of branches, to compare with `:array`, whose trees branch by
# ten. `shift` is the number of index bits below the node's own.
for bits <- [4, 5] do
  defmodule Module.concat(ListParts, "Trie#{bits}") do
    import Bitwise
    @bits bits
    @mask (1 <<< bits) - 1

    def new(items) do
      build(Enum.chunk_every(items, 1 <<< @bits) |> Enum.map(&List.to_tuple/1), 0)
    end

    defp build([root], shift), do: {shift, root}

    defp build(nodes, shift) do
      build(Enum.chunk_every(nodes, 1 <<< @bits) |> Enum.map(&List.to_tuple/1), shift + @bits)
    end

    def get(i, node, 0), do: :erlang.element((i &&& @mask) + 1, node)

    def get(i, node, shift),
      do: get(i, :erlang.element((i >>> shift &&& @mask) + 1, node), shift - @bits)

    def set(i, node, 0, value), do: :erlang.setelement((i &&& @mask) + 1, node, value)

    def set(i, node, shift, value) do
      at = (i >>> shift &&& @mask) + 1
      :erlang.setelement(at, node, set(i, :erlang.element(at, node), shift - @bits, value))
    end

    # Adds `n` to element `i`, which we assume is an integer, on one walk
    # down the tree.
    def add(i, node, 0, n) do
      at = (i &&& @mask) + 1
      :erlang.setelement(at, node, :erlang.element(at, node) + n)
    end

    def add(i, node, shift, n) do
      at = (i >>> shift &&& @mask) + 1
      :erlang.setelement(at, node, add(i, :erlang.element(at, node), shift - @bits, n))
    end
  end
end

defmodule ListParts do
  import ListParts.Loop
  alias Glebe.Heap

  @n 1_000_000
  @stamp :glebe_stamp

  def n, do: @n

  loop(:empty, _, _, i, do: i)

  # The process dictionary.
  loop(:dict_get, id, _, _, do: :erlang.get(id))
  loop(:dict_get_atom, _, _, _, do: :erlang.get(@stamp))
  loop(:dict_put_same, id, object, _, do: :erlang.put(id, object))
  loop(:dict_put_int, id, _, i, do: :erlang.put(id, i))
  loop(:dict_put_tuple, id, {:list, a, p, s}, _, do: :erlang.put(id, {:list, a, p, s}))

  # An :array and a tuple, at element `pos`.
  loop(:array_get, array, pos, _, do: :array.get(pos, array))
  loop(:array_set, array, pos, i, do: :array.set(pos, i, array))
  loop(:array_size, array, _, _, do: :array.size(array))
  loop(:tuple_get, tuple, pos, _, do: :erlang.element(pos + 1, tuple))
  loop(:tuple_set, tuple, pos, i, do: :erlang.setelement(pos + 1, tuple, i))

  # The trees of tuples above.
  loop(:trie4_get, {shift, root}, pos, _, do: ListParts.Trie4.get(pos, root, shift))
  loop(:trie4_set, {shift, root}, pos, i, do: ListParts.Trie4.set(pos, root, shift, i))
  loop(:trie4_add, {shift, root}, pos, _, do: ListParts.Trie4.add(pos, root, shift, 1))

  loop :trie4_get_set, {shift, root}, pos, _ do
    ListParts.Trie4.set(pos, root, shift, ListParts.Trie4.get(pos, root, shift) + 1)
  end

  loop(:trie5_get, {shift, root}, pos, _, do: ListParts.Trie5.get(pos, root, shift))
  loop(:trie5_set, {shift, root}, pos, i, do: ListParts.Trie5.set(pos, root, shift, i))
  loop(:trie5_add, {shift, root}, pos, _, do: ListParts.Trie5.add(pos, root, shift, 1))

  loop :trie5_get_set, {shift, root}, pos, _ do
    ListParts.Trie5.set(pos, root, shift, ListParts.Trie5.get(pos, root, shift) + 1)
  end

  # A list kept as one process dictionary entry per 32 elements: a write
  # reads one entry, copies its tuple and stores it.
  loop :chunk_get, id, pos, _ do
    :erlang.element(Bitwise.band(pos, 31) + 1, :erlang.get(id - Bitwise.bsr(pos, 5)))
  end

  loop :chunk_set, id, pos, i do
    key = id - Bitwise.bsr(pos, 5)
    :erlang.put(key, :erlang.setelement(Bitwise.band(pos, 31) + 1, :erlang.get(key), i))
  end

  # Pushes to a list of its own on each run, so the elements pushed don't
  # stay in the process.
  def push_fresh(_, _) do
    Heap.scratch(fn ->
      {:obj, id} = Heap.new_list([])
      list_push(id, nil)
    end)
  end

  # The checks.
  loop(:index_check, size, pos, _, do: Heap.index!(pos, size, "list"))

  loop :stamp_check, s, _, _ do
    case :erlang.get(@stamp) do
      ^s -> true
      _ -> false
    end
  end

  # A call of a closure with the 13 arguments compiled closures take.
  loop :closure_hop, fun, _, i do
    fun.(i, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12)
  end

  # The read and the write with nothing but what they need: one read of
  # the dictionary, one tree call, one write of the dictionary.
  loop :bare_read, id, pos, _ do
    case :erlang.get(id) do
      {:list, items, _} -> :erlang.element(pos + 1, items)
      {:list, root, count, [], _, _} -> Heap.Tree.get(root, count, pos)
    end
  end

  loop :bare_write, id, pos, i do
    case :erlang.get(id) do
      {:list, items, s} ->
        :erlang.put(id, {:list, :erlang.setelement(pos + 1, items, i), s})

      {:list, root, size, [], size, s} ->
        :erlang.put(id, {:list, Heap.Tree.set(root, size, pos, i), size, [], size, s})
    end
  end

  # What compiled code calls.
  loop(:try_get, id, pos, _, do: Heap.try_get(id, pos, :slow))
  loop(:try_set, id, pos, i, do: Heap.try_set(id, pos, i))
  loop(:heap_get, id, pos, _, do: Heap.get(id, pos, nil))
  loop(:heap_set, id, pos, i, do: Heap.set(id, pos, i, nil))
  loop(:try_list_size, id, _, _, do: Heap.try_list_size(id, :slow))
  loop(:list_push, id, _, i, do: Heap.list_push(id, i))

  loop :try_add, id, pos, _ do
    Heap.try_set(id, pos, Heap.try_get(id, pos, :slow) + 1)
  end
end

rounds = 7
n = ListParts.n()

{_, monitor} =
  :erlang.spawn_opt(
    fn ->
      Glebe.Heap.begin()
      hop = fn v, _, _, _, _, _, _, _, _, _, _, _, _ -> v end

      # {label, function, first argument, second argument}
      cases =
        [
          {"empty loop", :empty, nil, nil},
          {"dictionary get, integer key", :dict_get, -1, nil},
          {"dictionary get, atom key", :dict_get_atom, nil, nil},
          {"dictionary put, same term", :dict_put_same, -1, {:list, 1, [], 2}},
          {"dictionary put, an integer", :dict_put_int, -1, nil},
          {"dictionary put, new 4-tuple", :dict_put_tuple, -1, {:list, 1, [], 2}},
          {"index check", :index_check, 30_000, 15_000},
          {"stamp check", :stamp_check, :erlang.get(:glebe_stamp), nil},
          {"closure call, 13 arguments", :closure_hop, hop, nil}
        ] ++
          Enum.flat_map([4, 10, 32, 64, 100, 1000, 30_000], fn size ->
            items = Enum.to_list(1..size)
            array = :array.from_list(items, nil)
            pos = div(size, 2)

            [
              {":array.get, #{size}", :array_get, array, pos},
              {":array.set, #{size}", :array_set, array, pos},
              {"elem of a tuple, #{size}", :tuple_get, List.to_tuple(items), pos},
              {"setelement of a tuple, #{size}", :tuple_set, List.to_tuple(items), pos}
            ] ++
              if size >= 100 do
                for {name, module} <- [trie4: ListParts.Trie4, trie5: ListParts.Trie5],
                    op <- ~w(get set add get_set) do
                  {"#{name} #{op}, #{size}", :"#{name}_#{op}", module.new(items), pos}
                end
              else
                []
              end
          end) ++
          [{":array.size", :array_size, :array.from_list([1, 2, 3, 4], nil), nil}] ++
          Enum.flat_map([4, 100, 30_000], fn size ->
            {:obj, id} = Glebe.Heap.new_list(Enum.to_list(1..size))
            pos = div(size, 2)

            [
              {"bare read, #{size}", :bare_read, id, pos},
              {"Heap.try_get, #{size}", :try_get, id, pos},
              {"Heap.get, #{size}", :heap_get, id, pos},
              {"bare write, #{size}", :bare_write, id, pos},
              {"Heap.try_set, #{size}", :try_set, id, pos},
              {"Heap.set, #{size}", :heap_set, id, pos},
              {"try_get + 1 then try_set, #{size}", :try_add, id, pos},
              {"Heap.try_list_size, #{size}", :try_list_size, id, nil}
            ]
          end) ++
          [
            {"Heap.list_push", :push_fresh, nil, nil},
            {"32 elements per entry, get", :chunk_get, -100, 15_000},
            {"32 elements per entry, set", :chunk_set, -100, 15_000}
          ]

      for chunk <- 0..div(30_000, 32), do: :erlang.put(-100 - chunk, :erlang.make_tuple(32, 0))

      time = fn fun, x, y ->
        :erlang.garbage_collect()
        {_, before, _} = :erlang.statistics(:garbage_collection)
        {t, _} = :timer.tc(ListParts, fun, [x, y])
        :erlang.garbage_collect()
        {_, later, _} = :erlang.statistics(:garbage_collection)
        {t, later - before}
      end

      for {_, fun, x, y} <- cases, do: apply(ListParts, fun, [x, y])

      results =
        for _ <- 1..rounds do
          for {label, fun, x, y} <- cases, into: %{}, do: {label, time.(fun, x, y)}
        end

      median = fn label ->
        results |> Enum.map(&elem(&1[label], 0)) |> Enum.sort() |> Enum.at(div(rounds, 2))
      end

      empty = median.("empty loop") * 1000 / n
      IO.puts(Enum.join(~w(part ns words), "\t"))

      for {label, _, _, _} <- cases do
        ns = median.(label) * 1000 / n
        ns = if label == "empty loop", do: ns, else: ns - empty
        words = elem(hd(results)[label], 1) / n
        IO.puts(Enum.join([label, Float.round(ns, 1), Float.round(words, 1)], "\t"))
      end
    end,
    [:monitor, min_heap_size: 4_000_000]
  )

receive do
  {:DOWN, ^monitor, _, _, :normal} -> :ok
  {:DOWN, ^monitor, _, _, reason} -> IO.inspect(reason)
end
