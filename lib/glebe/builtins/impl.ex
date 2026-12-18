defmodule Glebe.Builtins.Impl do
  @moduledoc """
  Runs built-in functions inside a turn.

  Each function charges fuel before it does work that depends on its
  input: for now 1 per element it reads or builds, as a placeholder until
  benchmarks set the prices. The functions that act on other actors
  (`spawn`, `call`, `send` and the rest), `JSON`, `describe`, `bindings`
  and `eval` come in later stages and raise `internal` until then.
  """

  import Glebe.Error, only: [raise_error: 2]
  alias Glebe.{Code, Heap, Ops, Turn}

  @doc """
  Calls the built-in `name` of `module`, or the global function `name`
  when `module` is nil, with `args`. The checker has already checked the
  number of arguments for direct calls.
  """
  def call(nil, name, args), do: global(name, args)
  def call("List", name, args), do: list(name, args)
  def call("Map", name, args), do: map(name, args)
  def call("String", name, args), do: string(name, args)
  def call("Int", "div", [a, b]), do: int_div(a, b)
  def call("Tuple", "len", [t]), do: tuple_size(tuple!(t, "Tuple.len"))

  def call(module, name, _args),
    do: raise_error(:internal, "#{module}.#{name} isn't available yet")

  # ---------------------------------------------------------------------
  # Global functions

  defp global("type", [v]), do: type(v)
  defp global("inspect", [v]), do: Ops.show(v, Turn.heap())
  defp global("string", [v]) when is_binary(v), do: v
  defp global("string", [v]), do: Ops.show(v, Turn.heap())
  defp global("copy", [v]), do: copy(v)
  defp global("min", [a, b]), do: if(Ops.compare(:min, b, a, Turn.heap()) == :lt, do: b, else: a)
  defp global("max", [a, b]), do: if(Ops.compare(:max, b, a, Turn.heap()) == :gt, do: b, else: a)

  defp global("int", [v]) when is_integer(v), do: v
  defp global("int", [v]) when is_float(v), do: trunc(v)

  defp global("int", [v]) when is_binary(v) do
    case Integer.parse(String.trim(v)) do
      {n, ""} -> n
      _ -> raise_error(:type, "#{inspect(v)} isn't an integer")
    end
  end

  defp global("int", [v]), do: type_error("int", "a number or a string", v)

  defp global("float", [v]) when is_number(v), do: v * 1.0

  defp global("float", [v]) when is_binary(v) do
    case Float.parse(String.trim(v)) do
      {n, ""} -> n
      _ -> raise_error(:type, "#{inspect(v)} isn't a number")
    end
  end

  defp global("float", [v]), do: type_error("float", "a number or a string", v)

  defp global(name, _args), do: raise_error(:internal, "#{name} isn't available yet")

  defp type(v) when is_nil(v), do: "nil"
  defp type(v) when is_boolean(v), do: "bool"
  defp type(v) when is_integer(v), do: "int"
  defp type(v) when is_float(v), do: "float"
  defp type(v) when is_binary(v), do: "string"
  defp type({:sym, _}), do: "symbol"
  defp type({:tup, _}), do: "tuple"
  defp type({:range, _, _, _}), do: "range"
  defp type({:obj, id}), do: Atom.to_string(Heap.kind(Turn.heap(), id))
  defp type({:def, _, _}), do: "definition"
  defp type({:ref, _}), do: "reference"
  defp type(_), do: "function"

  # Returns a deep copy of `v`, preserving sharing and cycles inside it.
  defp copy(v) do
    {v, _seen} = copy(v, %{})
    v
  end

  defp copy({:obj, id}, seen) when is_map_key(seen, id), do: {seen[id], seen}

  defp copy({:obj, id}, seen) do
    heap = Turn.heap()

    # Allocate the copy before copying the elements, so a cycle back to
    # this object finds it in `seen`.
    case Heap.kind(heap, id) do
      :list ->
        items = Heap.list_items(heap, id)
        Turn.charge(length(items))
        {:obj, new} = list = Turn.alloc(&Heap.new_list(&1, []))
        {items, seen} = Enum.map_reduce(items, Map.put(seen, id, list), &copy/2)
        replace(new, items)
        {list, seen}

      :map ->
        entries = Heap.map_entries(heap, id)
        Turn.charge(length(entries))
        {:obj, new} = map = Turn.alloc(&Heap.new_map(&1, []))

        seen =
          Enum.reduce(entries, Map.put(seen, id, map), fn {k, v}, seen ->
            {v, seen} = copy(v, seen)
            Turn.put_heap(Heap.map_put(Turn.heap(), new, k, v))
            seen
          end)

        {map, seen}
    end
  end

  defp copy({:tup, elements}, seen) do
    {items, seen} = Enum.map_reduce(Tuple.to_list(elements), seen, &copy/2)
    {{:tup, List.to_tuple(items)}, seen}
  end

  defp copy(v, seen), do: {v, seen}

  # ---------------------------------------------------------------------
  # List

  defp list("push", [l, v]) do
    id = list!(l, "List.push")
    Turn.put_heap(Heap.list_push(Turn.heap(), id, v))
    nil
  end

  defp list("pop", [l]) do
    id = list!(l, "List.pop")
    items = Heap.list_items(Turn.heap(), id)
    if items == [], do: raise_error(:index, "List.pop on an empty list")
    replace(id, Enum.drop(items, -1))
    List.last(items)
  end

  defp list("insert", [l, i, v]) do
    id = list!(l, "List.insert")
    items = Heap.list_items(Turn.heap(), id)
    n = length(items)

    # Inserting at the length appends, so allow one past the last index.
    pos = if i == n, do: n, else: Heap.index!(i, n, "list")
    replace(id, List.insert_at(items, pos, v))
    nil
  end

  defp list("remove_at", [l, i]) do
    id = list!(l, "List.remove_at")
    items = Heap.list_items(Turn.heap(), id)
    pos = Heap.index!(i, length(items), "list")
    {removed, rest} = List.pop_at(items, pos)
    replace(id, rest)
    removed
  end

  defp list("len", [l]), do: Heap.list_size(Turn.heap(), list!(l, "List.len"))
  defp list("is_empty", [l]), do: Heap.list_size(Turn.heap(), list!(l, "List.is_empty")) == 0

  defp list("first", [l]) do
    id = list!(l, "List.first")
    if Heap.list_size(Turn.heap(), id) == 0, do: nil, else: Heap.list_get(Turn.heap(), id, 0)
  end

  defp list("last", [l]) do
    id = list!(l, "List.last")
    if Heap.list_size(Turn.heap(), id) == 0, do: nil, else: Heap.list_get(Turn.heap(), id, -1)
  end

  defp list("contains", [l, v]), do: Enum.any?(items(l, "List.contains"), &equal?(&1, v))

  defp list("index_of", [l, v]),
    do: Enum.find_index(items(l, "List.index_of"), &equal?(&1, v))

  defp list("sort", [l]) do
    items = items(l, "List.sort")
    Turn.charge(sort_cost(items))
    heap = Turn.heap()
    new_list(Enum.sort(items, &(Ops.compare(:sort, &1, &2, heap) != :gt)))
  end

  defp list("sort", [l, key]) do
    items = items(l, "List.sort")
    keyed = Enum.map(items, fn item -> {Code.apply_value(key, [item]), item} end)
    Turn.charge(sort_cost(items))
    heap = Turn.heap()

    keyed
    |> Enum.sort(fn {a, _}, {b, _} -> Ops.compare(:sort, a, b, heap) != :gt end)
    |> Enum.map(&elem(&1, 1))
    |> new_list()
  end

  defp list("reverse", [l]), do: new_list(Enum.reverse(items(l, "List.reverse")))

  defp list("slice", [l, from, to]) do
    items = items(l, "List.slice")
    new_list(slice(items, from, to))
  end

  defp list("concat", [a, b]), do: new_list(items(a, "List.concat") ++ items(b, "List.concat"))

  defp list("join", [l, sep]) do
    items = items(l, "List.join")
    sep = string!(sep, "List.join")

    Enum.map_join(items, sep, fn
      item when is_binary(item) -> item
      item -> type_error("List.join", "a list of strings", item)
    end)
  end

  defp list("map", [l, f]), do: new_list(Enum.map(items(l, "List.map"), &call_value(f, [&1])))

  defp list("filter", [l, f]),
    do: new_list(Enum.filter(items(l, "List.filter"), &truthy?(call_value(f, [&1]))))

  defp list("find", [l, f]), do: Enum.find(items(l, "List.find"), &truthy?(call_value(f, [&1])))
  defp list("any", [l, f]), do: Enum.any?(items(l, "List.any"), &truthy?(call_value(f, [&1])))
  defp list("all", [l, f]), do: Enum.all?(items(l, "List.all"), &truthy?(call_value(f, [&1])))

  defp list("count", [l, f]),
    do: Enum.count(items(l, "List.count"), &truthy?(call_value(f, [&1])))

  defp list("reduce", [l, init, f]),
    do: Enum.reduce(items(l, "List.reduce"), init, fn item, acc -> call_value(f, [acc, item]) end)

  defp list("sum", [l]) do
    heap = Turn.heap()
    Enum.reduce(items(l, "List.sum"), 0, &Ops.binary(:+, &2, &1, heap))
  end

  defp list("enumerate", [l]) do
    items(l, "List.enumerate")
    |> Enum.with_index()
    |> Enum.map(fn {item, i} -> {:tup, {i, item}} end)
    |> new_list()
  end

  defp list(name, _args), do: raise_error(:internal, "List.#{name} isn't available yet")

  # ---------------------------------------------------------------------
  # Map

  defp map("get", [m, k]), do: map("get", [m, k, nil])

  defp map("get", [m, k, default]) do
    case Heap.map_fetch(Turn.heap(), map!(m, "Map.get"), k) do
      {:ok, v} -> v
      :error -> default
    end
  end

  defp map("has", [m, k]), do: Heap.map_fetch(Turn.heap(), map!(m, "Map.has"), k) != :error

  defp map("delete", [m, k]) do
    Turn.put_heap(Heap.map_delete(Turn.heap(), map!(m, "Map.delete"), k))
    nil
  end

  defp map("keys", [m]), do: new_list(Enum.map(entries(m, "Map.keys"), &elem(&1, 0)))
  defp map("values", [m]), do: new_list(Enum.map(entries(m, "Map.values"), &elem(&1, 1)))

  defp map("items", [m]),
    do: new_list(Enum.map(entries(m, "Map.items"), fn {k, v} -> {:tup, {k, v}} end))

  defp map("len", [m]), do: Heap.map_size(Turn.heap(), map!(m, "Map.len"))
  defp map("is_empty", [m]), do: Heap.map_size(Turn.heap(), map!(m, "Map.is_empty")) == 0

  defp map("merge", [a, b]) do
    pairs = entries(a, "Map.merge") ++ entries(b, "Map.merge")
    Turn.alloc(&Heap.new_map(&1, pairs))
  end

  # ---------------------------------------------------------------------
  # String

  defp string("len", [s]), do: String.length(str(s, "String.len"))
  defp string("is_empty", [s]), do: str(s, "String.is_empty") == ""
  defp string("upper", [s]), do: String.upcase(str(s, "String.upper"))
  defp string("lower", [s]), do: String.downcase(str(s, "String.lower"))
  defp string("trim", [s]), do: String.trim(str(s, "String.trim"))

  defp string("split", [s, sep]) do
    s = str(s, "String.split")
    sep = string!(sep, "String.split")
    if sep == "", do: raise_error(:type, "String.split takes a non-empty separator")
    new_list(String.split(s, sep))
  end

  defp string("contains", [s, part]),
    do: String.contains?(str(s, "String.contains"), string!(part, "String.contains"))

  defp string("starts_with", [s, part]),
    do: String.starts_with?(str(s, "String.starts_with"), string!(part, "String.starts_with"))

  defp string("ends_with", [s, part]),
    do: String.ends_with?(str(s, "String.ends_with"), string!(part, "String.ends_with"))

  defp string("replace", [s, from, to]) do
    s = str(s, "String.replace")
    from = string!(from, "String.replace")
    if from == "", do: raise_error(:type, "String.replace takes a non-empty pattern")
    String.replace(s, from, string!(to, "String.replace"))
  end

  defp string("slice", [s, from, to]) do
    chars = String.graphemes(str(s, "String.slice"))
    chars |> slice(from, to) |> Enum.join()
  end

  defp string("repeat", [s, n]) when is_integer(n) and n >= 0 do
    s = string!(s, "String.repeat")
    Turn.charge(byte_size(s) * n)
    String.duplicate(s, n)
  end

  defp string("repeat", [_s, n]), do: type_error("String.repeat", "a count of 0 or more", n)

  defp string("codes", [s]), do: new_list(String.to_charlist(str(s, "String.codes")))

  defp string("from_codes", [l]) do
    items(l, "String.from_codes")
    |> Enum.map(fn
      c when is_integer(c) and c in 0..0x10FFFF and c not in 0xD800..0xDFFF -> c
      c -> type_error("String.from_codes", "a list of code points", c)
    end)
    |> List.to_string()
  end

  # ---------------------------------------------------------------------
  # Int

  defp int_div(a, b) when is_integer(a) and is_integer(b) do
    if b == 0, do: raise_error(:arithmetic, "division by zero")
    Integer.floor_div(a, b)
  end

  defp int_div(a, b) do
    bad = if is_integer(a), do: b, else: a
    type_error("Int.div", "integers", bad)
  end

  # ---------------------------------------------------------------------
  # Helpers

  # Returns the elements from `from` up to but not including `to`, with
  # negative positions counting from the end and both clamped to the
  # sequence, as Python's slices do.
  defp slice(items, from, to) when is_integer(from) and is_integer(to) do
    n = length(items)
    clamp = fn i -> i |> then(&if(&1 < 0, do: &1 + n, else: &1)) |> max(0) |> min(n) end
    a = clamp.(from)
    b = clamp.(to)
    if b > a, do: Enum.slice(items, a, b - a), else: []
  end

  defp slice(_items, from, to) do
    bad = if is_integer(from), do: to, else: from
    type_error("slice", "integer positions", bad)
  end

  defp replace(id, items), do: Turn.put_heap(Heap.list_replace(Turn.heap(), id, items))

  defp call_value(f, args), do: Code.apply_value(f, args)

  defp truthy?(v), do: Ops.truthy?(v, Turn.heap())
  defp equal?(a, b), do: Ops.equal?(a, b, Turn.heap())

  defp new_list(items) do
    Turn.charge(length(items))
    Turn.alloc(&Heap.new_list(&1, items))
  end

  defp items(l, name) do
    items = Heap.list_items(Turn.heap(), list!(l, name))
    Turn.charge(length(items))
    items
  end

  defp entries(m, name) do
    entries = Heap.map_entries(Turn.heap(), map!(m, name))
    Turn.charge(length(entries))
    entries
  end

  defp str(s, name) do
    s = string!(s, name)
    Turn.charge(byte_size(s))
    s
  end

  defp sort_cost([]), do: 1
  defp sort_cost(items), do: (length(items) * :math.log2(length(items) + 1)) |> ceil()

  defp list!({:obj, id} = v, name) do
    if Heap.kind(Turn.heap(), id) == :list, do: id, else: type_error(name, "a list", v)
  end

  defp list!(v, name), do: type_error(name, "a list", v)

  defp map!({:obj, id} = v, name) do
    if Heap.kind(Turn.heap(), id) == :map, do: id, else: type_error(name, "a map", v)
  end

  defp map!(v, name), do: type_error(name, "a map", v)

  defp tuple!({:tup, elements}, _name), do: elements
  defp tuple!(v, name), do: type_error(name, "a tuple", v)

  defp string!(s, _name) when is_binary(s), do: s
  defp string!(v, name), do: type_error(name, "a string", v)

  defp type_error(name, takes, got),
    do: raise_error(:type, "#{name} takes #{takes}, not #{Ops.describe(got, Turn.heap())}")
end
