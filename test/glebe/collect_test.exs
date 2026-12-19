defmodule Glebe.CollectTest do
  # Not async: a pass erases every module no actor refers to, including
  # those that async tests run in their own processes.
  use ExUnit.Case, async: false

  alias Glebe.{Clock, Code, Native, Runtime}

  # A native actor that holds each `(:wait,)` call until it gets
  # `:release`, and tells the test when one arrives. `(:sleep, ms)` keeps
  # it busy, so it can't answer a pass until it wakes.
  defmodule Gate do
    @behaviour Glebe.Native

    @impl true
    def init(opts), do: {:ok, %{test: Keyword.fetch!(opts, :test), waiting: []}}

    @impl true
    def handle_message({:wait}, from, state) do
      send(state.test, :waiting)
      {:noreply, %{state | waiting: [from | state.waiting]}}
    end

    def handle_message({:sleep, ms}, _from, state) do
      send(state.test, :sleeping)
      Process.sleep(ms)
      {:reply, nil, state}
    end

    @impl true
    def handle_info(:release, state) do
      Enum.each(state.waiting, &Native.reply(&1, nil))
      {:noreply, %{state | waiting: []}}
    end
  end

  @actors """
  import "glebe/clock"

  actor Holder {
    f = nil

    on make(source, k) {
      this.f = eval(source, {"k": k})
    }

    on keep(f) {
      this.f = f
    }

    on clear() {
      this.f = nil
    }

    on get() {
      return this.f
    }

    on run(v) {
      let f = this.f
      return f(v)
    }

    // Sends the function to `target` and drops it.
    on hand_off(target) {
      send(target, (:keep, this.f), nil)
      this.f = nil
    }

    // Has the clock send the function to `target` later, and drops it.
    on hand_off_later(clock, seconds, target) {
      Clock.after(clock, seconds, target, (:keep, this.f), nil)
      this.f = nil
    }

    // Holds the function only in a local while it waits for the gate.
    on wait_with(gate) {
      let f = this.f
      this.f = nil
      call(gate, (:wait,))
      this.f = f
    }

    // Holds the function only in a local while it computes.
    on spin() {
      let f = this.f
      this.f = nil
      while true {}
    }
  }
  """

  setup do
    {:ok, rt} = Runtime.start_link()
    {:ok, _} = Code.load(rt, %{"actors" => @actors})
    %{rt: rt}
  end

  defp spawn_holder(rt) do
    {:ok, ref, _control} = Runtime.spawn_root(rt, "actors.Holder")
    ref
  end

  # Returns a lambda source no other test compiles, and the hash eval
  # gives its module.
  defp lambda do
    source = "fn(v) => v * k + #{System.unique_integer([:positive])} * 0"
    {:ok, module} = Glebe.Eval.compile(source, ["k"])
    {source, module.hash}
  end

  defp registered?(hash), do: :persistent_term.get({Code, hash}, nil) != nil

  test "a lambda from eval stays while a field holds it", %{rt: rt} do
    holder = spawn_holder(rt)
    {source, hash} = lambda()
    {:ok, nil} = Runtime.call(rt, holder, {:make, source, 3})

    assert %{erased: _} = Code.collect()
    assert registered?(hash)
    assert {:ok, 6} = Runtime.call(rt, holder, {:run, 2})

    {:ok, nil} = Runtime.call(rt, holder, {:clear})
    Code.collect()
    refute registered?(hash)
  end

  test "an old version stays while an actor runs it, and its imports with it" do
    {:ok, rt} = Runtime.start_link()
    n = System.unique_integer([:positive])
    lib = fn v -> "fn version() { return #{v} }" end

    app = fn v ->
      ~s|import "lib#{n}"\nactor App { on version() { return Lib#{n}.version() + #{v} * 0 } }|
    end

    {:ok, v1} = Code.load(rt, %{"app#{n}" => app.(1), "lib#{n}" => lib.(1)})
    {:ok, app1, control} = Runtime.spawn_root(rt, "app#{n}.App")
    {:ok, v2} = Code.load(rt, %{"app#{n}" => app.(2), "lib#{n}" => lib.(2)})

    Code.collect()
    for versions <- [v1, v2], hash <- Map.values(versions), do: assert(registered?(hash))
    assert {:ok, 1} = Runtime.call(rt, app1, {:version})

    monitor = Process.monitor(app1.pid)
    {:ok, nil} = Runtime.call(rt, control, {:stop})
    assert_receive {:DOWN, ^monitor, _, _, _}

    Code.collect()
    for hash <- Map.values(v1), do: refute(registered?(hash))
    for hash <- Map.values(v2), do: assert(registered?(hash))
  end

  test "a function sent during a pass stays", %{rt: rt} do
    {:ok, gate} = Native.start(rt, Gate, test: self())
    {from, to} = {spawn_holder(rt), spawn_holder(rt)}
    {source, hash} = lambda()
    {:ok, nil} = Runtime.call(rt, from, {:make, source, 3})

    # Keep the pass open on the sleeping gate. Let the idle actors answer,
    # then move the function between two of them: only the pass's record
    # of the message can keep it now.
    :ok = Runtime.send(rt, gate, {:sleep, 500})
    assert_receive :sleeping
    pass = Task.async(fn -> Code.collect() end)
    Process.sleep(100)
    {:ok, nil} = Runtime.call(rt, from, {:hand_off, to})
    assert Task.yield(pass, 50) == nil

    assert %{erased: _} = Task.await(pass)
    assert registered?(hash)
    assert {:ok, 6} = Runtime.call(rt, to, {:run, 2})
  end

  test "an actor waiting on a call answers with what its turn holds", %{rt: rt} do
    {:ok, gate} = Native.start(rt, Gate, test: self())
    holder = spawn_holder(rt)
    {source, hash} = lambda()
    {:ok, nil} = Runtime.call(rt, holder, {:make, source, 3})

    :ok = Runtime.send(rt, holder, {:wait_with, gate})
    assert_receive :waiting
    assert %{erased: _} = Code.collect(5_000)
    assert registered?(hash)

    send(gate.pid, :release)
    assert {:ok, 6} = Runtime.call(rt, holder, {:run, 2})
  end

  test "an actor in a long turn answers with what its turn holds", %{rt: rt} do
    {:ok, holder, _control} =
      Runtime.spawn_root(rt, "actors.Holder", limits: [fuel: 1_000_000_000_000])

    {source, hash} = lambda()
    {:ok, nil} = Runtime.call(rt, holder, {:make, source, 3})
    :ok = Runtime.send(rt, holder, {:spin})
    Process.sleep(50)

    assert %{erased: _} = Code.collect(5_000)
    assert registered?(hash)
    Process.exit(holder.pid, :kill)
  end

  test "a function in a pending clock message stays", %{rt: rt} do
    {:ok, clock} = Clock.start(rt)
    {from, to} = {spawn_holder(rt), spawn_holder(rt)}
    {source, hash} = lambda()
    {:ok, nil} = Runtime.call(rt, from, {:make, source, 3})
    {:ok, nil} = Runtime.call(rt, from, {:hand_off_later, clock, 0.3, to})

    Code.collect()
    assert registered?(hash)

    Process.sleep(400)
    assert {:ok, 6} = Runtime.call(rt, to, {:run, 2})
  end

  test "the host can't pass a function back in", %{rt: rt} do
    holder = spawn_holder(rt)
    {source, _hash} = lambda()
    {:ok, nil} = Runtime.call(rt, holder, {:make, source, 3})
    {:ok, f} = Runtime.call(rt, holder, {:get})

    assert {:error, %{"kind" => "bad_value"}} = Runtime.call(rt, holder, {:keep, f})
    assert {:error, %{"kind" => "bad_value"}} = Runtime.send(rt, holder, {:keep, [f]})
  end

  test "running erased code raises internal", %{rt: rt} do
    holder = spawn_holder(rt)
    {source, hash} = lambda()
    {:ok, nil} = Runtime.call(rt, holder, {:make, source, 3})

    # Erase it behind the collector's back, as a missed reference would.
    Code.erase(hash)

    assert {:error, %{"kind" => "internal", "message" => message}} =
             Runtime.call(rt, holder, {:run, 2})

    assert message =~ "collected while still in use"
  end

  test "a pass runs once the module count reaches the threshold" do
    # A pass sets the threshold to twice the modules it kept.
    %{kept: kept} = Code.collect()
    {:ok, %{"spare" => module}} = Glebe.compile(%{"spare" => "fn f() { return 1 }"})
    n = System.unique_integer([:positive])
    spares = for i <- 0..kept, do: %{module | hash: "spare #{n} #{i}"}

    Application.put_env(:glebe, :collect_code_after, 1)

    try do
      Enum.each(spares, &Code.register/1)

      # The count reaches the threshold at the second-to-last spare, so
      # the last can be registered after the pass starts, and kept.
      before = Enum.drop(spares, -1)
      assert eventually(fn -> not Enum.any?(before, &registered?(&1.hash)) end)
    after
      Application.put_env(:glebe, :collect_code_after, :never)
    end
  end

  defp eventually(check, tries \\ 50) do
    cond do
      check.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(check, tries - 1)
    end
  end
end
