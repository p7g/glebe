# Measures the interpreter's costs. Run one section, or all:
#
#     heavy --budget 20m -- mix run bench/micro.exs [fuel|turns|builtins|collect|actors|discovery|loading]
#
# Each timing is the median of several runs after a warm-up run.

defmodule Bench do
  alias Glebe.{Code, Heap, Turn}

  @runs 7

  # Returns the median time of `fun` in microseconds.
  def time(fun, runs \\ @runs) do
    fun.()

    1..runs
    |> Enum.map(fn _ -> elem(:timer.tc(fun), 0) end)
    |> Enum.sort()
    |> Enum.at(div(runs, 2))
  end

  def load(source, opts \\ []) do
    {:ok, %{"main" => module}} = Glebe.load(%{"main" => source}, opts)
    module
  end

  # Returns a function that runs `name` in `module` with `args` in a turn
  # with an unlimited budget, and returns the fuel used.
  def runner(module, name, args) do
    index = Map.fetch!(module.functions, name)

    # Erase the turn's objects afterwards, since nothing collects this
    # process's heap and the next run would trace or copy them.
    fn ->
      Heap.scratch(fn ->
        {:ok, _, _, _, fuel} =
          Turn.run(Heap.new(), {}, 1_000_000_000_000, fn ->
            args = Enum.map(args, fn a -> Turn.alloc(&Glebe.Value.from_elixir(a, &1)) end)
            Code.call(module.hash, index, args)
          end)

        fuel
      end)
    end
  end

  # Returns a function like `runner/3`'s, but converts `args` into a heap
  # before it's called, so their conversion isn't timed.
  def prepared(module, name, args) do
    index = Map.fetch!(module.functions, name)
    {args, heap} = Enum.map_reduce(args, Heap.new(), &Glebe.Value.from_elixir/2)

    fn ->
      {:ok, _, _, _, fuel} =
        Turn.run(heap, {}, 1_000_000_000_000, fn -> Code.call(module.hash, index, args) end)

      fuel
    end
  end

  def row(cells), do: IO.puts(Enum.join(cells, "\t"))

  # Returns the slope and intercept of the least-squares line through
  # `points`, a list of {x, y}.
  def fit(points) do
    n = length(points)
    {sx, sy} = Enum.reduce(points, {0, 0}, fn {x, y}, {a, b} -> {a + x, b + y} end)
    mx = sx / n
    my = sy / n
    sxy = Enum.reduce(points, 0, fn {x, y}, acc -> acc + (x - mx) * (y - my) end)
    sxx = Enum.reduce(points, 0, fn {x, _}, acc -> acc + (x - mx) * (x - mx) end)
    slope = sxy / sxx
    {slope, my - slope * mx}
  end

  def round(x), do: Float.round(x * 1.0, 1)
end

