defmodule Glebe.EvalTest do
  # Not async: a test counts calls of Glebe.Eval.compile/2 node-wide.
  use ExUnit.Case, async: false

  alias Glebe.{Code, Runtime, Store, TestRun}

  @source """
  actor Console {
    count = 0

    on run(source, bindings) {
      return eval(source, bindings)
    }

    on try_run(source, bindings) {
      try {
        return eval(source, bindings)
      } catch e {
        return (e["kind"], e["message"])
      }
    }

    // Changes a field, then runs code that never ends.
    on bump_then_spin() {
      this.count += 1
      eval("while true {}", {})
    }

    on count() {
      return this.count
    }

    on alive() {
      return true
    }
  }
  """

  setup do
    {:ok, rt} = Runtime.start_link()
    {:ok, _} = Code.load(rt, %{"console" => @source})
    {:ok, console, _} = Runtime.spawn_root(rt, "console.Console", limits: [fuel: 200_000])
    %{rt: rt, console: console}
  end

  test "returns the last expression's value", %{rt: rt, console: console} do
    assert {:ok, 7} = Runtime.call(rt, console, {:run, "let y = x * 2\ny + 1", %{"x" => 3}})
    assert {:ok, 3} = Runtime.call(rt, console, {:run, "return 3\n4", %{}})
    assert {:ok, nil} = Runtime.call(rt, console, {:run, "let a = 1", %{}})
    assert {:ok, [2, 4]} = Runtime.call(rt, console, {:run, "List.map(xs, fn(v) => v * 2)", %{"xs" => [1, 2]}})
  end

  test "a binding's reference works inside eval", %{rt: rt, console: console} do
    {:ok, store} = Store.start(rt, Store.Memory)
    source = "import \"glebe/store\"\nStore.put(s, \"k\", 5)\ncall(s, (:get, \"k\"))"
    assert {:ok, 5} = Runtime.call(rt, console, {:run, source, %{"s" => store}})
    assert {:ok, 5} = Runtime.call(rt, store, {:get, "k"})
  end

  test "a name not in bindings fails to check", %{rt: rt, console: console} do
    assert {:ok, {"eval", "line 1, column 5: nope is not defined"}} =
             Runtime.call(rt, console, {:try_run, "1 + nope", %{}})

    assert {:ok, {"eval", "line 1, column 4: unexpected end of source"}} =
             Runtime.call(rt, console, {:try_run, "1 +", %{}})
  end

  test "can't end its caller, use this or import a loaded module", %{rt: rt, console: console} do
    for source <- ["exit()", "let f = exit\nf()"] do
      assert {:ok, {"eval", "code run by eval can't call exit"}} =
               Runtime.call(rt, console, {:try_run, source, %{}})
    end

    assert {:ok, true} = Runtime.call(rt, console, {:alive})

    assert {:ok, {"eval", "line 1, column 1: `this` is used only inside an actor"}} =
             Runtime.call(rt, console, {:try_run, "this", %{}})

    assert {:ok, {"eval", message}} =
             Runtime.call(rt, console, {:try_run, "import \"console\"\n1", %{}})

    assert message =~ "eval can import only the standard library"
  end

  test "refuses bindings that aren't a map of lowercase names", %{rt: rt, console: console} do
    assert {:ok, {"type", _}} = Runtime.call(rt, console, {:try_run, "1", [1]})

    assert {:ok, {"type", ~s|eval's binding names must be lowercase names, not "X"|}} =
             Runtime.call(rt, console, {:try_run, "1", %{"X" => 1}})
  end

  test "running out of fuel inside eval rolls back the caller's turn",
       %{rt: rt, console: console} do
    assert {:error, %{"kind" => "fuel"}} = Runtime.call(rt, console, {:bump_then_spin})
    assert {:ok, 0} = Runtime.call(rt, console, {:count})
  end

  test "a repeated source compiles once, and costs the same fuel each time" do
    source = "fn main() { return eval(\"n * #{System.unique_integer([:positive])}\", {\"n\": 2}) }"
    :erlang.trace_pattern({Glebe.Eval, :compile, 2}, true, [:call_count])

    try do
      assert {:ok, _, first} = TestRun.fuel(source, "main")
      assert {:ok, _, second} = TestRun.fuel(source, "main")
      assert first == second
      assert {:call_count, 1} = :erlang.trace_info({Glebe.Eval, :compile, 2}, :call_count)
    after
      :erlang.trace_pattern({Glebe.Eval, :compile, 2}, false, [:call_count])
    end
  end

  test "a source that fails to check is cached too" do
    source = "fn main() { return eval(\"nope#{System.unique_integer([:positive])}\", {}) }"
    :erlang.trace_pattern({Glebe.Eval, :compile, 2}, true, [:call_count])

    try do
      assert {:error, %{"kind" => "eval"}} = TestRun.call(source, "main")
      assert {:error, %{"kind" => "eval"}} = TestRun.call(source, "main")
      assert {:call_count, 1} = :erlang.trace_info({Glebe.Eval, :compile, 2}, :call_count)
    after
      :erlang.trace_pattern({Glebe.Eval, :compile, 2}, false, [:call_count])
    end
  end
end
