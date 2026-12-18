defmodule Glebe.BackgroundTest do
  use ExUnit.Case, async: true

  alias Glebe.Actor

  @source """
  actor Counter {
    n = 0
    limit = nil
    failures = 0

    on inc() {
      this.n = this.n + 1
      if this.limit == nil {
        return true
      }
      return this.n < this.limit
    }

    on stop_soon() {
      this.limit = this.n + 10
    }

    on failed() {
      this.failures = this.failures + 1
    }

    on report() {
      return (this.n, this.failures)
    }
  }

  actor Ticker {
    on tick(c, fail_at_end) {
      if call(c, (:inc,)) {
        send(this, (:tick, c, fail_at_end), nil)
      } else if fail_at_end {
        send(this, (:boom, c), (:failed, c))
      }
    }

    on boom(c) {
      return 1 / 0
    }

    on failed(c, e) {
      call(c, (:failed,))
    }
  }

  actor Root {
    counter = nil
    t = nil

    on spawn_ticker() {
      this.counter = spawn(Counter)
      this.t = spawn(Ticker)
    }

    on start_ticking() {
      send(this.t, (:tick, this.counter, false), nil)
      this.t = nil
    }

    on start_failing() {
      send(this.t, (:tick, this.counter, true), nil)
      this.t = nil
    }

    on stop_soon() {
      call(this.counter, (:stop_soon,))
    }

    on report() {
      return call(this.counter, (:report,))
    }
  }
  """

  setup do
    {:ok, modules} = Glebe.load(%{"main" => @source})
    {:ok, root} = Actor.start(modules["main"], "Root", %{}, errors: self())
    on_exit(fn -> if Process.alive?(root), do: Process.exit(root, :kill) end)
    before = Actor.held(root)
    {:ok, nil} = Actor.call(root, {:spawn_ticker})
    held = Map.keys(Actor.held(root)) -- Map.keys(before)
    %{root: root, held: held}
  end

  # Returns the ticker among the children in `held`: the counter answers
  # `report` and the ticker doesn't.
  defp ticker(held), do: Enum.find(held, &match?({:error, _}, Actor.call(&1, {:report})))

  defp ended?(ref, timeout \\ 2_000) do
    receive do
      {:DOWN, ^ref, :process, _, _} -> true
    after
      timeout -> false
    end
  end

  # Retries `fun` until it returns true, because releases wait for the
  # releasing actor to be idle.
  defp eventually(fun, tries \\ 200) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(10) && eventually(fun, tries - 1)
    end
  end

  test "an actor nothing holds keeps running while it sends itself messages",
       %{root: root, held: held} do
    t = ticker(held)
    ref = Process.monitor(t)
    {:ok, nil} = Actor.call(root, {:start_ticking})

    # The root releases the ticker, which keeps going on its own messages.
    assert eventually(fn -> Map.keys(Actor.holders(t)) == [:self] end)
    refute ended?(ref, 100)

    {:ok, nil} = Actor.call(root, {:stop_soon})
    assert ended?(ref)
    assert {:ok, {n, 0}} = Actor.call(root, {:report})
    assert n > 10
  end

  test "a failed message to itself keeps an actor alive to run its on_error",
       %{root: root, held: held} do
    t = ticker(held)
    ref = Process.monitor(t)
    {:ok, nil} = Actor.call(root, {:start_failing})
    assert eventually(fn -> Map.keys(Actor.holders(t)) == [:self] end)
    {:ok, nil} = Actor.call(root, {:stop_soon})
    assert ended?(ref)
    assert {:ok, {_, 1}} = Actor.call(root, {:report})
  end
end
