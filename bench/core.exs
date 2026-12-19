# Measures loops written in Glebe itself against the same loops in Elixir.
#
#     heavy --budget 10m -- mix run bench/core.exs [name ...] [key=value ...]
#
# Each `key=value` is a compile option passed to `Glebe.load/2`, such as
# `backend=beam`, so one script measures every compiler under study. Times
# are the median of several runs after a warm-up run, in nanoseconds per
# pass of the loop.

defmodule Core do
  alias Glebe.{Code, Heap, Turn, Value}

  @runs 9

  def time(fun) do
    fun.()

    1..@runs
    |> Enum.map(fn _ -> elem(:timer.tc(fun), 0) end)
    |> Enum.sort()
    |> Enum.at(div(@runs, 2))
  end

  def load(opts) do
    source = File.read!(Path.join(__DIR__, "core.glebe"))
    {:ok, %{"main" => module}} = Glebe.load(%{"main" => source}, opts)
    module
  end

  # Returns a function that calls `name` with `args`, converted to Glebe
  # values before any timing, and returns `{fuel, result}`.
  def runner(module, name, args) do
    index = Map.fetch!(module.functions, name)
    {args, heap} = Enum.map_reduce(args, Heap.new(), &Value.from_elixir/2)

    fn ->
      Heap.scratch(fn ->
        {:ok, value, heap, _, fuel} =
          Turn.run(heap, {}, 1_000_000_000_000, fn -> Code.call(module.hash, index, args) end)

        {fuel, Value.to_elixir(value, heap)}
      end)
    end
  end

  def isolated(fun), do: Task.async(fun) |> Task.await(:infinity)

  def ns(us, passes), do: Float.round(us * 1000 / passes, 1)
end

