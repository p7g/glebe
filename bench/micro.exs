# Measures the interpreter's costs. Run one section, or all:
#
#     heavy --budget 20m -- mix run bench/micro.exs [fuel|turns|builtins|collect]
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

    fn ->
      {:ok, _, _, _, fuel} =
        Turn.run(Heap.new(), {}, 1_000_000_000_000, fn ->
          args = Enum.map(args, fn a -> Turn.alloc(&Glebe.Value.from_elixir(a, &1)) end)
          Code.call(module.hash, index, args)
        end)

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
  """

  @programs [
    {"loop", [200_000]},
    {"while_loop", [200_000]},
    {"lists", [100_000]},
    {"maps", [100_000]},
    {"closures", [100_000]},
    {"fib", [22]}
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

    per_call = fn fun -> Bench.round(Bench.time(fn -> Enum.each(1..@calls, fun) end) * 1000 / @calls) end

    Bench.row(~w(what ns_per_call))
    Bench.row(["glebe noop", per_call.(fn _ -> Actor.call(actor, {:noop}) end)])
    Bench.row(["glebe set", per_call.(fn i -> Actor.call(actor, {:set, i}) end)])
    Bench.row(["genserver noop", per_call.(fn _ -> GenServer.call(server, :noop) end)])
    Bench.row(["genserver set", per_call.(fn i -> GenServer.call(server, {:set, i}) end)])

    # Parts of a turn, run in this process.
    Bench.row(["Turn.run, empty", per_call.(fn _ -> Turn.run(Heap.new(), {0}, 1000, fn -> nil end) end)])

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

    Bench.row(["Process.info reductions", per_call.(fn _ -> Process.info(self(), :reductions) end)])
  end
end

defmodule Bench.Builtins do
  # Each built-in is called from a Glebe function on inputs of several
  # sizes. The slope of time against size is its cost per element.
  @source """
  fn sort(xs) { return List.sort(xs) }
  fn contains(xs) { return List.contains(xs, -1) }
  fn reverse(xs) { return List.reverse(xs) }
  fn concat(xs) { return List.concat(xs, xs) }
  fn slice(xs) { return List.slice(xs, 0, -1) }
  fn sum(xs) { return List.sum(xs) }
  fn enumerate(xs) { return List.enumerate(xs) }
  fn map_int(xs) { return List.map(xs, int) }
  fn equal(xs) { return xs == List.reverse(List.reverse(xs)) }
  fn copy_list(xs) { return copy(xs) }
  fn inspect_list(xs) { return String.len(inspect(xs)) }
  fn join(xs) { return List.join(List.map(xs, string), ",") }
  fn keys(xs) { let m = {}
    for x in xs { m[x] = x }
    return Map.keys(m) }
  fn codes(s) { return String.codes(s) }
  fn from_codes(s) { return String.from_codes(String.codes(s)) }
  fn upper(s) { return String.upper(s) }
  fn split(s) { return String.split(s, "a") }
  fn replace(s) { return String.replace(s, "a", "bb") }
  fn str_contains(s) { return String.contains(s, "zz") }
  fn empty(xs) { return nil }
  """

  @list_fns ~w(sort contains reverse concat slice sum enumerate map_int equal copy_list inspect_list join keys empty)
  @string_fns ~w(codes from_codes upper split replace str_contains)
  @sizes [100, 1_000, 10_000, 50_000]

  def run do
    module = Bench.load(@source)
    Bench.row(~w(builtin ns_per_element fuel_per_call_at_10000 ns_per_fuel_charged))

    for name <- @list_fns ++ @string_fns do
      points =
        for n <- @sizes do
          arg = if name in @string_fns, do: String.duplicate("abc ", div(n, 4)), else: Enum.to_list(n..1//-1)
          {n, Bench.time(Bench.runner(module, name, [arg]), 5) * 1000}
        end

      {slope, _} = Bench.fit(points)
      arg = if name in @string_fns, do: String.duplicate("abc ", 2500), else: Enum.to_list(10_000..1//-1)
      fuel = Bench.runner(module, name, [arg]).()
      {_, ns} = Enum.find(points, fn {n, _} -> n == 10_000 end)
      Bench.row([name, Bench.round(slope), fuel, Bench.round(ns / fuel)])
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

      us = Bench.time(fn -> Heap.collect(heap, [root]) end, 5)
      Bench.row([live, us, Bench.round(us * 1000 / live)])
    end
  end
end

sections = %{
  "fuel" => &Bench.Fuel.run/0,
  "turns" => &Bench.Turns.run/0,
  "builtins" => &Bench.Builtins.run/0,
  "collect" => &Bench.Collect.run/0
}

names = if System.argv() == [], do: ~w(fuel turns builtins collect), else: System.argv()

for name <- names do
  IO.puts("\n## #{name}")
  Map.fetch!(sections, name).()
end
