# Counts the Erlang function calls one pass of a loop in bench/core.glebe
# makes, with :eprof.
#
#     heavy --budget 5m -- mix run bench/profile.exs <program> [key=value ...]
#
# Prints, for each function called at least once every ten passes, its
# calls per pass and its share of the profiled time, and then the
# reductions per pass of an unprofiled run. Each `key=value` is a compile
# option, as in bench/core.exs.

alias Glebe.{Bytes, Code, Heap, Turn, Value}

[name | opts] = System.argv()

opts =
  Enum.map(opts, fn opt ->
    [key, value] = String.split(opt, "=", parts: 2)
    {String.to_atom(key), String.to_atom(value)}
  end)

:rand.seed(:exsss, {1, 2, 3})
random = :erlang.list_to_binary(for _ <- 1..16_384, do: :rand.uniform(256) - 1)

text =
  1..500
  |> Enum.map_join("\n", fn i -> "line #{i}\tsome words in a row, and a few more of them" end)
  |> binary_part(0, 16_384)

form = URI.encode_www_form(binary_part(text, 0, 8000)) |> binary_part(0, 8192)

# {arguments, passes of the inner loop}
{args, passes} =
  case name do
    "sum" -> {[50_000], 50_000}
    "count" -> {[50_000], 50_000}
    "fib" -> {[20], 21_891}
    "collatz" -> {[1000], 59_542}
    "checksum" -> {[%Bytes{data: random}], 16_384}
    "mask" -> {[%Bytes{data: random}, %Bytes{data: <<1, 2, 3, 4>>}], 16_384}
    "decode" -> {[%Bytes{data: form}], 8192}
    "words" -> {[%Bytes{data: text}], 16_384}
    "sieve" -> {[20_000], 68_608}
    "histogram" -> {[%Bytes{data: random}], 16_384}
    "closures" -> {[50_000], 50_000}
  end

source = File.read!(Path.join(__DIR__, "core.glebe"))
{:ok, %{"main" => module}} = Glebe.load(%{"main" => source}, opts)
index = Map.fetch!(module.functions, name)
{args, heap} = Enum.map_reduce(args, Heap.new(), &Value.from_elixir/2)

run = fn ->
  Heap.scratch(fn ->
    Turn.run(heap, {}, 1_000_000_000_000, fn -> Code.call(module.hash, index, args) end)
  end)
end

run.()
{:reductions, before} = Process.info(self(), :reductions)
{us, {:ok, _, _, _, fuel}} = :timer.tc(run)
{:reductions, later} = Process.info(self(), :reductions)

Mix.ensure_application!(:tools)
:eprof.start()
:eprof.profile(run)
path = Path.join(System.tmp_dir!(), "glebe_profile_#{System.unique_integer([:positive])}")
:eprof.log(String.to_charlist(path))
:eprof.analyze(:total, sort: :time)
:eprof.stop()

rows =
  path
  |> File.read!()
  |> String.split("\n")
  |> Enum.flat_map(fn line ->
    case Regex.run(~r/^(\S+)\s+(\d+)\s+([\d.]+)\s+(\d+)\s+\[/, line) do
      [_, fun, calls, share, _us] -> [{fun, String.to_integer(calls), String.to_float(share)}]
      _ -> []
    end
  end)

File.rm(path)
total = rows |> Enum.map(&elem(&1, 1)) |> Enum.sum()

IO.puts("\n#{name} #{inspect(opts)}: #{passes} passes")
IO.puts("calls/pass\ttime%\tfunction")

for {fun, calls, share} <- Enum.reverse(rows), calls * 10 >= passes do
  IO.puts("#{Float.round(calls / passes, 2)}\t#{share}\t#{fun}")
end

IO.puts("#{Float.round(total / passes, 1)}\t100\tall functions")
IO.puts("fuel per pass: #{Float.round(fuel / passes, 1)}")
IO.puts("reductions per pass: #{Float.round((later - before) / passes, 1)}")
IO.puts("ns per pass, unprofiled: #{Float.round(us * 1000 / passes, 1)}")
