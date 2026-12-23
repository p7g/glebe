defmodule Glebe.EvalTest do
  use ExUnit.Case, async: true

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

    assert {:ok, [2, 4]} =
             Runtime.call(rt, console, {:run, "List.map(xs, fn(v) => v * 2)", %{"xs" => [1, 2]}})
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

  test "can't end its caller, use this or import a module nobody loaded", %{
    rt: rt,
    console: console
  } do
    for source <- ["exit()", "let f = exit\nf()"] do
      assert {:ok, {"eval", "code run by eval can't call exit"}} =
               Runtime.call(rt, console, {:try_run, source, %{}})
    end

    assert {:ok, true} = Runtime.call(rt, console, {:alive})

    assert {:ok, {"eval", "line 1, column 1: `this` is used only inside an actor"}} =
             Runtime.call(rt, console, {:try_run, "this", %{}})

    assert {:ok, {"eval", message}} =
             Runtime.call(rt, console, {:try_run, "import \"nowhere\"\n1", %{}})

    assert message == ~s(line 1, column 1: no module "nowhere" to import)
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

  test "code without lambdas leaves no module stored" do
    snippet = "n * #{System.unique_integer([:positive])}"
    {:ok, module} = Glebe.Eval.compile(snippet, ["n"])
    source = "fn main() { return eval(#{inspect(snippet)}, {\"n\": 2}) }"

    assert {:ok, _} = TestRun.call(source, "main")
    refute Code.registered?(module.hash)
  end

  test "a lambda made by eval can be called after eval returns" do
    snippet = "fn(v) => v * k + #{System.unique_integer([:positive])} * 0"
    {:ok, module} = Glebe.Eval.compile(snippet, ["k"])
    source = "fn main() {\nlet f = eval(#{inspect(snippet)}, {\"k\": 3})\nreturn f(2)\n}"

    assert {:ok, 6} = TestRun.call(source, "main")
    assert Code.registered?(module.hash)
  end

  test "eval inside eval reaches the built-in" do
    source = ~S|fn main() { return eval("eval(\"1 + x\", {\"x\": y})", {"y": 2}) }|
    assert {:ok, 3} = TestRun.call(source, "main")
  end

  test "repeated calls cost the same fuel" do
    source = ~S|fn main() { return eval("n * 2", {"n": 2}) }|
    assert {:ok, 4, fuel} = TestRun.fuel(source, "main")
    assert {:ok, 4, ^fuel} = TestRun.fuel(source, "main")
  end

  test "eval runs an edit whose text is written as it is" do
    source = ~S'''
    let old = """  let s = "a~b^c\n"
      return s // done"""
    let new = """  return "a~b^c\n""" + "\""
    String.replace(text, old, new)
    '''

    text = ~S'''
    fn f() {
      let s = "a~b^c\n"
      return s // done
    }
    '''

    assert {:ok, edited, _fuel} =
             TestRun.fuel(
               "fn main(source, text) { return eval(source, {\"text\": text}) }",
               "main",
               [
                 source,
                 text
               ]
             )

    assert edited == ~S'''
           fn f() {
             return "a~b^c\n"
           }
           '''
  end
end
