# Measures starting an isolated runtime (`Glebe.Runtimes`) with the
# guest code of an agent, such as hearth's:
#
#     heavy --budget 5m -- mix run bench/runtimes.exs [path/to/guest]
#
# The path holds `.glebe` files, read as the sources of one load. The
# default is `../hearth/priv/guest` beside this checkout.
#
# A cold start compiles the code. A warm one loads the same sources
# again, which Glebe's load cache answers without compiling. Each line
# gives the median and the fastest of the runs, in milliseconds.

defmodule RuntimesBench do
  alias Glebe.{Code, Runtime, Runtimes}

  @runs 25

  @holder """
  import "glebe/runtimes"

  actor Holder {
    on start(runtimes, sources) {
      let rt = Runtimes.start(runtimes, sources, nil)
      return rt
    }

    on start_spawn_stop(runtimes, sources, name) {
      let rt = Runtimes.start(runtimes, sources, nil)
      Runtimes.spawn(rt, name)
      Runtimes.stop(rt)
    }
  }
  """

  def run(dir) do
    sources =
      for file <- Path.wildcard(Path.join(dir, "**/*.glebe")), into: %{} do
        {Path.rootname(Path.relative_to(file, dir)), File.read!(file)}
      end

    IO.puts("#{map_size(sources)} modules, #{sources |> Map.values() |> Enum.map(&byte_size/1) |> Enum.sum()} bytes, from #{dir}")

    {:ok, rt} = Runtime.start_link()
    {:ok, _} = Code.load(rt, %{"holder" => @holder})
    {:ok, runtimes} = Runtimes.start(rt)
    {:ok, holder, _} = Runtime.spawn_root(rt, "holder.Holder")
    top = top_actor(sources)

    measure("elixir: Runtime.start + Code.load, cold", fn i ->
      {:ok, child} = Runtime.start()
      {:ok, _} = Code.load(child, fresh(sources, i))
      Runtime.stop(child)
    end)

    measure("elixir: Runtime.start + Code.load, warm", fn _ ->
      {:ok, child} = Runtime.start()
      {:ok, _} = Code.load(child, sources)
      Runtime.stop(child)
    end)

    measure("guest: Runtimes.start, cold", fn i ->
      {:ok, _} = Runtime.call(rt, holder, {:start, runtimes, fresh(sources, i + 1000)})
    end)

    measure("guest: Runtimes.start, warm", fn _ ->
      {:ok, _} = Runtime.call(rt, holder, {:start, runtimes, sources})
    end)

    measure("guest: start, spawn #{top} and stop, warm", fn _ ->
      {:ok, nil} = Runtime.call(rt, holder, {:start_spawn_stop, runtimes, sources, top})
    end)
  end

  # Returns `sources` with a comment that makes them a load the cache
  # hasn't seen.
  defp fresh(sources, i) do
    {path, source} = Enum.min(sources)
    Map.put(sources, path, source <> "\n// run #{i} #{System.unique_integer()}\n")
  end

  # Returns the first actor definition name in the sources, preferring
  # hearth's root.
  defp top_actor(sources) do
    if Map.has_key?(sources, "root") do
      "root.Root"
    else
      {path, source} = Enum.min(sources)
      [_, name] = Regex.run(~r/actor (\w+)/, source)
      "#{path}.#{name}"
    end
  end

  defp measure(label, fun) do
    times =
      for i <- 1..@runs do
        {us, _} = :timer.tc(fn -> fun.(i) end)
        us / 1000
      end

    sorted = Enum.sort(times)
    median = Enum.at(sorted, div(@runs, 2))
    IO.puts("#{label}\tmedian #{Float.round(median, 2)} ms\tfastest #{Float.round(hd(sorted), 2)} ms")
  end
end

dir =
  case System.argv() do
    [dir | _] -> dir
    [] -> Path.expand("../../hearth/priv/guest", __DIR__)
  end

RuntimesBench.run(dir)
