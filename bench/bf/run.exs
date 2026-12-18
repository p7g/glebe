# Runs a bf program in four interpreters and prints each one's time and
# output checksum:
#
#   * elixir: kostya/benchmarks' bf.ex, with its tape in the same process.
#   * genserver: bf_genserver.ex, whose tape is a GenServer.
#   * glebe: bf.glebe, one actor.
#   * glebe_actor: bf_actor.glebe, whose tape is a second actor.
#
# Run it as
#
#     heavy --budget 30m -- flox activate -d . -- mix run bench/bf/run.exs [program] [variants]
#
# where `program` is a path to a .b file or "hello" (the default), and
# `variants` is a comma-separated list of the names above (default all).

dir = Path.dirname(__ENV__.file)

# bf.ex runs its benchmark when loaded, so load it without that line.
bf = File.read!(Path.join(dir, "bf.ex"))
Code.eval_string(String.replace(bf, ~r/^Benchmark\.run\(\)\s*$/m, ""), [], file: "bf.ex")
Code.require_file(Path.join(dir, "bf_genserver.ex"))

hello = """
++++++++[>++++[>++>+++>+++>+<<<<-]>+>+>->>+[<]<-]>>.>
---.+++++++..+++.>>.<-.<.+++.------.--------.>>+.>++.
"""

{source, variants} =
  case System.argv() do
    [] -> {hello, nil}
    [program] -> {program, nil}
    [program, variants] -> {program, String.split(variants, ",")}
  end

source = if source in ["hello", hello], do: hello, else: File.read!(source)
variants = variants || ~w(elixir genserver glebe glebe_actor)

limits = %{fuel: 1_000_000_000_000, watchdog: 24 * 3600 * 1000}

glebe = fn file ->
  {:ok, %{"main" => module}} = Glebe.load(%{"main" => File.read!(Path.join(dir, file))})

  fn ->
    {:ok, pid} = Glebe.Actor.start(module, "Interpreter", limits)
    {:ok, checksum} = Glebe.Actor.call(pid, {:run, source})
    Glebe.Actor.stop(pid)
    checksum
  end
end

runs = %{
  "elixir" => fn ->
    {_tape, p} = BF.run(BF.parse(source), BF.Tape.init(), struct!(Printer, quiet: true))
    Printer.get_checksum(p)
  end,
  "genserver" => fn ->
    {:ok, tape} = BFServer.Tape.start()
    p = BFServer.run(BF.parse(source), tape, struct!(Printer, quiet: true))
    GenServer.stop(tape)
    Printer.get_checksum(p)
  end,
  "glebe" => glebe.("bf.glebe"),
  "glebe_actor" => glebe.("bf_actor.glebe")
}

IO.puts(Enum.join(~w(variant ms checksum), "\t"))

for name <- variants do
  run = Map.fetch!(runs, name)
  {us, checksum} = :timer.tc(run)
  IO.puts(Enum.join([name, div(us, 1000), checksum], "\t"))
end
