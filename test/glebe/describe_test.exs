defmodule Glebe.DescribeTest do
  use ExUnit.Case, async: true

  alias Glebe.{Code, Runtime, Store, Syntax, Version}

  @tasks """
  /// Keeps a list of tasks.
  /// Each task has a title.
  actor TaskList {
    tasks = []

    /// Adds a task titled `title`.
    on add(title, tags) {
      List.push(this.tasks, title)
    }

    on count() {
      return List.len(this.tasks)
    }

    /// Not shown.
    on _reset() {
      this.tasks = []
    }

    /// Helpers aren't handlers.
    fn helper() {}
  }

  actor Spinner {
    on spin() {
      let i = 0
      while true {
        i += 1
      }
    }
  }

  actor Explorer {
    on describe_it(target) {
      return describe(target)
    }

    on try_describe(target) {
      try {
        return describe(target)
      } catch e {
        return e["kind"]
      }
    }

    on definition() {
      return describe(TaskList)
    }

    on spawn_and_describe() {
      let ref, control = spawn(TaskList)
      let r, revoke = revocable(ref)
      let before = describe(r)["name"]
      call(revoke, (:revoke,))
      let after = ""
      try {
        describe(r)
      } catch e {
        after = e["kind"]
      }
      return (before, describe(control)["name"], describe(revoke)["name"], after)
    }

    on stopped() {
      let ref, control = spawn(TaskList)
      call(control, (:stop,))
      call(control, (:limits, {}))
      return 1
    }

    on scope(a, store) {
      let b = "two"
      let result = nil
      for item in [1] {
        let inner = (item,)
        result = bindings()
      }
      return result
    }

    on in_lambda(x) {
      let y = 2
      let f = fn() => bindings()
      return f()
    }

    on shadowed(x) {
      if true {
        let x = "inner"
        return bindings()
      }
    }
  }
  """

  setup do
    test = self()
    {:ok, rt} = Runtime.start_link(on_error: &Kernel.send(test, {:glebe_event, &1}))
    {:ok, _} = Code.load(rt, %{"tasks" => @tasks})
    {:ok, explorer, _} = Runtime.spawn_root(rt, "tasks.Explorer")
    %{rt: rt, explorer: explorer}
  end

  @task_list %{
    "name" => "TaskList",
    "module" => "tasks",
    "doc" => "Keeps a list of tasks.\nEach task has a title.",
    "handlers" => [
      %{"name" => "add", "params" => ["title", "tags"], "doc" => "Adds a task titled `title`."},
      %{"name" => "count", "params" => [], "doc" => nil}
    ]
  }

  describe "doc comments" do
    test "attach to the definition on the next line" do
      source = """
      /// A.
      /// B.
      fn f() {}
      let x = 1 /// a comment after code
      fn g() {}

      /// Separated by a blank line.

      fn h() {}
      ////// a banner
      fn i() {}
      /// Before a constant.
      let C = 1
      """

      assert {:ok, _body, docs} = Syntax.parse_documented(source)
      assert docs == %{{:fn, "f"} => "A.\nB."}
    end

    test "change the version hash, unlike plain comments" do
      hash = fn source ->
        {:ok, %{"m" => m}} = Glebe.Check.run(%{"m" => source})
        m.hash
      end

      plain = hash.("fn f() {}")
      assert hash.("// note\nfn f() {}") == plain
      assert hash.("/// Does f.\nfn f() {}") != plain
      assert hash.("/// Does f.\nfn f() {}") != hash.("/// Does g.\nfn f() {}")
    end

    test "leave the hash of a module without them as it was" do
      {:ok, body} = Syntax.parse("fn f() {}")
      assert Version.hash(body, []) == Version.hash(body, [], %{})
    end
  end

  describe "describe" do
    test "returns a definition's name, doc and handlers", %{rt: rt, explorer: explorer} do
      assert Runtime.call(rt, explorer, {:definition}) == {:ok, @task_list}
    end

    test "describes the actor a reference reaches", %{rt: rt, explorer: explorer} do
      {:ok, tasks, _} = Runtime.spawn_root(rt, "tasks.TaskList")
      assert Runtime.call(rt, explorer, {:describe_it, tasks}) == {:ok, @task_list}
    end

    test "describes control capabilities and revokers, and refuses revoked references",
         %{rt: rt, explorer: explorer} do
      assert {:ok, {"TaskList", "control", "revoker", "revoked"}} =
               Runtime.call(rt, explorer, {:spawn_and_describe})

      {:ok, _tasks, control} = Runtime.spawn_root(rt, "tasks.TaskList")
      {:ok, description} = Runtime.call(rt, explorer, {:describe_it, control})
      assert Enum.map(description["handlers"], & &1["name"]) == ["stop", "limits"]
    end

    test "raises stopped for an actor that has ended", %{rt: rt, explorer: explorer} do
      {:ok, tasks, control} = Runtime.spawn_root(rt, "tasks.TaskList")
      ref = Process.monitor(tasks.pid)
      {:ok, nil} = Runtime.call(rt, control, {:stop})
      assert_receive {:DOWN, ^ref, :process, _, _}
      assert {:ok, "stopped"} = Runtime.call(rt, explorer, {:try_describe, tasks})
      assert {:ok, "type"} = Runtime.call(rt, explorer, {:try_describe, 1})
    end

    test "describes native actors", %{rt: rt, explorer: explorer} do
      {:ok, store} = Store.start(rt, Store.Memory)
      {:ok, description} = Runtime.call(rt, explorer, {:describe_it, store})
      assert description["name"] == "Store"
      assert description["module"] == "Glebe.Store"

      assert Enum.map(description["handlers"], & &1["name"]) ==
               ["get", "put", "delete", "keys", "scope"]

      # A scope is the same store, through a facet.
      {:ok, scoped} = Runtime.call(rt, store, {:scope, "a/"})
      assert {:ok, %{"name" => "Store"}} = Runtime.call(rt, explorer, {:describe_it, scoped})

      {:ok, plain} = Glebe.Native.start(rt, __MODULE__.Plain)

      assert Runtime.call(rt, explorer, {:describe_it, plain}) ==
               {:ok,
                %{
                  "name" => "Plain",
                  "module" => "Glebe.DescribeTest.Plain",
                  "doc" => nil,
                  "handlers" => []
                }}
    end

    test "answers while the actor runs a long turn", %{rt: rt, explorer: explorer} do
      {:ok, spinner, _} =
        Runtime.spawn_root(rt, "tasks.Spinner", limits: [fuel: 1_000_000_000_000])

      :ok = Runtime.send(rt, spinner, {:spin})
      # Let the turn start.
      Process.sleep(20)
      assert {:status, status} = Process.info(spinner.pid, :status)
      assert status in [:running, :runnable]

      {micros, result} =
        :timer.tc(fn -> Runtime.call(rt, explorer, {:describe_it, spinner}) end)

      assert {:ok, %{"name" => "Spinner"}} = result
      assert micros < 500_000
    end
  end

  describe "bindings" do
    test "maps each local in scope to its type", %{rt: rt, explorer: explorer} do
      {:ok, store} = Store.start(rt, Store.Memory)

      assert Runtime.call(rt, explorer, {:scope, 1, store}) ==
               {:ok,
                %{
                  "a" => %{"type" => "int"},
                  "b" => %{"type" => "string"},
                  "inner" => %{"type" => "tuple"},
                  "item" => %{"type" => "int"},
                  "result" => %{"type" => "nil"},
                  "store" => %{"type" => "reference", "definition" => "Store"}
                }}
    end

    test "inside a lambda, includes the locals it captures", %{rt: rt, explorer: explorer} do
      # `f` is declared after its value, so the lambda can't see it.
      assert Runtime.call(rt, explorer, {:in_lambda, 1}) ==
               {:ok, %{"x" => %{"type" => "int"}, "y" => %{"type" => "int"}}}
    end

    test "gives the innermost of two locals with one name", %{rt: rt, explorer: explorer} do
      assert {:ok, %{"x" => %{"type" => "string"}}} = Runtime.call(rt, explorer, {:shadowed, 1})
    end
  end

  defmodule Plain do
    @behaviour Glebe.Native
    @impl true
    def init(_opts), do: {:ok, nil}
    @impl true
    def handle_message(_msg, _from, state), do: {:reply, nil, state}
  end
end
