defmodule Experiments.StyleTest do
  use ExUnit.Case, async: true

  alias Experiments.Style.{Checks, Measure, Records, Runner, Tasks}

  test "the reference answers pass every check" do
    for task <- Tasks.ids(), style <- styles(task) do
      failed = task |> Checks.run(Tasks.reference(task), style) |> Enum.reject(& &1.passed)
      assert failed == [], "#{task} #{style}: #{inspect(failed)}"
    end

    assert Checks.fresh_desk(Tasks.reference("desk")).passed
  end

  defp styles("desk"), do: ["actor_style", "module_style"]
  defp styles(_), do: [nil]

  test "the desk's checks fail on the code without teams" do
    old = Tasks.existing("actor_style")
    refute Enum.any?(Checks.run("desk", old, "actor_style"), & &1.passed)
  end

  test "the guidance's examples load" do
    for name <- ["examples", "records"] do
      blocks = Regex.scan(~r/```\n\/\/ (\w+)\.glebe\n(.*?)```/s, Tasks.guidance(name))
      assert length(blocks) == 3
      sources = Map.new(blocks, fn [_, path, source] -> {path, Records.translate(source)} end)

      # The guidance leaves out the actor the last example starts.
      download = """
      fn start(url) { return url }
      fn progress(download) { return 0 }
      """

      assert {:ok, _} = Glebe.compile(Map.put(sources, "download", download))
    end
  end

  test "each version adds only its own text to the rules" do
    assert Runner.system("B") == Runner.system("A") <> "\n\n" <> Tasks.guidance("examples")
    refute Runner.system("A") =~ "How to lay out"
    assert Runner.system("A") =~ "`List.find(list, f)`"
    assert Runner.system("A") =~ "`Map.get("
  end

  test "records become maps" do
    source = """
    /// A job.
    record Job {
      id, state = "a, }"
      tags = []
    }
    fn f(job) {
      job.state = this.jobs[1].tags.x + Map.len(job.tags) + "job.state"
      for i in 0..job.id { }
    }
    """

    assert Records.translate(source) =~
             ~s(fn Job(id\) {\n  return {"id": id, "state": "a, }", "tags": []}\n})

    assert Records.translate(source) =~
             ~s(job["state"] = this.jobs[1]["tags"]["x"] + Map.len(job["tags"]\) + "job.state")

    assert Records.translate(source) =~ ~s(0..job["id"])
  end

  test "messages are raw unless the actor's own module wraps them" do
    counter = """
    actor Counter {
      n = 0
      on add(n) { this.n += n }
      on again() { send(this, (:add, 1), nil) }
    }
    fn add(counter, n) { call(counter, (:add, n)) }
    """

    app = """
    import "counter"
    actor App {
      c = nil
      on initialize() { this.c = spawn(Counter.Counter)[0] }
      on one() { Counter.add(this.c, 1) }
      on two(host, backend) {
        call(this.c, (:add, 2))
        call(backend, (:add, 2))
        call(host, (:notify, 2))
        ask(this.c, (:add, 3))
      }
      fn ask(ref, msg) { return call(ref, msg) }
    }
    """

    assert %{raw: 2, wrapped: 1, wrapper_calls: 1} =
             Measure.run(%{"counter" => counter, "app" => app})
  end

  test "keys that come later and Map.get on the program's own keys are counted" do
    source = """
    fn new(id) { return {"id": id, "state": "waiting"} }
    fn fail(job, why) { job["error"] = why }
    fn show(job, opts) {
      if Map.get(job, "error") { raise {"kind": "x", "message": Map.get(opts, "limit")} }
      return job["state"]
    }
    """

    assert %{map_get_own: 1, late_keys: ["error"], record_modules: 1, functions_outside: 3} =
             Measure.run(%{"job" => source})
  end
end