defmodule Core.Plain do
  # The same loops in Elixir, written the way Elixir code would be.
  import Bitwise

  def sum(n), do: sum(0, n, 0)
  defp sum(i, n, s) when i < n, do: sum(i + 1, n, s + i * 2)
  defp sum(_, _, s), do: s

  def count(n), do: count(0, n)
  defp count(i, n) when i < n, do: count(i + 1, n)
  defp count(i, _), do: i

  def fib(n) when n < 2, do: n
  def fib(n), do: fib(n - 1) + fib(n - 2)

  def collatz(n), do: collatz(1, n, 0)

  defp collatz(i, n, longest) when i < n,
    do: collatz(i + 1, n, max(longest, steps(i, 0)))

  defp collatz(_, _, longest), do: longest

  defp steps(1, acc), do: acc
  defp steps(x, acc) when rem(x, 2) == 0, do: steps(div(x, 2), acc + 1)
  defp steps(x, acc), do: steps(3 * x + 1, acc + 1)

  def checksum(data), do: checksum(data, 1, 0)

  defp checksum(<<c, rest::binary>>, a, b) do
    a = rem(a + c, 65521)
    checksum(rest, a, rem(b + a, 65521))
  end

  defp checksum(<<>>, a, b), do: b * 65536 + a

  def mask(payload, key), do: mask(payload, key, 0, [])

  defp mask(<<c, rest::binary>>, key, i, acc),
    do: mask(rest, key, i + 1, [bxor(c, :binary.at(key, rem(i, 4))) | acc])

  defp mask(<<>>, _key, _i, acc), do: acc |> :lists.reverse() |> :erlang.list_to_binary()

  def decode(data), do: decode(data, [])

  defp decode(<<?%, a, b, rest::binary>>, acc), do: decode(rest, [hex(a) * 16 + hex(b) | acc])
  defp decode(<<?+, rest::binary>>, acc), do: decode(rest, [32 | acc])
  defp decode(<<c, rest::binary>>, acc), do: decode(rest, [c | acc])
  defp decode(<<>>, acc), do: acc |> :lists.reverse() |> :erlang.list_to_binary()

  defp hex(c) when c in ?0..?9, do: c - ?0
  defp hex(c) when c in ?A..?F, do: c - 55
  defp hex(c) when c in ?a..?f, do: c - 87

  def words(data), do: words(data, false, 0)

  defp words(<<c, rest::binary>>, _inside, count) when c in [32, 10, 9],
    do: words(rest, false, count)

  defp words(<<_, rest::binary>>, false, count), do: words(rest, true, count + 1)
  defp words(<<_, rest::binary>>, true, count), do: words(rest, true, count)
  defp words(<<>>, _, count), do: count

  # Elixir has no array to change in place; :array is the closest, and is
  # what a Glebe list is built on.
  def sieve(n) do
    flags = :array.new(n, default: true)
    sieve(2, n, flags, 0)
  end

  defp sieve(i, n, flags, count) when i < n do
    if :array.get(i, flags),
      do: sieve(i + 1, n, clear(i * 2, i, n, flags), count + 1),
      else: sieve(i + 1, n, flags, count)
  end

  defp sieve(_, _, _, count), do: count

  defp clear(j, i, n, flags) when j < n, do: clear(j + i, i, n, :array.set(j, false, flags))
  defp clear(_, _, _, flags), do: flags

  def histogram(data), do: histogram(data, %{})

  defp histogram(<<c, rest::binary>>, m),
    do: histogram(rest, Map.put(m, c, Map.get(m, c, 0) + 1))

  defp histogram(<<>>, m), do: map_size(m)

  def closures(n) do
    f = fn c, x -> c + x end
    Enum.reduce(0..(n - 1)//1, 0, fn i, c -> f.(c, i) end)
  end
end

alias Glebe.Bytes

:rand.seed(:exsss, {1, 2, 3})
random = :erlang.list_to_binary(for _ <- 1..65_536, do: :rand.uniform(256) - 1)

text =
  1..2000
  |> Enum.map_join("\n", fn i -> "line #{i}\tsome words in a row, and a few more of them" end)
  |> binary_part(0, 65_536)

form = URI.encode_www_form(binary_part(text, 0, 30_000)) |> binary_part(0, 32_768)
key = <<0x37, 0xFA, 0x21, 0x3D>>

# {name, Glebe arguments, Elixir arguments, passes of the inner loop}
programs = [
  {"sum", [200_000], [200_000], 200_000},
  {"count", [200_000], [200_000], 200_000},
  {"fib", [24], [24], 150_049},
  {"collatz", [3000], [3000], 215_015},
  {"checksum", [%Bytes{data: random}], [random], 65_536},
  {"mask", [%Bytes{data: random}, %Bytes{data: key}], [random, key], 65_536},
  {"decode", [%Bytes{data: form}], [form], 32_768},
  {"words", [%Bytes{data: text}], [text], 65_536},
  {"sieve", [50_000], [50_000], 174_817},
  {"histogram", [%Bytes{data: random}], [random], 65_536},
  {"closures", [100_000], [100_000], 100_000}
]

{opts, names} = Enum.split_with(System.argv(), &String.contains?(&1, "="))

opts =
  Enum.map(opts, fn opt ->
    [key, value] = String.split(opt, "=", parts: 2)
    {String.to_atom(key), String.to_atom(value)}
  end)

programs = if names == [], do: programs, else: Enum.filter(programs, &(elem(&1, 0) in names))

IO.puts("options: #{inspect(opts)}")

IO.puts(
  Enum.join(
    ~w(program fuel fuel/pass metered_ns unmetered_ns elixir_ns metered/elixir unmetered/elixir),
    "\t"
  )
)

for {name, args, plain_args, passes} <- programs do
  row =
    Core.isolated(fn ->
      metered = Core.load(opts)
      unmetered = Core.load([fuel: false] ++ opts)
      {fuel, result} = Core.runner(metered, name, args).()
      expected = apply(Core.Plain, String.to_atom(name), plain_args)

      result =
        case result do
          %Bytes{data: data} -> data
          other -> other
        end

      if result != expected, do: raise("#{name}: Glebe and Elixir disagree")

      on = Core.time(Core.runner(metered, name, args))
      off = Core.time(Core.runner(unmetered, name, args))
      plain = Core.time(fn -> apply(Core.Plain, String.to_atom(name), plain_args) end)

      [
        name,
        fuel,
        Float.round(fuel / passes, 1),
        Core.ns(on, passes),
        Core.ns(off, passes),
        Core.ns(plain, passes),
        "#{Float.round(on / max(plain, 1), 1)}x",
        "#{Float.round(off / max(plain, 1), 1)}x"
      ]
    end)

  IO.puts(Enum.join(row, "\t"))
end
