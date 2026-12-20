defmodule Glebe.Builtins.Impl do
  @moduledoc """
  Runs built-in functions inside a turn.

  Each function whose work grows with its input charges for that work
  from `Glebe.Cost` before doing it, or, for `inspect` and `string`, as it
  writes each piece of text. `spawn`, `call`, `send` and `exit` run in
  `Glebe.Builtins.Actors`, as do `describe` and `bindings`, and `eval`
  runs in `Glebe.Eval`, `JSON` in `Glebe.Builtins.JSON`, `Bytes` in
  `Glebe.Builtins.Bytes` and `URL` in `Glebe.Builtins.URL`.
  """

  @effects Glebe.Builtins.effects()

  import Glebe.Error, only: [raise_error: 2]
  alias Glebe.{Code, Cost, Heap, Ops, Turn}
  alias Glebe.Builtins.Actors

  @doc """
  Calls the built-in `name` of `module`, or the global function `name`
  when `module` is nil, with `args`. The checker has already checked the
  number of arguments for direct calls.
  """
  def call(nil, name, args) when name in @effects do
    # The checker refuses these in a migration's own body. Refuse them here
    # too, for the functions and lambdas a migration calls.
    if Glebe.Actor.migrating?(),
      do:
        raise_error(
          :upgrade_failed,
          "a migration can't use #{name}, even through a function it calls"
        )

    global(name, args)
  end

  def call(nil, name, args), do: global(name, args)
  def call("List", name, args), do: list(name, args)
  def call("Map", name, args), do: map(name, args)
  def call("String", name, args), do: string(name, args)
  def call("Int", "div", [a, b]), do: int_div(a, b)
  def call("Int", name, [a, b]), do: int_bits(name, a, b)
  def call("Bytes", name, args), do: Glebe.Builtins.Bytes.call(name, args)
  def call("URL", name, args), do: Glebe.Builtins.URL.call(name, args)
  def call("Tuple", "len", [t]), do: tuple_size(tuple!(t, "Tuple.len"))
  def call("JSON", "encode", [v]), do: Glebe.Builtins.JSON.encode(v)
  def call("JSON", "decode", [text]), do: Glebe.Builtins.JSON.decode(text)

  def call(module, name, _args),
    do: raise_error(:internal, "#{module}.#{name} isn't available yet")

  # The built-ins that loops call most, with functions that skip `call/3`
  # and the generic code behind it. The other built-ins get a function
  # generated below that calls `call/3`.
  @fast %{
    {"List", "push", 2} => :list_push,
    {"List", "len", 1} => :list_len,
    {"List", "pop", 1} => :list_pop,
    {"Map", "get", 2} => :map_get,
    {"Map", "get", 3} => :map_get,
    {"Map", "has", 2} => :map_has,
    {"String", "len", 1} => :string_len,
    {"String", "byte_len", 1} => :string_byte_len,
    {"Int", "div", 2} => :int_div,
    {"Int", "and", 2} => :int_and,
    {"Int", "or", 2} => :int_or,
    {"Int", "xor", 2} => :int_xor,
    {"Int", "shl", 2} => :int_shl,
    {"Int", "shr", 2} => :int_shr,
    {"Tuple", "len", 1} => :tuple_len,
    {"Bytes", "len", 1} => :bytes_len,
    {"Bytes", "at", 2} => :bytes_at,
    {"Bytes", "slice", 3} => :bytes_slice
  }

  @direct Map.new(Glebe.Builtins.all(), fn {module, name, _arity} = key ->
            {key, Map.get(@fast, key, :"direct #{if module, do: module <> "."}#{name}")}
          end)

  @doc """
  Returns a function of `arity` arguments that runs the built-in `name`
  of `module` as `call/3` does, or nil when the built-in doesn't take
  `arity` arguments. `Glebe.Compile` calls the function directly, which
  saves building the argument list and finding the built-in by name on
  each call.
  """
  def direct(module, name, arity) do
    case Map.fetch(@direct, {module, name, arity}) do
      {:ok, function} -> Function.capture(__MODULE__, function, arity)
      :error -> nil
    end
  end

  # Generate a function for each built-in without one in `@fast`.
  for {{module, name, arity}, function} <- @direct,
      not Map.has_key?(@fast, {module, name, arity}) do
    args = Macro.generate_arguments(arity, __MODULE__)

    @doc false
    def unquote(function)(unquote_splicing(args)),
      do: call(unquote(module), unquote(name), unquote(args))
  end

  @doc false
  def list_push({:obj, id} = l, v) do
    heap = Turn.heap()
    if Heap.kind(heap, id) != :list, do: type_error("List.push", "a list", l)
    Turn.put_heap(Heap.list_push(heap, id, v))
    nil
  end

  def list_push(l, _v), do: type_error("List.push", "a list", l)

  @doc false
  def list_len(l), do: Heap.list_size(Turn.heap(), list!(l, "List.len"))

  @doc false
  def list_pop(l), do: list("pop", [l])

  @doc false
  def map_get(m, k), do: map_get(m, k, nil)

  @doc false
  def map_get(m, k, default) do
    case Heap.map_fetch(Turn.heap(), map!(m, "Map.get"), k, &Cost.charge_key/1) do
      {:ok, v} -> v
      :error -> default
    end
  end

  @doc false
  def map_has(m, k),
    do: Heap.map_fetch(Turn.heap(), map!(m, "Map.has"), k, &Cost.charge_key/1) != :error

  @doc false
  def string_len(s), do: String.length(str(s, "String.len"))

  @doc false
  def string_byte_len(s), do: byte_size(string!(s, "String.byte_len"))

  @doc false
  def tuple_len(t), do: tuple_size(tuple!(t, "Tuple.len"))

  @doc false
  def int_and(a, b), do: int_bits("and", a, b)

  @doc false
  def int_or(a, b), do: int_bits("or", a, b)

  @doc false
  def int_xor(a, b) when is_integer(a) and is_integer(b), do: Bitwise.bxor(a, b)
  def int_xor(a, b), do: int_bits("xor", a, b)

  @doc false
  def int_shl(a, b), do: int_bits("shl", a, b)

  @doc false
  def int_shr(a, b), do: int_bits("shr", a, b)

  @doc false
  def bytes_len(b), do: Glebe.Builtins.Bytes.len(b)

  @doc false
  def bytes_at(b, i), do: Glebe.Builtins.Bytes.at(b, i)

  @doc false
  def bytes_slice(b, from, to), do: Glebe.Builtins.Bytes.slice(b, from, to)

  # ---------------------------------------------------------------------
  # Global functions

  # 2^1024 has 309 decimal digits.
  @max_digits 309

  defp too_large,
    do: raise_error(:arithmetic, "int's result is larger than #{Ops.int_bits()} bits")

  defp global("spawn", [d]), do: Actors.spawn(d)
  defp global("spawn", [d, limits]), do: Actors.spawn(d, limits)
  defp global("call", [ref, msg]), do: Actors.call(ref, msg)
  defp global("call", [ref, msg, seconds]), do: Actors.call(ref, msg, seconds)
  defp global("monitor", [ref, msg]), do: Actors.monitor(ref, msg)
  defp global("revocable", [ref]), do: Actors.revocable(ref)
  defp global("narrow", [ref, names]), do: Actors.narrow(ref, names)
  defp global("send", [ref, msg, on_error]), do: Actors.send(ref, msg, on_error)
  defp global("exit", []), do: Actors.exit()
  defp global("describe", [v]), do: Actors.describe(v)

  defp global("docs", [path]) when is_binary(path) do
    case Glebe.Docs.docs(path) do
      nil ->
        nil

      text ->
        Cost.charge("docs", byte_size(text))
        text
    end
  end

  defp global("docs", [other]),
    do: raise_error(:type, "docs takes a module path, a string, not #{Ops.describe(other, Turn.heap())}")
  defp global("eval", [source, bindings]), do: Glebe.Eval.run(source, bindings)
  defp global("bindings", [pairs]), do: Actors.bindings(pairs)

  # The checker rewrites each direct call of `bindings` to pass the locals
  # in scope, so only a call through a variable gets here.
  defp global("bindings", []),
    do: raise_error(:type, "bindings must be called by name, not through a variable")

  defp global("type", [v]), do: type(v)
  defp global("inspect", [v]), do: Ops.show(v, Turn.heap(), charge: &Cost.charge("inspect", &1))
  defp global("string", [v]) when is_binary(v), do: v
  defp global("string", [v]), do: Ops.show(v, Turn.heap(), charge: &Cost.charge("string", &1))
  defp global("copy", [v]), do: copy(v)
  defp global("min", [a, b]), do: if(compare(:min, b, a) == :lt, do: b, else: a)
  defp global("max", [a, b]), do: if(compare(:max, b, a) == :gt, do: b, else: a)

  defp global("int", [v]) when is_integer(v), do: v
  defp global("int", [v]) when is_float(v), do: trunc(v)

  defp global("int", [v]) when is_binary(v) do
    Cost.charge("int", byte_size(v))
    v = String.trim(v)

    # Parsing takes more than linear time in the number of digits, so
    # refuse a string too long to fit in an integer before parsing it.
    digits = v |> String.trim_leading("-") |> String.trim_leading("+") |> String.trim_leading("0")

    if byte_size(digits) > @max_digits and String.match?(digits, ~r/\A[0-9]+\z/),
      do: too_large()

    case Integer.parse(v) do
      {n, ""} -> if Ops.int_fits?(n), do: n, else: too_large()
      _ -> raise_error(:type, "#{Ops.show(v, Turn.heap(), limit: 200)} isn't an integer")
    end
  end

  defp global("int", [v]), do: type_error("int", "a number or a string", v)

  defp global("float", [v]) when is_float(v), do: v

  defp global("float", [v]) when is_integer(v) do
    v * 1.0
  rescue
    # An integer of 2^1024 or more has no float.
    ArithmeticError ->
      raise_error(:arithmetic, "#{Ops.show(v, Turn.heap(), limit: 200)} is too large for a float")
  end

  defp global("float", [v]) when is_binary(v) do
    Cost.charge("float", byte_size(v))

    case Float.parse(String.trim(v)) do
      {n, ""} -> n
      _ -> raise_error(:type, "#{Ops.show(v, Turn.heap(), limit: 200)} isn't a number")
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
  defp type({:tup, _, _}), do: "tuple"
  defp type({:bytes, _}), do: "bytes"
  defp type({:range, _, _, _}), do: "range"
  defp type({:obj, id}), do: Atom.to_string(Heap.kind(Turn.heap(), id))
  defp type({:def, _, _}), do: "definition"
  defp type({:ref, _, _}), do: "reference"
  defp type({:secret, _}), do: "secret"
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
        Cost.charge("copy", length(items))
        {:obj, new} = list = Turn.alloc(&Heap.new_list(&1, []))
        {items, seen} = Enum.map_reduce(items, Map.put(seen, id, list), &copy/2)
        replace(new, items)
        {list, seen}

      :map ->
        entries = Heap.map_entries(heap, id)
        Cost.charge("copy", length(entries))
        {:obj, new} = map = Turn.alloc(&Heap.new_map(&1, []))

        seen =
          Enum.reduce(entries, Map.put(seen, id, map), fn {k, v}, seen ->
            {v, seen} = copy(v, seen)
            Turn.put_heap(Heap.map_put(Turn.heap(), new, k, v, &Cost.charge_key/1))
            seen
          end)

        {map, seen}
    end
  end

  defp copy({:tup, elements, size}, seen) do
    Cost.charge("copy", tuple_size(elements))
    {items, seen} = Enum.map_reduce(Tuple.to_list(elements), seen, &copy/2)
    {{:tup, List.to_tuple(items), size}, seen}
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
    if Heap.list_size(Turn.heap(), id) == 0, do: raise_error(:index, "List.pop on an empty list")
    {last, heap} = Heap.list_pop(Turn.heap(), id)
    Turn.put_heap(heap)
    last
  end

  defp list("insert", [l, i, v]) do
    id = list!(l, "List.insert")
    items = Heap.list_items(Turn.heap(), id)
    Cost.charge("List.insert", length(items))
    n = length(items)

    # Inserting at the length appends, so allow one past the last index.
    pos = if i == n, do: n, else: Heap.index!(i, n, "list")
    replace(id, List.insert_at(items, pos, v))
    nil
  end

  defp list("remove_at", [l, i]) do
    id = list!(l, "List.remove_at")
    items = Heap.list_items(Turn.heap(), id)
    Cost.charge("List.remove_at", length(items))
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

  defp list("contains", [l, v]), do: Enum.any?(charged_items(l, "List.contains"), &equal?(&1, v))

  defp list("index_of", [l, v]),
    do: Enum.find_index(charged_items(l, "List.index_of"), &equal?(&1, v))

  defp list("sort", [l]) do
    items = items(l, "List.sort")
    Cost.charge("List.sort", comparisons(items))
    heap = Turn.heap()
    charge = &Cost.charge_compare/1
    new_list(Enum.sort(items, fn a, b -> Ops.compare(:sort, a, b, heap, charge) != :gt end))
  end

  defp list("sort", [l, key]) do
    items = items(l, "List.sort")
    Cost.charge("List.sort", comparisons(items))
    key = Code.callable(key, 1)
    keyed = Enum.map(items, fn item -> {key.([item]), item} end)
    heap = Turn.heap()
    charge = &Cost.charge_compare/1

    keyed
    |> Enum.sort(fn {a, _}, {b, _} -> Ops.compare(:sort, a, b, heap, charge) != :gt end)
    |> Enum.map(&elem(&1, 1))
    |> new_list()
  end

  defp list("reverse", [l]), do: new_list(Enum.reverse(charged_items(l, "List.reverse")))

  defp list("slice", [l, from, to]) do
    items = charged_items(l, "List.slice")
    new_list(slice(items, from, to, "List.slice"))
  end

  defp list("from", [{:tup, elements, _}]) do
    items = Tuple.to_list(elements)
    Cost.charge("List.from", length(items))
    new_list(items)
  end

  defp list("from", [{:range, from, to, inclusive?}]) do
    last = if inclusive?, do: to, else: to - 1
    # Charge before building, so a long range runs out of fuel instead of
    # memory.
    Cost.charge("List.from", max(last - from + 1, 0))
    new_list(if last < from, do: [], else: Enum.to_list(from..last))
  end

  defp list("from", [l]), do: new_list(charged_items(l, "List.from"))

  defp list("concat", [a, b]) do
    a = items(a, "List.concat")
    b = items(b, "List.concat")
    Cost.charge("List.concat", length(a) + length(b))
    new_list(a ++ b)
  end

  defp list("join", [l, sep]) do
    items = items(l, "List.join")
    sep = string!(sep, "List.join")

    # Charge for the string built, which can be far larger than the list
    # when its strings are long.
    size =
      Enum.reduce(items, 0, fn
        item, size when is_binary(item) -> size + byte_size(item)
        item, _size -> type_error("List.join", "a list of strings", item)
      end)

    Cost.charge("List.join", size + byte_size(sep) * max(length(items) - 1, 0))
    Enum.join(items, sep)
  end

  defp list("map", [l, f]) do
    items = charged_items(l, "List.map")
    f = Code.callable(f, 1)
    new_list(Enum.map(items, &f.([&1])))
  end

  defp list("filter", [l, f]) do
    items = charged_items(l, "List.filter")
    f = Code.callable(f, 1)
    new_list(Enum.filter(items, &truthy?(f.([&1]))))
  end

  defp list("find", [l, f]) do
    items = charged_items(l, "List.find")
    f = Code.callable(f, 1)
    Enum.find(items, &truthy?(f.([&1])))
  end

  defp list("any", [l, f]) do
    items = charged_items(l, "List.any")
    f = Code.callable(f, 1)
    Enum.any?(items, &truthy?(f.([&1])))
  end

  defp list("all", [l, f]) do
    items = charged_items(l, "List.all")
    f = Code.callable(f, 1)
    Enum.all?(items, &truthy?(f.([&1])))
  end

  defp list("count", [l, f]) do
    items = charged_items(l, "List.count")
    f = Code.callable(f, 1)
    Enum.count(items, &truthy?(f.([&1])))
  end

  defp list("reduce", [l, init, f]) do
    items = charged_items(l, "List.reduce")
    f = Code.callable(f, 2)
    Enum.reduce(items, init, fn item, acc -> f.([acc, item]) end)
  end

  defp list("sum", [l]) do
    heap = Turn.heap()
    Enum.reduce(charged_items(l, "List.sum"), 0, &Ops.binary(:+, &2, &1, heap))
  end

  defp list("enumerate", [l]) do
    charged_items(l, "List.enumerate")
    |> Enum.with_index()
    |> Enum.map(fn {item, i} -> Ops.tuple_of({i, item}) end)
    |> new_list()
  end

  defp list(name, _args), do: raise_error(:internal, "List.#{name} isn't available yet")

  # ---------------------------------------------------------------------
  # Map

  defp map("get", [m, k]), do: map("get", [m, k, nil])

  defp map("get", [m, k, default]) do
    case Heap.map_fetch(Turn.heap(), map!(m, "Map.get"), k, &Cost.charge_key/1) do
      {:ok, v} -> v
      :error -> default
    end
  end

  defp map("has", [m, k]),
    do: Heap.map_fetch(Turn.heap(), map!(m, "Map.has"), k, &Cost.charge_key/1) != :error

  defp map("delete", [m, k]) do
    Turn.put_heap(Heap.map_delete(Turn.heap(), map!(m, "Map.delete"), k, &Cost.charge_key/1))
    nil
  end

  defp map("keys", [m]), do: new_list(Enum.map(entries(m, "Map.keys"), &elem(&1, 0)))
  defp map("values", [m]), do: new_list(Enum.map(entries(m, "Map.values"), &elem(&1, 1)))

  defp map("items", [m]),
    do: new_list(Enum.map(entries(m, "Map.items"), fn {k, v} -> Ops.tuple_of({k, v}) end))

  defp map("len", [m]), do: Heap.map_size(Turn.heap(), map!(m, "Map.len"))
  defp map("is_empty", [m]), do: Heap.map_size(Turn.heap(), map!(m, "Map.is_empty")) == 0

  defp map("merge", [a, b]) do
    pairs = entries(a, "Map.merge") ++ entries(b, "Map.merge")
    Turn.alloc(fn heap -> Heap.new_map(heap, pairs, &Cost.charge_key/1) end)
  end

  defp map("from_items", [items]) do
    items =
      case items do
        {:tup, elements, _} -> Tuple.to_list(elements)
        l -> items(l, "Map.from_items")
      end

    Cost.charge("Map.from_items", length(items))

    pairs =
      Enum.map(items, fn
        {:tup, {k, v}, _size} -> {k, v}
        _ -> raise_error(:type, "Map.from_items takes a list or tuple of (key, value) pairs")
      end)

    Turn.alloc(fn heap -> Heap.new_map(heap, pairs, &Cost.charge_key/1) end)
  end

  # ---------------------------------------------------------------------
  # String

  defp string("len", [s]), do: String.length(str(s, "String.len"))
  defp string("byte_len", [s]), do: byte_size(string!(s, "String.byte_len"))
  defp string("is_empty", [s]), do: string!(s, "String.is_empty") == ""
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
    s = string!(s, "String.replace")
    from = string!(from, "String.replace")
    to = string!(to, "String.replace")
    if from == "", do: raise_error(:type, "String.replace takes a non-empty pattern")

    # Charge for the larger of the string read and the string built, which
    # grows with each match when `to` is longer than `from`.
    matches = length(:binary.matches(s, from))
    built = byte_size(s) + matches * (byte_size(to) - byte_size(from))
    Cost.charge("String.replace", max(byte_size(s), built))
    String.replace(s, from, to)
  end

  defp string("slice", [s, from, to]) when is_integer(from) and is_integer(to) do
    s = string!(s, "String.slice")

    # Count the characters only when a position counts from the end.
    {from, to} =
      if from < 0 or to < 0 do
        Cost.charge("String.len", byte_size(s))
        n = String.length(s)
        {if(from < 0, do: max(from + n, 0), else: from), if(to < 0, do: to + n, else: to)}
      else
        {from, to}
      end

    if to > from, do: slice_string(s, from, to), else: ""
  end

  defp string("slice", [s, from, to]) do
    string!(s, "String.slice")
    slice([], from, to, "String.slice")
  end

  defp string("repeat", [s, n]) when is_integer(n) and n >= 0 do
    s = string!(s, "String.repeat")
    Cost.charge("String.repeat", byte_size(s) * n)
    String.duplicate(s, n)
  end

  defp string("repeat", [_s, n]), do: type_error("String.repeat", "a count of 0 or more", n)

  defp string("codes", [s]), do: new_list(String.to_charlist(str(s, "String.codes")))

  defp string("from_codes", [l]) do
    charged_items(l, "String.from_codes")
    |> Enum.map(fn
      c when is_integer(c) and c in 0..0x10FFFF and c not in 0xD800..0xDFFF -> c
      c -> type_error("String.from_codes", "a list of code points", c)
    end)
    |> List.to_string()
  end

  # Returns characters `from` up to `to` of `s`, with 0 <= from < to.
  defp slice_string(s, from, to) do
    # Walk the characters from the start only as far as `to`, so the work
    # grows with `to` and not with the length of `s`. A character takes at
    # least one byte, so charge for `to` bytes before the walk and for the
    # rest of the bytes walked after it.
    first = min(to, byte_size(s))
    Cost.charge("String.slice", first)
    {rest, start} = skip(s, from, 0)
    {_rest, size} = skip(rest, to - from, 0)
    Cost.charge("String.slice", start + size - first)
    binary_part(s, start, size)
  end

  # Returns `s` without its first `n` characters, and the number of bytes
  # they took, added to `bytes`.
  defp skip(s, 0, bytes), do: {s, bytes}

  # A byte below 128 followed by another is a character of its own, except
  # for "\r\n". A byte of 128 or more can start a mark that joins the
  # character before it.
  defp skip(<<a, b, _::binary>> = s, n, bytes) when a < 128 and b < 128 and a != ?\r do
    <<_, rest::binary>> = s
    skip(rest, n - 1, bytes + 1)
  end

  defp skip(s, n, bytes) do
    case String.next_grapheme_size(s) do
      {size, rest} -> skip(rest, n - 1, bytes + size)
      nil -> {s, bytes}
    end
  end

  # ---------------------------------------------------------------------
  # Int

  @doc false
  def int_div(a, b) when is_integer(a) and is_integer(b) do
    if b == 0, do: raise_error(:arithmetic, "division by zero")
    Integer.floor_div(a, b)
  end

  def int_div(a, b) do
    bad = if is_integer(a), do: b, else: a
    type_error("Int.div", "integers", bad)
  end

  # The bitwise functions treat a negative integer as two's complement
  # with as many sign bits as needed, as Erlang does.
  defp int_bits("and", a, b) when is_integer(a) and is_integer(b), do: Bitwise.band(a, b)
  defp int_bits("or", a, b) when is_integer(a) and is_integer(b), do: Bitwise.bor(a, b)
  defp int_bits("xor", a, b) when is_integer(a) and is_integer(b), do: Bitwise.bxor(a, b)

  # A shift of more than the most bits an integer holds can't fit, so
  # refuse it before building the result.
  defp int_bits("shl", a, n) when is_integer(a) and is_integer(n) and n >= 0 do
    if n > Ops.int_bits(),
      do: raise_error(:arithmetic, "the result is larger than #{Ops.int_bits()} bits")

    Ops.int(Bitwise.bsl(a, n))
  end

  defp int_bits("shr", a, n) when is_integer(a) and is_integer(n) and n >= 0,
    do: Bitwise.bsr(a, min(n, Ops.int_bits() + 1))

  defp int_bits(name, a, b) when name in ["shl", "shr"] and is_integer(a),
    do: type_error("Int.#{name}", "a shift of 0 or more", b)

  defp int_bits(name, a, b),
    do: type_error("Int.#{name}", "integers", if(is_integer(a), do: b, else: a))

  # ---------------------------------------------------------------------
  # Helpers

  # Returns the elements from `from` up to but not including `to`, with
  # negative positions counting from the end and both clamped to the
  # sequence, as Python's slices do.
  defp slice(items, from, to, _name) when is_integer(from) and is_integer(to) do
    n = length(items)
    clamp = fn i -> i |> then(&if(&1 < 0, do: &1 + n, else: &1)) |> max(0) |> min(n) end
    a = clamp.(from)
    b = clamp.(to)
    if b > a, do: Enum.slice(items, a, b - a), else: []
  end

  defp slice(_items, from, to, name) do
    bad = if is_integer(from), do: to, else: from
    type_error(name, "integer positions", bad)
  end

  defp replace(id, items), do: Turn.put_heap(Heap.list_replace(Turn.heap(), id, items))

  defp truthy?(v), do: Ops.truthy?(v, Turn.heap())
  defp equal?(a, b), do: Ops.equal?(a, b, Turn.heap(), &Cost.charge_compare/1)
  defp compare(op, a, b), do: Ops.compare(op, a, b, Turn.heap(), &Cost.charge_compare/1)

  defp new_list(items), do: Turn.alloc(&Heap.new_list(&1, items))

  # Returns the elements of the list `l`, without charging.
  defp items(l, name), do: Heap.list_items(Turn.heap(), list!(l, name))

  # Returns the elements of the list `l`, and charges `name`'s price for
  # each.
  defp charged_items(l, name) do
    items = items(l, name)
    Cost.charge(name, length(items))
    items
  end

  # Returns the entries of the map `m`, and charges `name`'s price for
  # each.
  defp entries(m, name) do
    entries = Heap.map_entries(Turn.heap(), map!(m, name))
    Cost.charge(name, length(entries))
    entries
  end

  # Returns the string `s`, and charges `name`'s price for each byte.
  defp str(s, name) do
    s = string!(s, name)
    Cost.charge(name, byte_size(s))
    s
  end

  # Returns n times the base-2 logarithm of n + 1, rounded up: about the
  # most comparisons a merge sort of n items makes.
  defp comparisons(items) do
    n = length(items)
    ceil(n * :math.log2(n + 1))
  end

  defp list!({:obj, id} = v, name) do
    if Heap.kind(Turn.heap(), id) == :list, do: id, else: type_error(name, "a list", v)
  end

  defp list!(v, name), do: type_error(name, "a list", v)

  defp map!({:obj, id} = v, name) do
    if Heap.kind(Turn.heap(), id) == :map, do: id, else: type_error(name, "a map", v)
  end

  defp map!(v, name), do: type_error(name, "a map", v)

  defp tuple!({:tup, elements, _}, _name), do: elements
  defp tuple!(v, name), do: type_error(name, "a tuple", v)

  defp string!(s, _name) when is_binary(s), do: s
  defp string!(v, name), do: type_error(name, "a string", v)

  defp type_error(name, takes, got),
    do: raise_error(:type, "#{name} takes #{takes}, not #{Ops.describe(got, Turn.heap())}")
end
