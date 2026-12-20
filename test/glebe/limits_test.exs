defmodule Glebe.LimitsTest do
  use ExUnit.Case, async: true

  alias Glebe.Actor

  @source """
  actor Worker {
    items = []

    on spin(n) {
      let total = 0
      for i in 0..n { total = total + i }
      return total
    }

    on grow(n) {
      for i in 0..n { List.push(this.items, i) }
    }

    on quit() {
      exit()
    }
  }

  actor Parent {
    children = []

    on child(limits) {
      try {
        let child = spawn(Worker, limits)[0]
        List.push(this.children, child)
        return child
      } catch e {
        return (e["kind"], e["message"])
      }
    }

    on parent(limits) {
      try {
        let child = spawn(Parent, limits)[0]
        List.push(this.children, child)
        return child
      } catch e {
        return (e["kind"], e["message"])
      }
    }

    on ask(i, msg) {
      try {
        return call(this.children[i], msg)
      } catch e {
        return e["kind"]
      }
    }

    // Asks child `i`, a Parent, to spawn a Worker.
    on grandchild(i, limits) {
      return call(this.children[i], (:child, limits))
    }
  }
  """

  setup do
    {:ok, modules} = Glebe.load(%{"main" => @source})
    %{module: modules["main"]}
  end

  defp start(module, limits) do
    {:ok, pid} = Actor.start(module, "Parent", limits, errors: self())
    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    pid
  end

  defp spawned?({:ok, %Glebe.Ref{pid: pid, gates: []}}) when is_pid(pid), do: true
  defp spawned?(_), do: false

  defp pid_of({:ok, %Glebe.Ref{pid: pid, gates: []}}), do: pid

  # Retries `fun` until it returns a truthy value, because the census
  # counts an ended actor out shortly after it ends.
  defp eventually(fun, tries \\ 50) do
    cond do
      result = fun.() -> result
      tries == 0 -> flunk("never happened")
      true -> Process.sleep(10) && eventually(fun, tries - 1)
    end
  end

  describe "spawn's limits" do
    test "lower the child's fuel", %{module: m} do
      p = start(m, fuel: 100_000)
      assert spawned?(Actor.call(p, {:child, %{"fuel" => 1_000}}))
      assert Actor.call(p, {:ask, 0, {:spin, 10_000}}) == {:ok, "fuel"}

      assert spawned?(Actor.call(p, {:child, nil}))
      assert Actor.call(p, {:ask, 1, {:spin, 10_000}}) == {:ok, 49_995_000}
    end

    test "lower the child's memory", %{module: m} do
      p = start(m, [])
      assert spawned?(Actor.call(p, {:child, %{"memory" => 2_000_000}}))
      assert Actor.call(p, {:ask, 0, {:grow, 1_000_000}}) == {:ok, "memory"}
    end

    test "can't be raised past the owner's", %{module: m} do
      p = start(m, fuel: 1_000, memory: 10_000_000, actors: 10)

      assert Actor.call(p, {:child, %{"fuel" => 1_001}}) ==
               {:ok, {"limits", "a child's fuel limit can't exceed its owner's, 1000"}}

      assert {:ok, {"limits", _}} = Actor.call(p, {:child, %{"memory" => 10_000_001}})
      assert {:ok, {"limits", _}} = Actor.call(p, {:child, %{"actors" => 11}})
      assert spawned?(Actor.call(p, {:child, %{"fuel" => 1_000, "actors" => 10}}))
    end

    test "take only positive integers under known keys", %{module: m} do
      p = start(m, [])
      assert {:ok, {"type", _}} = Actor.call(p, {:child, %{"cpu" => 10}})
      assert {:ok, {"type", _}} = Actor.call(p, {:child, %{"fuel" => 0}})
      assert {:ok, {"type", _}} = Actor.call(p, {:child, %{"fuel" => 1.5}})
      assert {:ok, {"type", _}} = Actor.call(p, {:child, [1]})
    end
  end

  describe "the actor limit" do
    test "counts the root and its live descendants", %{module: m} do
      p = start(m, actors: 3)
      assert spawned?(Actor.call(p, {:child, nil}))
      assert spawned?(Actor.call(p, {:child, nil}))

      assert Actor.call(p, {:child, nil}) ==
               {:ok, {"limits", "the actor tree already holds its limit of 3 live actors"}}

      # An ended child leaves room for another.
      assert Actor.call(p, {:ask, 0, {:quit}}) == {:ok, nil}
      assert eventually(fn -> spawned?(Actor.call(p, {:child, nil})) end)
    end

    test "applies to a subtree and to each tree above it", %{module: m} do
      p = start(m, actors: 4)
      assert spawned?(Actor.call(p, {:parent, %{"actors" => 2}}))
      assert spawned?(Actor.call(p, {:grandchild, 0, nil}))

      # The subtree holds its 2: the child and the grandchild.
      assert {:ok, {"limits", _}} = Actor.call(p, {:grandchild, 0, nil})

      # The root's tree holds 3 of 4, so one more fits beside the subtree.
      assert spawned?(Actor.call(p, {:child, nil}))
      assert {:ok, {"limits", _}} = Actor.call(p, {:child, nil})
    end
  end

  describe "owners" do
    test "ending an actor ends its whole subtree", %{module: m} do
      p = start(m, [])
      child = pid_of(Actor.call(p, {:parent, nil}))
      grandchild = pid_of(Actor.call(p, {:grandchild, 0, nil}))
      refs = Enum.map([child, grandchild], &Process.monitor/1)

      :ok = Actor.stop(p)

      for ref <- refs, do: assert_receive({:DOWN, ^ref, :process, _, _})
    end

    test "a killed owner ends its children too", %{module: m} do
      p = start(m, [])
      child = pid_of(Actor.call(p, {:child, nil}))
      ref = Process.monitor(child)
      Process.exit(p, :kill)
      assert_receive {:DOWN, ^ref, :process, _, _}
    end
  end

  describe "memory" do
    @slices """
    actor Sender {
      on run(keeper) {
        let text = String.repeat(String.repeat("x", 1000) + "\\n", 1000)
        let lines = String.split(text, "\\n")
        call(keeper, (:keep, lines))
        let data = Bytes.from(text)
        let parts = []
        for i in 0..500 { List.push(parts, Bytes.slice(data, i, i + 100)) }
        call(keeper, (:keep, parts))
        return List.len(lines)
      }
    }

    actor Keeper {
      kept = []
      on keep(values) { List.push(this.kept, values) }
    }
    """

    # A string or bytes cut from a larger one refers to the larger one's
    # bytes, and the BEAM counts those bytes in a process's memory once
    # for each such value the process receives. Here that would count
    # 1,500 megabytes.
    test "values cut from a large string count only their own bytes in a receiver" do
      {:ok, %{"main" => module}} = Glebe.load(%{"main" => @slices})
      {:ok, keeper} = Actor.start(module, "Keeper", %{memory: 32_000_000}, errors: self())
      {:ok, sender} = Actor.start(module, "Sender", %{fuel: 10_000_000}, errors: self())

      assert {:ok, 1001} = Actor.call(sender, {:run, %Glebe.Ref{pid: keeper, gates: []}})
      assert Process.alive?(keeper)
      {:binary, binaries} = Process.info(keeper, :binary)
      assert binaries |> Enum.map(&elem(&1, 1)) |> Enum.sum() < 2_000_000
    end
  end
end
