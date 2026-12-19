defmodule Glebe.NarrowTest do
  use ExUnit.Case, async: true

  alias Glebe.{Code, Runtime, Store}

  @source """
  /// Counts.
  actor Counter {
    n = 0

    /// Adds one.
    on bump() {
      this.n += 1
      return this.n
    }

    /// Returns the count.
    on get() {
      return this.n
    }

    on reset() {
      this.n = 0
    }
  }

  // Returns what `f` returns, or the kind and message of what it raises.
  fn attempt(f) {
    try {
      return f()
    } catch e {
      return (e["kind"], e["message"])
    }
  }

  actor Tester {
    on actor_narrowed() {
      let counter, control = spawn(Counter)
      let bumper = narrow(counter, [:bump])
      call(bumper, (:bump,))
      call(bumper, (:bump,))
      let refused = attempt(fn() => call(bumper, (:reset,)))
      return (call(counter, (:get,)), refused)
    }

    on narrowing_shrinks() {
      let counter, control = spawn(Counter)
      let both = narrow(counter, [:bump, :get])
      let one = narrow(both, [:get])
      let wider = attempt(fn() => narrow(one, [:bump]))
      let refused = attempt(fn() => call(one, (:bump,)))
      return (call(one, (:get,)), wider, refused)
    }

    on revoking_reaches_narrowed() {
      let counter, control = spawn(Counter)
      let r, revoke = revocable(counter)
      let bumper = narrow(r, [:bump])
      call(revoke, (:revoke,))
      return attempt(fn() => call(bumper, (:bump,)))
    }

    on described() {
      let counter, control = spawn(Counter)
      let names = []
      for h in describe(narrow(counter, [:get]))["handlers"] {
        List.push(names, h["name"])
      }
      return names
    }

    on bad_arguments() {
      let counter, control = spawn(Counter)
      let r, revoke = revocable(counter)
      return [
        attempt(fn() => narrow(control, [:get]))[0],
        attempt(fn() => narrow(revoke, [:revoke]))[0],
        attempt(fn() => narrow(counter, []))[0],
        attempt(fn() => narrow(counter, ["get"]))[0],
        attempt(fn() => narrow(counter, :get))[0],
        attempt(fn() => narrow(1, [:get]))[0]
      ]
    }

    on same_refs() {
      let counter, control = spawn(Counter)
      return (narrow(counter, [:get, :bump]) == narrow(counter, [:bump, :get, :get]), narrow(counter, [:get]) == counter)
    }

    on store_narrowed(store) {
      let reader = narrow(store, [:get, :scope])
      let scoped = call(reader, (:scope, "a/"))
      let refused = attempt(fn() => call(scoped, (:put, "x", 2)))
      return (call(scoped, (:get, "x")), refused)
    }

    on store_scope_revoked(store) {
      let r, revoke = revocable(store)
      let scoped = call(r, (:scope, "a/"))
      call(revoke, (:revoke,))
      return attempt(fn() => call(scoped, (:get, "x")))[0]
    }
  }
  """

  setup do
    {:ok, rt} = Runtime.start_link()
    {:ok, _} = Code.load(rt, %{"main" => @source})
    {:ok, tester, _} = Runtime.spawn_root(rt, "main.Tester")
    %{rt: rt, tester: tester}
  end

  test "a narrowed reference reaches only the handlers it names", %{rt: rt, tester: t} do
    assert {:ok, {2, {"no_handler", message}}} = Runtime.call(rt, t, {:actor_narrowed})
    assert message == "this reference reaches only the handlers bump, not reset"
  end

  test "narrowing a narrowed reference can only shrink it", %{rt: rt, tester: t} do
    assert {:ok, {0, {"type", wider}, {"no_handler", _}}} =
             Runtime.call(rt, t, {:narrowing_shrinks})

    assert wider =~ "doesn't reach the handler bump"
  end

  test "revoking a reference revokes what was narrowed from it", %{rt: rt, tester: t} do
    assert {:ok, {"revoked", _}} = Runtime.call(rt, t, {:revoking_reaches_narrowed})
  end

  test "describe shows only the handlers a narrowed reference reaches", %{rt: rt, tester: t} do
    assert {:ok, ["get"]} = Runtime.call(rt, t, {:described})
  end

  test "narrow refuses control capabilities, revokers and bad names", %{rt: rt, tester: t} do
    assert {:ok, kinds} = Runtime.call(rt, t, {:bad_arguments})
    assert kinds == List.duplicate("type", 6)
  end

  test "the order and repeats of names don't matter", %{rt: rt, tester: t} do
    assert {:ok, {true, false}} = Runtime.call(rt, t, {:same_refs})
  end

  test "a reference a native makes keeps the narrowing of the one it came through", %{
    rt: rt,
    tester: t
  } do
    {:ok, store} = Store.start(rt, Store.Memory)
    {:ok, nil} = Runtime.call(rt, store, {:put, "a/x", 1})
    assert {:ok, {1, {"no_handler", message}}} = Runtime.call(rt, t, {:store_narrowed, store})
    assert message =~ "reaches only the handlers get, scope"
  end

  test "a reference a native makes is revoked with the one it came through", %{rt: rt, tester: t} do
    {:ok, store} = Store.start(rt, Store.Memory)
    assert {:ok, "revoked"} = Runtime.call(rt, t, {:store_scope_revoked, store})
  end
end
