# Measures what compiling a module costs with each back end.
#
#     heavy --budget 10m -- mix run bench/compile_time.exs [dir ...]
#
# Compiles bench/core.glebe, bench/bf/bf.glebe and the workloads, and then
# the `.glebe` files of each `dir` together as one load, as a host loads
# its guest code. Each timing is the median of five compiles of a source
# changed by one constant, so nothing is compiled twice.

defmodule CompileTime do
  @runs 5

  def median(list), do: list |> Enum.sort() |> Enum.at(div(length(list), 2))

  # Returns `sources` with a constant added to each module, so the modules
  # get new version hashes.
  def vary(sources) do
    k = System.unique_integer([:positive])
    Map.new(sources, fn {path, text} -> {path, text <> "\nlet BENCH_VARIANT_#{k} = #{k}\n"} end)
  end

  def measure(label, sources) do
    bytes = sources |> Map.values() |> Enum.map(&byte_size/1) |> Enum.sum()

    runs =
      for _ <- 1..@runs do
        varied = vary(sources)
        {check, {:ok, checked}} = :timer.tc(fn -> Glebe.Check.run(varied) end)
        {closures, _} = :timer.tc(fn -> Glebe.Compile.run(checked) end)
        flush()
        {beam, _} = :timer.tc(fn -> Glebe.Compile.run(checked, backend: :beam) end)
        stats = flush()
        sum = fn i -> stats |> Enum.map(&elem(&1, i)) |> Enum.sum() end
        {check, closures, beam, sum.(2), sum.(3), sum.(4), sum.(5), length(stats)}
      end

    col = fn i -> runs |> Enum.map(&elem(&1, i)) |> median() end
    ms = fn us -> Float.round(us / 1000, 2) end

    IO.puts(
      Enum.join(
        [
          label,
          col.(7),
          bytes,
          ms.(col.(0)),
          ms.(col.(1)),
          ms.(col.(2)),
          ms.(col.(3)),
          ms.(col.(4)),
          ms.(col.(5)),
          col.(6)
        ],
        "\t"
      )
    )
  end

  defp flush do
    receive do
      {:glebe_beam_stats, _, _, _, _, _} = stats -> [stats | flush()]
    after
      0 -> []
    end
  end
end

Application.put_env(:glebe, :beam_stats, true)
dir = __DIR__

IO.puts(
  Enum.join(
    ~w(sources modules source_bytes check_ms closures_ms beam_ms forms_ms erl_compile_ms load_ms beam_bytes),
    "\t"
  )
)

singles =
  [Path.join(dir, "core.glebe"), Path.join(dir, "bf/bf.glebe")] ++
    Path.wildcard(Path.join(dir, "workloads/*.glebe"))

for file <- singles do
  CompileTime.measure(Path.basename(file), %{"main" => File.read!(file)})
end

for guest <- System.argv() do
  sources =
    for file <- Path.wildcard(Path.join(guest, "**/*.glebe")), into: %{} do
      {file |> Path.relative_to(guest) |> Path.rootname(), File.read!(file)}
    end

  CompileTime.measure(guest, sources)
end