defmodule Bench.Fuel do
  # Programs that stress different parts of the interpreter, each run
  # with fuel charging compiled in and left out.
  @source """
  fn loop(n) {
    let s = 0
    for i in 0..n { s += i * 2 }
    return s
  }

  fn while_loop(n) {
    let i = 0
    while i < n { i += 1 }
    return i
  }

  fn lists(n) {
    let xs = []
    for i in 0..n { List.push(xs, (i, i + 1)) }
    let s = 0
    for t in xs { s += t[1] }
    return s
  }

  fn pushes(n) {
    let xs = []
    for i in 0..n { List.push(xs, i) }
    return List.len(xs)
  }

  fn maps(n) {
    let m = {}
    for i in 0..n { m[i % 100] = Map.get(m, i % 100, 0) + 1 }
    return Map.len(m)
  }

  fn closures(n) {
    let c = 0
    let f = fn(x) { c += x }
    for i in 0..n { f(i) }
    return c
  }

  fn fib(n) {
    if n < 2 { return n }
    return fib(n - 1) + fib(n - 2)
  }

  fn small_calls(n) {
    let xs = [1, 2, 3]
    let m = {"a": 1}
    let s = 0
    for i in 0..n { s += List.first(xs) + List.last(xs) + Map.len(m) + min(i, 1) + max(0, 1) }
    return s
  }
  """

  @programs [
    {"loop", [200_000]},
    {"while_loop", [200_000]},
    {"lists", [100_000]},
    {"pushes", [100_000]},
    {"maps", [100_000]},
    {"closures", [100_000]},
    {"fib", [22]},
    {"small_calls", [100_000]}
  ]

  def run do
    metered = Bench.load(@source)
    unmetered = Bench.load(@source, fuel: false)
    Bench.row(~w(program fuel metered_us unmetered_us charging_share ns_per_fuel))

    for {name, args} <- @programs do
      fuel = Bench.runner(metered, name, args).()
      on = Bench.time(Bench.runner(metered, name, args))
      off = Bench.time(Bench.runner(unmetered, name, args))

      Bench.row([
        name,
        fuel,
        on,
        off,
        "#{Bench.round(100 * (on - off) / on)}%",
        Bench.round(on * 1000 / fuel)
      ])
    end
  end
end

defmodule Bench.Turns do
  alias Glebe.{Actor, Heap, Turn}

  @source """
  actor A {
    n = 0
    on noop() { }
    on set(x) { this.n = x }
  }
  """

  defmodule Server do
    use GenServer
    def init(n), do: {:ok, n}
    def handle_call(:noop, _from, n), do: {:reply, nil, n}
    def handle_call({:set, x}, _from, _n), do: {:reply, nil, x}
  end

  @calls 20_000

  def run do
    module = Bench.load(@source)
    {:ok, actor} = Actor.start(module, "A")
    {:ok, server} = GenServer.start(Server, 0)

    per_call = fn fun ->
      Bench.round(Bench.time(fn -> Enum.each(1..@calls, fun) end) * 1000 / @calls)
    end

    Bench.row(~w(what ns_per_call))
    Bench.row(["glebe noop", per_call.(fn _ -> Actor.call(actor, {:noop}) end)])
    Bench.row(["glebe set", per_call.(fn i -> Actor.call(actor, {:set, i}) end)])
    Bench.row(["genserver noop", per_call.(fn _ -> GenServer.call(server, :noop) end)])
    Bench.row(["genserver set", per_call.(fn i -> GenServer.call(server, {:set, i}) end)])

    # Parts of a turn, run in this process.
    Bench.row([
      "Turn.run, empty",
      per_call.(fn _ -> Turn.run(Heap.new(), {0}, 1000, fn -> nil end) end)
    ])

    Bench.row([
      ":timer.exit_after and cancel",
      per_call.(fn _ ->
        {:ok, t} = :timer.exit_after(30_000, self(), :cpu)
        :timer.cancel(t)
      end)
    ])

    cell = Glebe.Watchdog.new_cell()

    Bench.row([
      "Watchdog.watch and release",
      per_call.(fn i -> Glebe.Watchdog.release(cell, Glebe.Watchdog.watch(cell, i, 30_000)) end)
    ])

    Bench.row([
      "Process.info reductions",
      per_call.(fn _ -> Process.info(self(), :reductions) end)
    ])
  end
end

