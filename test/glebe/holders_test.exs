defmodule Glebe.HoldersTest do
  use ExUnit.Case, async: true

  alias Glebe.{Actor, Heap, Ops, Value}
  alias Glebe.Value.Opaque

  @source """
  actor Worker {
    slot = nil

    on take(r) {
      this.slot = r
    }

    on give(to) {
      call(to, (:take, this.slot))
      this.slot = nil
    }

    on drop() {
      this.slot = nil
    }

    on keep_self() {
      this.slot = this
    }

    on quit() {
      exit()
    }
  }

  actor Root {
    a = nil
    b = nil
    c = nil
    x = nil

    on spawn_a() { this.a = spawn(Worker) }
    on spawn_b() { this.b = spawn(Worker) }
    on spawn_c() { this.c = spawn(Worker) }
    on spawn_x() { this.x = spawn(Worker) }

    on drop_c() {
      this.c = nil
    }

    on give_c_to_a() {
      call(this.a, (:take, this.c))
    }

    on pass_a_to_b() {
      call(this.a, (:give, this.b))
    }

    on drop_in_b() {
      call(this.b, (:drop,))
    }

    on c_keeps_self() {
      call(this.c, (:keep_self,))
    }

    on return_c() {
      return this.c
    }

    on spawn_and_fail() {
      this.c = spawn(Worker)
      return 1 / 0
    }

    on watch_x_with_c() {
      monitor(this.x, (:x_ended, this.c))
    }

    on x_ended(c) {
    }

    on quit_x() {
      call(this.x, (:quit,))
    }

    on stop_a() {
      call(this.a, (:quit,))
    }
  }
  """

  setup do
    {:ok, modules} = Glebe.load(%{"main" => @source})
    {:ok, root} = Actor.start(modules["main"], "Root", %{}, errors: self())
    on_exit(fn -> if Process.alive?(root), do: Process.exit(root, :kill) end)
    [a, b, c, x] = Enum.map([:spawn_a, :spawn_b, :spawn_c, :spawn_x], &spawned(root, &1))
    %{root: root, a: a, b: b, c: c, x: x}
  end

  # Sends `message` to `root`, and returns the pid of the one child that
  # `root` started holding.
  defp spawned(root, message) do
    before = Actor.held(root)
    {:ok, _} = Actor.call(root, {message})
    [pid] = Map.keys(Actor.held(root)) -- Map.keys(before)
    pid
  end

  defp ended?(ref, timeout \\ 1_000) do
    receive do
      {:DOWN, ^ref, :process, _, _} -> true
    after
      timeout -> false
    end
  end

  # Retries `fun` until it returns true, because releases wait for the
  # releasing actor to be idle.
  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(10) && eventually(fun, tries - 1)
    end
  end

  test "an actor whose only holder drops it ends", %{root: root, c: c} do
    ref = Process.monitor(c)
    refute ended?(ref, 150)
    {:ok, nil} = Actor.call(root, {:drop_c})
    assert ended?(ref)
  end

  test "a reference passed along a chain keeps its target until the last holder drops it",
       %{root: root, c: c} do
    ref = Process.monitor(c)
    {:ok, nil} = Actor.call(root, {:give_c_to_a})
    {:ok, nil} = Actor.call(root, {:drop_c})
    refute ended?(ref, 150)

    {:ok, nil} = Actor.call(root, {:pass_a_to_b})
    refute ended?(ref, 150)

    {:ok, nil} = Actor.call(root, {:drop_in_b})
    assert ended?(ref)
  end

  test "a release that arrives before its hold doesn't end the target", %{root: root, a: a, c: c} do
    ref = Process.monitor(c)

    # Give a copy to a without the hold that should go with it, as if the
    # hold were still on its way, and let a release it.
    {packed, _} = Value.pack(Ops.tuple([{:sym, "take"}, {:ref, c, []}]), Heap.new())
    send(a, {:glebe_send, self(), packed, nil, []})
    {:ok, nil} = Actor.call(a, {:drop})
    assert eventually(fn -> match?(%{^a => {-1, _}}, Actor.holders(c)) end)

    # The root's release leaves only a's count of -1.
    {:ok, nil} = Actor.call(root, {:drop_c})
    refute ended?(ref, 150)

    send(c, {:glebe_hold, a, 1})
    assert ended?(ref)
  end

  test "a holder that ends stops holding", %{root: root, c: c} do
    ref = Process.monitor(c)
    {:ok, nil} = Actor.call(root, {:give_c_to_a})
    {:ok, nil} = Actor.call(root, {:drop_c})
    refute ended?(ref, 150)
    {:ok, nil} = Actor.call(root, {:stop_a})
    assert ended?(ref)
  end

  test "a reference to itself doesn't keep an actor alive", %{root: root, c: c} do
    ref = Process.monitor(c)
    {:ok, nil} = Actor.call(root, {:c_keeps_self})
    {:ok, nil} = Actor.call(root, {:drop_c})
    assert ended?(ref)
  end

  test "a reference returned to Elixir keeps its target alive", %{root: root, c: c} do
    ref = Process.monitor(c)
    assert {:ok, %Opaque{value: {:ref, ^c, []}}} = Actor.call(root, {:return_c})
    {:ok, nil} = Actor.call(root, {:drop_c})
    refute ended?(ref, 200)
  end

  test "a child spawned in a failed turn ends", %{root: root} do
    before = Actor.held(root)
    assert {:error, %{"kind" => "arithmetic"}} = Actor.call(root, {:spawn_and_fail})
    [child] = Map.keys(Actor.held(root)) -- Map.keys(before)
    ref = Process.monitor(child)
    assert ended?(ref)
  end

  test "a monitor's message holds its references until it runs", %{root: root, c: c} do
    ref = Process.monitor(c)
    {:ok, nil} = Actor.call(root, {:watch_x_with_c})
    {:ok, nil} = Actor.call(root, {:drop_c})
    refute ended?(ref, 150)
    {:ok, nil} = Actor.call(root, {:quit_x})
    assert ended?(ref)
  end

  test "an actor Elixir started stays alive", %{root: root} do
    assert Actor.holders(root) == %{host: {1, false}}
  end
end
