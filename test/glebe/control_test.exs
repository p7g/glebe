defmodule Glebe.ControlTest do
  use ExUnit.Case, async: true

  alias Glebe.Actor
  alias Glebe.Value.Opaque

  @source """
  actor Worker {
    n = 0

    on inc() {
      this.n = this.n + 1
      return this.n
    }

    on spawn_child() {
      return spawn(Worker)[0]
    }

    on stop() {
      return "own stop"
    }
  }

  actor Root {
    child = nil
    control = nil
    last_error = nil

    on spawn_child(limits) {
      let child, control = spawn(Worker, limits)
      this.child = child
      this.control = control
      return child
    }

    on drop() {
      this.child = nil
      this.control = nil
    }

    on ctl(msg) {
      return call(this.control, msg)
    }

    on send_ctl(msg) {
      send(this.control, msg, (:failed,))
    }

    on failed(e) {
      this.last_error = e["kind"]
    }

    on last_error() {
      return this.last_error
    }

    on child_says(msg) {
      return call(this.child, msg)
    }

    on revoked_stop() {
      let r, revoke = revocable(this.control)
      call(revoke, (:revoke,))
      try {
        call(r, (:stop,))
      } catch e {
        return e["kind"]
      }
    }
  }
  """

  setup do
    {:ok, modules} = Glebe.load(%{"main" => @source})
    {:ok, root} = Actor.start(modules["main"], "Root", %{}, errors: self())
    on_exit(fn -> if Process.alive?(root), do: Process.exit(root, :kill) end)
    %{root: root}
  end

  defp spawn_child(root, limits \\ %{}) do
    {:ok, %Opaque{value: {:ref, pid, []}}} = Actor.call(root, {:spawn_child, limits})
    pid
  end

  defp ended?(pid, timeout \\ 1_000) do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, _, _} -> true
    after
      timeout -> false
    end
  end

  test "spawn returns a reference and a control capability" do
    {:ok, modules} =
      Glebe.load(%{"main" => "actor A {\n on pair() {\n return spawn(A)\n }\n }"})

    {:ok, a} = Actor.start(modules["main"], "A")

    assert {:ok, {%Opaque{value: {:ref, pid, []}}, %Opaque{value: {:ref, pid, [{:control, _}]}}}} =
             Actor.call(a, {:pair})
  end

  test "a child that nothing refers to keeps running", %{root: root} do
    child = spawn_child(root)
    {:ok, nil} = Actor.call(root, {:drop})
    refute ended?(child, 200)
    assert {:ok, 1} = Actor.call(child, {:inc})
  end

  test "stop ends the child and everything it owns", %{root: root} do
    child = spawn_child(root)
    {:ok, %Opaque{value: {:ref, grandchild, []}}} = Actor.call(child, {:spawn_child})
    assert {:ok, nil} = Actor.call(root, {:ctl, {:stop}})
    assert ended?(child)
    assert ended?(grandchild)
  end

  test "a send to the control capability stops the child too", %{root: root} do
    child = spawn_child(root)
    {:ok, nil} = Actor.call(root, {:send_ctl, {:stop}})
    assert ended?(child)
  end

  test "an error from a control message sent with send goes to on_error", %{root: root} do
    spawn_child(root)
    {:ok, nil} = Actor.call(root, {:send_ctl, {:bogus}})
    assert eventually(fn -> Actor.call(root, {:last_error}) == {:ok, "no_handler"} end)
  end

  test "the plain reference reaches the actor's own handlers", %{root: root} do
    spawn_child(root)
    assert {:ok, "own stop"} = Actor.call(root, {:child_says, {:stop}})

    assert {:error, %{"kind" => "no_handler"}} =
             Actor.call(root, {:child_says, {:limits, %{"fuel" => 1}}})
  end

  test "limits raises fuel up to what the owner had when it spawned the child", %{root: root} do
    child = spawn_child(root, %{"fuel" => 1_000})
    assert Actor.current_limits(child).fuel == 1_000

    assert {:ok, nil} = Actor.call(root, {:ctl, {:limits, %{"fuel" => 50_000}}})
    assert %{fuel: 50_000, cpu: 50_000_000} = Actor.current_limits(child)

    assert {:error, %{"kind" => "limits"}} =
             Actor.call(root, {:ctl, {:limits, %{"fuel" => 2_000_000}}})

    assert Actor.current_limits(child).fuel == 50_000
  end

  test "limits changes the memory limit of the child's process", %{root: root} do
    child = spawn_child(root)
    assert {:ok, nil} = Actor.call(root, {:ctl, {:limits, %{"memory" => 4_000_000}}})
    assert Actor.current_limits(child).memory == 4_000_000

    {:max_heap_size, %{size: size}} = Process.info(child, :max_heap_size)
    assert size == div(4_000_000, :erlang.system_info(:wordsize))
  end

  test "limits changes how many actors the child's tree may hold", %{root: root} do
    child = spawn_child(root)
    assert {:ok, %Opaque{}} = Actor.call(child, {:spawn_child})

    # The child and its one child already fill a limit of 2.
    assert {:ok, nil} = Actor.call(root, {:ctl, {:limits, %{"actors" => 2}}})
    assert {:error, %{"kind" => "limits"}} = Actor.call(child, {:spawn_child})

    assert {:ok, nil} = Actor.call(root, {:ctl, {:limits, %{"actors" => 3}}})
    assert {:ok, %Opaque{}} = Actor.call(child, {:spawn_child})
  end

  test "limits refuses keys and values it doesn't take", %{root: root} do
    spawn_child(root)

    assert {:error, %{"kind" => "type"}} =
             Actor.call(root, {:ctl, {:limits, %{"cpu" => 1}}})

    assert {:error, %{"kind" => "type"}} =
             Actor.call(root, {:ctl, {:limits, %{"fuel" => 0}}})
  end

  test "a revoked control capability fails with revoked", %{root: root} do
    child = spawn_child(root)
    assert {:ok, "revoked"} = Actor.call(root, {:revoked_stop})
    refute ended?(child, 100)
  end

  # Retries `fun` until it returns true, because a send's error arrives
  # after the call that sent it returns.
  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(10) && eventually(fun, tries - 1)
    end
  end
end