defmodule Bench.Builtins do
  # Each Glebe function below calls one built-in. We time it on inputs of
  # several sizes, built before timing, and fit a line to time against the
  # built-in's units of work. The slope is the time per unit, and the
  # suggested price is that time over 10 ns per unit of fuel, rounded up to
  # a tenth (see Glebe.Cost).
  @source """
  fn contains(xs) { return List.contains(xs, -1) }
  fn list_from(xs) { return List.from(xs) }
  fn from_items(ps) { return Map.from_items(ps) }
  fn index_of(xs) { return List.index_of(xs, -1) }
  fn reverse(xs) { return List.reverse(xs) }
  fn slice(xs) { return List.slice(xs, 1, -1) }
  fn sum(xs) { return List.sum(xs) }
  fn enumerate(xs) { return List.enumerate(xs) }
  fn insert(xs) { return List.insert(xs, 0, 0) }
  fn remove_at(xs) { return List.remove_at(xs, 0) }
  fn map(xs) { return List.map(xs, int) }
  fn filter(xs) { return List.filter(xs, int) }
  fn find(zs) { return List.find(zs, int) }
  fn any(zs) { return List.any(zs, int) }
  fn all(xs) { return List.all(xs, int) }
  fn count(xs) { return List.count(xs, int) }
  fn reduce(xs) { return List.reduce(xs, 0, max) }
  fn sort(xs) { return List.sort(xs) }
  fn concat(xs) { return List.concat(xs, xs) }
  fn join(ss) { return List.join(ss, ",") }
  fn keys(m) { return Map.keys(m) }
  fn values(m) { return Map.values(m) }
  fn items(m) { return Map.items(m) }
  fn merge(m) { return Map.merge(m, m) }
  fn len(s) { return String.len(s) }
  fn upper(s) { return String.upper(s) }
  fn lower(s) { return String.lower(s) }
  fn trim(s) { return String.trim(s) }
  fn split(s) { return String.split(s, "a") }
  fn str_contains(s) { return String.contains(s, "zz") }
  fn str_slice(s) { return String.slice(s, 1, 1000000000) }
  fn codes(s) { return String.codes(s) }
  fn from_codes(cs) { return String.from_codes(cs) }
  fn parse_int(d) { return int(d) }
  fn parse_float(d) { return float(d) }
  fn replace(s) { return String.replace(s, "a", "bb") }
  fn repeat(s) { return String.repeat(s, 2) }
  fn plus(s) { return s + s }
  fn json_encode(v) { return JSON.encode(v) }
  fn json_decode(s) { return JSON.decode(s) }
  fn inspect_list(xs) { return inspect(xs) }
  fn copy_list(xs) { return copy(xs) }
  fn equal_lists(p) { return p[0] == p[1] }
  fn equal_tuples(p) { return p[0] == p[1] }
  fn same_tuples(p) { return p[0] is p[1] }
  fn order_tuples(p) { return p[0] < p[1] }
  fn tuple_key(t) { return Map.has({}, t) }
  fn bytes_to_string(b) { return Bytes.to_string(b) }
  fn bytes_to_list(b) { return Bytes.to_list(b) }
  fn bytes_concat(bs) { return Bytes.concat(bs) }
  fn bytes_xor(b) { return Bytes.xor(b, Bytes.from("abcd")) }
  fn bytes_from(xs) { return Bytes.from(xs) }
  fn bytes_index_of(b) { return Bytes.index_of(b, "zz") }
  fn bytes_plus(b) { return b + b }
  fn is_utf8(b) { return Bytes.is_utf8(b) }
  fn to_hex(b) { return Bytes.to_hex(b) }
  fn from_hex(s) { return Bytes.from_hex(s) }
  fn to_base64(b) { return Bytes.to_base64(b) }
  fn from_base64(s) { return Bytes.from_base64(s) }
  fn hash(b) { return Bytes.hash(:sha512, b) }
  fn digests(n) { for i in 0..n { Bytes.hmac(:sha512, "", "") } }
  fn verify_p256(p) { for i in 0..p[0] { Bytes.verify(:ecdsa_p256, p[1], "", p[2]) } }
  fn verify_ed25519(p) { for i in 0..p[0] { Bytes.verify(:ed25519, p[1], "", p[2]) } }
  fn url_encode(s) { return URL.encode(s) }
  fn url_decode(s) { return URL.decode(s) }
  fn encode_form(ps) { return URL.encode_form(ps) }
  fn decode_form(s) { return URL.decode_form(s) }
  fn encode_fields(ps) { return URL.encode_form(ps) }
  fn decode_fields(s) { return URL.decode_form(s) }
  """

  @sizes [1_000, 4_000, 16_000, 64_000]
  # A pair of tuples must fit in one tuple of 4,096 elements.
  @tuple_sizes [250, 500, 1_000, 2_000]
  # An integer has at most 309 decimal digits.
  @digit_sizes [40, 80, 160, 300]

  # name => {table name, argument for size n, units of work for size n},
  # optionally with the sizes to time, for cases whose arguments can't
  # reach the default sizes.
  defp cases do
    ints = fn n -> Enum.to_list(n..1//-1) end
    text = fn n -> String.duplicate("abc ", div(n, 4)) end
    log = fn n -> ceil(n * :math.log2(n + 1)) end

    # A list of small records, about n bytes of JSON, as a model API's
    # messages are.
    json_value = fn n ->
      for i <- 1..div(n, 40), do: %{"role" => "user", "n" => i, "text" => "abc def gh"}
    end

    # The units JSON.encode charges for a value of json_value: its text's
    # bytes, with strings counted with their quotes, one per list element
    # and two per map entry.
    json_units = fn v ->
      byte_size(JSON.encode!(v)) + length(v) + Enum.sum(Enum.map(v, &(2 * map_size(&1))))
    end

    # Text of one-, two- and three-byte characters, so checking UTF-8
    # isn't timed on ASCII alone.
    mixed = fn n -> String.duplicate("abé日", div(n, 7)) end
    bytes = fn n -> %Glebe.Bytes{data: text.(n)} end

    # Returns `{n, key, signature}` for a valid signature of "".
    signed = fn
      :ecdsa_p256, n ->
        {pub, priv} = :crypto.generate_key(:ecdh, :secp256r1)
        sig = :crypto.sign(:ecdsa, :sha256, "", [priv, :secp256r1])
        {n, %Glebe.Bytes{data: pub}, %Glebe.Bytes{data: sig}}

      :ed25519, n ->
        {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)
        sig = :crypto.sign(:eddsa, :none, "", [priv, :ed25519])
        {n, %Glebe.Bytes{data: pub}, %Glebe.Bytes{data: sig}}
    end

    escaped = fn s -> URI.encode(s, &URI.char_unreserved?/1) end
    form_fields = fn n -> for i <- 1..n, do: {"name#{rem(i, 10)}", "a value & more"} end

    %{
      "contains" => {"List.contains", ints, & &1},
      "index_of" => {"List.index_of", ints, & &1},
      "reverse" => {"List.reverse", ints, & &1},
      "slice" => {"List.slice", ints, & &1},
      "sum" => {"List.sum", ints, & &1},
      "enumerate" => {"List.enumerate", ints, & &1},
      "insert" => {"List.insert", ints, & &1},
      "remove_at" => {"List.remove_at", ints, & &1},
      "map" => {"List.map", ints, & &1},
      "filter" => {"List.filter", ints, & &1},
      "find" => {"List.find", &List.duplicate(0, &1), & &1},
      "any" => {"List.any", &List.duplicate(0, &1), & &1},
      "all" => {"List.all", ints, & &1},
      "count" => {"List.count", ints, & &1},
      "reduce" => {"List.reduce", ints, & &1},
      "sort" => {"List.sort", &Enum.shuffle(ints.(&1)), log},
      "concat" => {"List.concat", ints, &(2 * &1)},
      "list_from" => {"List.from", ints, & &1},
      "from_items" => {"Map.from_items", &Enum.map(ints.(&1), fn i -> {i, i} end), & &1},
      "join" => {"List.join", &List.duplicate("abcdefg", div(&1, 8)), & &1},
      "keys" => {"Map.keys", &Map.new(ints.(&1), fn i -> {i, i} end), & &1},
      "values" => {"Map.values", &Map.new(ints.(&1), fn i -> {i, i} end), & &1},
      "items" => {"Map.items", &Map.new(ints.(&1), fn i -> {i, i} end), & &1},
      "merge" => {"Map.merge", &Map.new(ints.(&1), fn i -> {i, i} end), &(2 * &1)},
      "len" => {"String.len", text, & &1},
      "upper" => {"String.upper", text, & &1},
      "lower" => {"String.lower", text, & &1},
      "trim" => {"String.trim", &(" " <> text.(&1)), & &1},
      "split" => {"String.split", text, & &1},
      "str_contains" => {"String.contains", text, & &1},
      # Positions from the start, so the walk is timed alone, on text
      # whose characters aren't all ASCII.
      "str_slice" => {"String.slice", mixed, &byte_size(mixed.(&1))},
      "codes" => {"String.codes", text, & &1},
      "from_codes" => {"String.from_codes", &List.duplicate(?a, &1), & &1},
      "parse_int" => {"int", &String.duplicate("7", &1), & &1, @digit_sizes},
      "parse_float" => {"float", &("0." <> String.duplicate("7", &1 - 2)), & &1},
      "replace" => {"String.replace", text, &(div(&1, 4) * 5)},
      "repeat" => {"String.repeat", text, &(2 * &1)},
      "plus" => {"+", text, &(2 * &1)},
      "json_encode" => {"JSON.encode", json_value, &json_units.(json_value.(&1))},
      "json_decode" =>
        {"JSON.decode", &JSON.encode!(json_value.(&1)), &byte_size(JSON.encode!(json_value.(&1)))},
      "inspect_list" =>
        {"inspect", ints, &(&1 |> ints.() |> inspect(limit: :infinity) |> byte_size())},
      "copy_list" => {"copy", ints, & &1},
      "equal_lists" => {"compare", &{ints.(&1), ints.(&1)}, & &1},
      "equal_tuples" =>
        {"compare", &{List.to_tuple(ints.(&1)), List.to_tuple(ints.(&1))}, & &1, @tuple_sizes},
      "same_tuples" =>
        {"compare", &{List.to_tuple(ints.(&1)), List.to_tuple(ints.(&1))}, & &1, @tuple_sizes},
      "order_tuples" =>
        {"compare", &{List.to_tuple(ints.(&1)), List.to_tuple(ints.(&1))}, & &1, @tuple_sizes},
      "tuple_key" => {"key", &List.to_tuple(ints.(&1)), & &1, @tuple_sizes},
      "bytes_to_string" =>
        {"Bytes.to_string", &%Glebe.Bytes{data: mixed.(&1)}, &byte_size(mixed.(&1))},
      "bytes_to_list" => {"Bytes.to_list", bytes, & &1},
      "bytes_concat" =>
        {"Bytes.concat", &List.duplicate(%Glebe.Bytes{data: "abcdefg"}, div(&1, 8)),
         &(div(&1, 8) * 7)},
      "bytes_xor" => {"Bytes.xor", bytes, & &1},
      "bytes_from" => {"Bytes.from", &List.duplicate(97, &1), & &1},
      "bytes_index_of" => {"Bytes.index_of", bytes, & &1},
      "bytes_plus" => {"+", bytes, &(2 * &1)},
      "is_utf8" => {"Bytes.is_utf8", &%Glebe.Bytes{data: mixed.(&1)}, &byte_size(mixed.(&1))},
      "to_hex" => {"Bytes.to_hex", bytes, & &1},
      "from_hex" => {"Bytes.from_hex", &Base.encode16(text.(div(&1, 2))), &(div(&1, 2) * 2)},
      "to_base64" => {"Bytes.to_base64", bytes, & &1},
      "from_base64" =>
        {"Bytes.from_base64", &Base.encode64(text.(&1)), &byte_size(Base.encode64(text.(&1)))},
      "hash" => {"Bytes.hash", bytes, & &1},
      # Three digests per HMAC of nothing, each with a loop step around
      # it, so the per-call price errs high.
      "digests" => {"digest", &div(&1, 16), &(3 * div(&1, 16))},
      # Verifying a signature of nothing, each with a loop step around it,
      # so the per-call price errs high.
      "verify_p256" =>
        {"Bytes.verify ecdsa_p256", &signed.(:ecdsa_p256, div(&1, 1000)), &div(&1, 1000)},
      "verify_ed25519" =>
        {"Bytes.verify ed25519", &signed.(:ed25519, div(&1, 1000)), &div(&1, 1000)},
      # Mixed text, so about half its bytes need escaping.
      "url_encode" => {"URL.encode", mixed, &byte_size(mixed.(&1))},
      "url_decode" => {"URL.decode", &escaped.(mixed.(&1)), &byte_size(escaped.(mixed.(&1)))},
      # One field whose value is mixed text, for the price per byte.
      "encode_form" =>
        {"URL.encode_form", &[{"payload", mixed.(&1)}], &(7 + byte_size(mixed.(&1)))},
      "decode_form" =>
        {"URL.decode_form", &URI.encode_query([{"payload", mixed.(&1)}]),
         &byte_size(URI.encode_query([{"payload", mixed.(&1)}]))},
      # Many fields of a 6-byte name and a 14-byte value, as an HTML form
      # has, for the price per field. Each field's bytes are charged at
      # the price per byte too, so this errs high.
      "encode_fields" => {"URL.encode_form field", &form_fields.(div(&1, 20)), &div(&1, 20)},
      "decode_fields" =>
        {"URL.decode_form field", &URI.encode_query(form_fields.(div(&1, 20))), &div(&1, 20)}
    }
  end

  def run(names \\ nil) do
    names = names || (System.get_env("BUILTINS") && String.split(System.get_env("BUILTINS"), ","))
    module = Bench.load(@source)
    cases = cases()
    names = names || cases |> Map.keys() |> Enum.sort()

    Bench.row(
      ~w(builtin table_name ns_per_unit suggested_milli current_milli ns_per_fuel_charged)
    )

    for name <- names do
      {table_name, arg, units, sizes} =
        case Map.fetch!(cases, name) do
          {table_name, arg, units} -> {table_name, arg, units, @sizes}
          case -> case
        end

      points =
        for n <- sizes do
          run = Bench.prepared(module, name, [arg.(n)])
          {units.(n), Bench.time(run, 5) * 1000}
        end

      {slope, _} = Bench.fit(points)
      {_, ns} = List.last(points)
      fuel = Bench.prepared(module, name, [arg.(List.last(sizes))]).()
      suggested = ceil(slope * 10) * 10
      current = Map.get(Glebe.Cost.prices(), table_name)

      Bench.row([
        name,
        table_name,
        Bench.round(slope),
        suggested,
        current,
        Bench.round(ns / fuel)
      ])
    end
  end
end

defmodule Bench.Collect do
  alias Glebe.Heap

  # Builds a heap of `live` small lists reachable from one root list, plus
  # as many unreachable ones, and times one collection.
  def run do
    Bench.row(~w(live_objects collect_us ns_per_object))

    for live <- [1_000, 10_000, 100_000, 500_000] do
      {root, heap} =
        Enum.reduce(1..live, {[], Heap.new()}, fn i, {items, heap} ->
          {v, heap} = Heap.new_list(heap, [i, i])
          {_garbage, heap} = Heap.new_list(heap, [i])
          {[v | items], heap}
        end)
        |> then(fn {items, heap} -> Heap.new_list(heap, items) end)

      # Collection erases the garbage in place, so allocate it again before
      # each timed run.
      refill = fn ->
        Enum.reduce(1..live, heap, fn i, heap -> elem(Heap.new_list(heap, [i]), 1) end)
      end

      us =
        Enum.map(1..6, fn _ ->
          heap = refill.()
          elem(:timer.tc(fn -> Heap.collect(heap, [root]) end), 0)
        end)
        |> tl()
        |> Enum.sort()
        |> Enum.at(2)

      Bench.row([live, us, Bench.round(us * 1000 / live)])
    end
  end
end

defmodule Bench.Actors do
  # Times the actor built-ins from inside a turn, as the time of a loop
  # of n of them less the time of the same loop doing nothing, and
  # suggests a price at 10 ns of work per unit of fuel (see Glebe.Cost).
  alias Glebe.Actor

  @source """
  actor Echo {
    on noop() {}
    on take(xs) {}
  }

  actor Driver {
    echo = nil

    on setup() { this.echo = spawn(Echo)[0] }
    on sync() { call(this.echo, (:noop,)) }

    on base(n) { let e = this.echo; for i in 0..n { e } }
    on calls(n) { let e = this.echo; for i in 0..n { call(e, (:noop,)) } }
    on sends(n) { let e = this.echo; for i in 0..n { send(e, (:noop,), nil) } }
    on spawns(n) { let xs = []; for i in 0..n { List.push(xs, spawn(Echo)) } }
    on monitors(n) { let e = this.echo; for i in 0..n { monitor(e, (:noop,)) } }
    on revocables(n) { let e = this.echo; for i in 0..n { revocable(e) } }
    on messages(xs, n) { let e = this.echo; for i in 0..n { call(e, (:take, xs)) } }
  }
  """

  @n 2_000
  @sizes [0, 1_000, 4_000, 16_000]

  def run do
    module = Bench.load(@source)
    limits = %{fuel: 1_000_000_000_000, actors: 1_000_000}
    {:ok, driver} = Actor.start(module, "Driver", limits)
    {:ok, nil} = Actor.call(driver, {:setup})

    # Times `message`, then waits for the echo to drain what it queued.
    time = fn message ->
      Bench.time(fn ->
        {:ok, _} = Actor.call(driver, message)
        {:ok, _} = Actor.call(driver, {:sync})
      end)
    end

    sync = time.({:sync})
    base = time.({:base, @n}) - sync
    Bench.row(~w(builtin ns_per_op suggested_milli current_milli))

    for {name, table_name} <- [
          calls: "call",
          sends: "send",
          spawns: "spawn",
          monitors: "monitor",
          revocables: "revocable"
        ] do
      ns = (time.({name, @n}) - sync - base) * 1000 / @n
      row(table_name, ns)
    end

    # Fit time per call against the values the message holds.
    points =
      for size <- @sizes do
        xs = Enum.to_list(1..size//1)
        {size, (time.({:messages, xs, @n}) - sync - base) * 1000 / @n}
      end

    {slope, _} = Bench.fit(points)
    row("message", slope)
  end

  defp row(table_name, ns) do
    current = Map.get(Glebe.Cost.prices(), table_name)
    Bench.row([table_name, Bench.round(ns), ceil(ns * 10) * 10, current])
  end
end

defmodule Bench.Discovery do
  # Times eval's compile per byte of source, describe per value of the
  # description, and bindings per name, and prints each slope with the
  # price it suggests, as Bench.Builtins does.
  def run do
    Bench.row(~w(builtin ns_per_unit suggested_milli current_milli))
    eval()
    describe()
    bindings()
  end

  # Compiles a source of about n bytes. Glebe.Eval.compile/2 doesn't
  # register the module, so this leaves out :persistent_term's cost.
  defp eval do
    line = ~s|y = List.len([y, y + 1, "ab"]) + y * 2\n|

    points =
      for n <- [1_000, 4_000, 16_000, 64_000] do
        source = "let y = x\n" <> String.duplicate(line, div(n, byte_size(line))) <> "y"

        {byte_size(source),
         Bench.time(fn -> {:ok, _} = Glebe.Eval.compile(source, ["x"]) end, 5) * 1000}
      end

    row("eval", points)
  end

  # Describes a definition with n handlers, each with two parameters and
  # a doc comment.
  defp describe do
    points =
      for n <- [25, 100, 400, 1_600] do
        handlers =
          for i <- 1..n, into: "", do: "  /// Handles message #{i}.\n  on h#{i}(a, b) {}\n"

        module = Bench.load("actor A {\n" <> handlers <> "}\nfn d() { return describe(A) }")
        run = Bench.prepared(module, "d", [])
        values = n * 9 + 6
        {values, Bench.time(run, 5) * 1000}
      end

    row("describe", points)
  end

  # Calls bindings with n locals in scope, and subtracts the time of the
  # same function without the call.
  defp bindings do
    points =
      for n <- [25, 100, 400, 1_600] do
        lets = for i <- 1..n, into: "", do: "let v#{i} = #{i}\n"
        with_call = Bench.load("fn b() {\n" <> lets <> "return bindings() }")
        without = Bench.load("fn b() {\n" <> lets <> "return nil }")
        a = Bench.time(Bench.prepared(with_call, "b", []), 5)
        b = Bench.time(Bench.prepared(without, "b", []), 5)
        {n, (a - b) * 1000}
      end

    row("bindings", points)
  end

  defp row(name, points) do
    {slope, _} = Bench.fit(points)
    current = Map.get(Glebe.Cost.prices(), name)
    Bench.row([name, Bench.round(slope), ceil(slope * 10) * 10, current])
  end
end

defmodule Bench.Loading do
  # Measures a load into a runtime whose registry holds a chain of `n`
  # modules, each importing the one before it and defining a small actor.
  # Changing the bottom module rebuilds the whole chain; changing the top
  # one re-checks the chain beneath it without rebuilding it.
  alias Glebe.{Code, Runtime}

  def run do
    # Keep collection passes out of the timings: each rebuild of a long
    # chain registers enough modules to start one. The collect section
    # measures those.
    Application.put_env(:glebe, :collect_code_after, :never)
    Bench.row(["modules", "bottom changed (ms)", "top changed (ms)", "per module (ms)"])

    for n <- [10, 50, 200, 1000] do
      {:ok, rt} = Runtime.start_link()
      {:ok, _} = Code.load(rt, Map.new(0..(n - 1), &{path(&1), source(&1, 0)}))

      bottom = Bench.time(fn -> {:ok, _} = Code.load(rt, %{path(0) => source(0, next())}) end, 5)

      top =
        Bench.time(fn -> {:ok, _} = Code.load(rt, %{path(n - 1) => source(n - 1, next())}) end, 5)

      Runtime.stop(rt)

      Bench.row([n, ms(bottom), ms(top), ms(bottom / n)])
    end

    Application.delete_env(:glebe, :collect_code_after)
  end

  defp next, do: System.unique_integer([:positive])
  defp path(i), do: "m#{i}"
  defp ms(us), do: Float.round(us / 1000, 2)

  defp source(0, k),
    do: "fn f() { return #{k} }\nactor A0 { n = 0\n on get() { return f() + this.n } }"

  defp source(i, k) do
    """
    import "m#{i - 1}"
    fn f() { return M#{i - 1}.f() + #{k} }
    actor A#{i} {
      n = 0
      on get() { return f() + this.n }
      on add(x) { this.n = this.n + x\n return this.n }
    }
    """
  end
end

sections = %{
  "fuel" => &Bench.Fuel.run/0,
  "turns" => &Bench.Turns.run/0,
  "builtins" => fn -> Bench.Builtins.run() end,
  "collect" => &Bench.Collect.run/0,
  "actors" => &Bench.Actors.run/0,
  "discovery" => &Bench.Discovery.run/0,
  "loading" => &Bench.Loading.run/0
}

names =
  if System.argv() == [],
    do: ~w(fuel turns builtins collect actors discovery loading),
    else: System.argv()

for name <- names do
  IO.puts("\n## #{name}")
  Map.fetch!(sections, name).()
end
