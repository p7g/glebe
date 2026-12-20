defmodule Glebe.UpgradeTest do
  # Not async: one test runs a collection pass, which erases every module
  # no actor refers to.
  use ExUnit.Case, async: false

  alias Glebe.{Code, Runtime}

  @v1 """
  fn bye() { exit() }

  actor Counter {
    count = 0
    hook = fn(r) { return call(r, (:get,)) }

    on get() { return this.count }
    on set(n) { this.count = n }
  }
  """

  @owner """
  import "count"

  actor Owner {
    child = nil
    control = nil

    on start() {
      let c, k = spawn(Count.Counter)
      this.child = c
      this.control = k
    }

    on set(n) { call(this.child, (:set, n)) }
    on get() { return call(this.child, (:get,)) }

    on upgrade(params) {
      try {
        return call(this.control, (:upgrade, params))
      } catch err {
        return (err["kind"], err["message"])
      }
    }
  }
  """

  setup do
    {:ok, rt} = Runtime.start_link()
    {:ok, versions} = Code.load(rt, %{"count" => @v1})
    {:ok, counter, control} = Runtime.spawn_root(rt, "count.Counter")
    :ok = Runtime.call(rt, counter, {:set, 4}) |> then(fn {:ok, nil} -> :ok end)
    %{rt: rt, counter: counter, control: control, v1: versions["count"]}
  end

  defp load(c, source), do: {:ok, _} = Code.load(c.rt, %{"count" => source})

  defp upgrade(c, params \\ %{}), do: Runtime.upgrade(c.rt, c.control, params)

  defp failed(c, params \\ %{}) do
    assert {:error, %{"kind" => "upgrade_failed", "message" => message}} = upgrade(c, params)
    message
  end

  test "fields with the same name carry over, new ones start at their initial value", c do
    load(c, """
    actor Counter {
      count = 0
      label = "c"
      on get() { return (this.count, this.label) }
    }
    """)

    assert {:ok, nil} = upgrade(c)
    assert {:ok, {4, "c"}} = Runtime.call(c.rt, c.counter, {:get})
  end

  test "describe shows the handlers of the version an upgrade moved to", c do
    load(c, """
    actor Counter {
      count = 0
      on get() { return this.count }
      on reset() { this.count = 0 }
    }
    """)

    names = fn ->
      {:ok, d} = Glebe.Describe.reference(c.counter.pid, c.counter.gates)
      Enum.map(d["handlers"], & &1["name"])
    end

    assert "set" in names.()
    assert {:ok, nil} = upgrade(c)
    assert names.() == ["get", "reset"]
  end

  test "an upgrade to the running version does nothing", c do
    assert {:ok, nil} = upgrade(c)
    assert {:ok, 4} = Runtime.call(c.rt, c.counter, {:get})
  end

  test "migrations chain, each step with the same parameters", c do
    load(c, """
    actor Counter {
      version 3
      total = 0
      step = 1

      migrate(1, old, params) { return {"total": old["count"] * params["k"]} }
      migrate(2, old, params) { return {"total": old["total"] + params["k"], "step": 2} }

      on get() { return (this.total, this.step) }
    }
    """)

    assert {:ok, nil} = upgrade(c, %{"k" => 3})
    assert {:ok, {15, 2}} = Runtime.call(c.rt, c.counter, {:get})
  end

  test "a step with no migration passes the map on, and unknown keys are dropped", c do
    load(c, """
    actor Counter {
      version 2
      n = 7
      on get() { return this.n }
    }
    """)

    assert {:ok, nil} = upgrade(c)
    assert {:ok, 7} = Runtime.call(c.rt, c.counter, {:get})
  end

  test "a migration that raises leaves the version and fields as they were", c do
    load(c, """
    actor Counter {
      version 2
      count = 0
      migrate(1, old, params) {
        raise {"kind": "bad", "message": string(old["count"] + 1)}
      }
      on get() { return 99 }
    }
    """)

    assert failed(c) == "the migration raised bad: 5"
    assert {:ok, nil} = Runtime.call(c.rt, c.counter, {:set, 6})
    assert {:ok, 6} = Runtime.call(c.rt, c.counter, {:get})
  end

  test "a migration that returns a key naming no field fails", c do
    load(c, """
    actor Counter {
      version 2
      count = 0
      migrate(1, old, params) { return {"cuont": 1} }
      on get() { return this.count }
    }
    """)

    assert failed(c) == ~s(the migration returned the key "cuont", which names no field)

    load(c, """
    actor Counter {
      version 2
      count = 0
      migrate(1, old, params) { return [1] }
      on get() { return this.count }
    }
    """)

    assert failed(c) == "the migration from version 1 returned a list, not a map"
    assert {:ok, 4} = Runtime.call(c.rt, c.counter, {:get})
  end

  test "effects raise in a migration, also through functions and lambdas it calls", c do
    load(c, """
    fn bye() { exit() }

    actor Counter {
      version 2
      count = 0
      migrate(1, old, params) {
        if params["how"] == "lambda" {
          old["hook"](params["r"])
        } else {
          bye()
        }
        return old
      }
      on get() { return this.count }
    }
    """)

    assert failed(c, %{"how" => "lambda", "r" => c.counter}) ==
             "a migration can't use call, even through a function it calls"

    assert failed(c, %{"how" => "function"}) ==
             "a migration can't use exit, even through a function it calls"

    assert {:ok, 4} = Runtime.call(c.rt, c.counter, {:get})
  end

  test "an upgrade to a lower schema version fails", c do
    load(c, """
    actor Counter {
      version 2
      count = 0
      on get() { return this.count }
    }
    """)

    assert {:ok, nil} = upgrade(c)
    load(c, @v1)
    assert failed(c) == "count.Counter has schema version 1 in the registry, lower than 2"
  end

  test "an upgrade fails when the registered module no longer defines the actor", c do
    load(c, "actor Other {}")
    assert failed(c) == "the registered module count no longer defines Counter"
    assert {:ok, 4} = Runtime.call(c.rt, c.counter, {:get})
  end

  test "an upgrade waits behind earlier messages", c do
    load(c, """
    actor Counter {
      version 2
      count = 0
      migrate(1, old, params) { return {"count": old["count"] * 10} }
      on get() { return this.count }
    }
    """)

    for n <- 1..50, do: :ok = Runtime.send(c.rt, c.counter, {:set, n})
    assert {:ok, nil} = upgrade(c)
    assert {:ok, 500} = Runtime.call(c.rt, c.counter, {:get})
  end

  test "after an upgrade, a missing handler names the running version", c do
    {:ok, %{"count" => v2}} =
      load(c, """
      actor Counter {
        count = 0
        on get() { return this.count }
      }
      """)

    assert {:ok, nil} = upgrade(c)
    short = v2 |> binary_part(0, 4) |> Base.encode16(case: :lower)

    assert {:error, %{"kind" => "no_handler", "message" => message}} =
             Runtime.call(c.rt, c.counter, {:set, 1})

    assert message == "Counter (version #{short}) has no handler set"
  end

  test "an owner upgrades its child through the control capability", c do
    {:ok, _} = Code.load(c.rt, %{"owner" => @owner})
    {:ok, owner, _} = Runtime.spawn_root(c.rt, "owner.Owner")
    {:ok, nil} = Runtime.call(c.rt, owner, {:start})
    {:ok, nil} = Runtime.call(c.rt, owner, {:set, 2})

    load(c, """
    actor Counter {
      version 2
      count = 0
      migrate(1, old, params) { return {"count": old["count"] + params["add"]} }
      on get() { return this.count }
    }
    """)

    assert {:ok, nil} = Runtime.call(c.rt, owner, {:upgrade, %{"add" => 40}})
    assert {:ok, 42} = Runtime.call(c.rt, owner, {:get})
    load(c, @v1)

    assert {:ok,
            {"upgrade_failed", "count.Counter has schema version 1 in the registry, lower than 2"}} =
             Runtime.call(c.rt, owner, {:upgrade, %{}})
  end

  test "the old version is erased after the last actor on it upgrades", c do
    load(c, """
    actor Counter {
      count = 0
      on get() { return this.count }
    }
    """)

    Code.collect()
    assert stored?(c.v1)

    assert {:ok, nil} = upgrade(c)
    Code.collect()
    refute stored?(c.v1)
  end

  defp stored?(hash), do: :persistent_term.get({Glebe.Code, hash}, nil) != nil
end
