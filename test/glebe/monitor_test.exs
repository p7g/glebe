defmodule Glebe.MonitorTest do
  use ExUnit.Case, async: true

  alias Glebe.Actor

  @source """
  fn put(ref, item) {
    try {
      return call(ref, (:put, item))
    } catch e {
      return e["kind"]
    }
  }

  actor Store {
    items = []

    on put(item) {
      List.push(this.items, item)
      return List.len(this.items)
    }

    on quit() {
      exit()
    }

    on grow(n) {
      for i in 0..n { List.push(this.items, i) }
    }
  }

  actor Root {
    store = nil
    r = nil
    revoke = nil
    got = []

    on setup() {
      this.store = spawn(Store)[0]
      return this.store
    }

    // Raise, so that the error reaches the test as unhandled.
    on ended(tag) {
      raise {"kind": "ended", "message": tag}
    }

    // Takes the reason the actor ended as well.
    on ended_why(tag, reason) {
      raise {"kind": "ended", "message": tag + ":" + reason["kind"] + ":" + reason["message"]}
    }

    on ended_too_many(a, b, c) {
      return nil
    }

    on watch_why(ref, tag) {
      monitor(ref, (:ended_why, tag))
    }

    on watch_too_many(ref) {
      monitor(ref, (:ended_too_many, 1))
    }

    // Spawns a store with a small memory limit and fills it.
    on watch_grower() {
      let grower = spawn(Store, {"memory": 2000000})[0]
      monitor(grower, (:ended_why, "grower"))
      send(grower, (:grow, 1000000), nil)
    }

    on watch(ref, tag) {
      monitor(ref, (:ended, tag))
    }

    on watch_then_fail(ref, tag) {
      monitor(ref, (:ended, tag))
      return 1 / 0
    }

    on watch_bad(ref) {
      try { monitor(ref, "ended") } catch e { return e["kind"] }
    }

    on wrap() {
      let r, revoke = revocable(this.store)
      this.r = r
      this.revoke = revoke
    }

    on put_r(item) {
      return put(this.r, item)
    }

    on put_store(item) {
      return put(this.store, item)
    }

    on revoke() {
      return call(this.revoke, (:revoke,))
    }

    on send_r(item) {
      send(this.r, (:put, item), (:failed, item))
    }

    on failed(item, error) {
      List.push(this.got, (item, error["kind"]))
    }

    on got() {
      return this.got
    }

    on nested() {
      let outer, revoke_outer = revocable(this.r)
      return (put(outer, "a"), call(this.revoke, (:revoke,)), put(outer, "b"))
    }

    on nested_outer() {
      let outer, revoke_outer = revocable(this.r)
      call(revoke_outer, (:revoke,))
      return (put(outer, "a"), put(this.r, "b"))
    }

    on revoker_message() {
      try { call(this.revoke, (:put, 1)) } catch e { return e["kind"] }
    }

    on wrap_revoker() {
      try { revocable(this.revoke) } catch e { return e["kind"] }
    }

    on wrap_self() {
      let me, revoke_me = revocable(this)
      return (call(revoke_me, (:revoke,)), call(revoke_me, (:revoke,)))
    }

  }
  """

  setup do
    {:ok, modules} = Glebe.load(%{"main" => @source})
    {:ok, root} = Actor.start(modules["main"], "Root", %{}, errors: self())
    on_exit(fn -> if Process.alive?(root), do: Process.exit(root, :kill) end)
    {:ok, %Glebe.Ref{pid: store, gates: []} = store_ref} = Actor.call(root, {:setup})
    %{root: root, store: store, store_ref: store_ref}
  end

  describe "monitor" do
    test "runs its message when the actor ends", %{root: root, store_ref: s} do
      assert Actor.call(root, {:watch, s, "store"}) == {:ok, nil}
      assert Actor.call(root, {:put_store, 1}) == {:ok, 1}
      refute_received {:glebe_event, _}

      {:ok, nil} = Actor.call(s, {:quit})

      assert_receive {:glebe_event,
                      %{
                        actor: %Glebe.Ref{pid: ^root},
                        definition: "Root",
                        error: %{"kind" => "ended", "message" => "store"}
                      }}
    end

    test "fires at once for an actor that already ended", %{
      root: root,
      store: store,
      store_ref: s
    } do
      :ok = Actor.stop(store)
      assert Actor.call(root, {:watch, s, "gone"}) == {:ok, nil}

      assert_receive {:glebe_event,
                      %{
                        actor: %Glebe.Ref{pid: ^root},
                        definition: "Root",
                        error: %{"message" => "gone"}
                      }}
    end

    test "fires when the actor is killed", %{root: root, store: store, store_ref: s} do
      assert Actor.call(root, {:watch, s, "killed"}) == {:ok, nil}
      Process.exit(store, :kill)

      assert_receive {:glebe_event,
                      %{
                        actor: %Glebe.Ref{pid: ^root},
                        definition: "Root",
                        error: %{"message" => "killed"}
                      }}
    end

    test "is removed when its turn fails", %{root: root, store: store, store_ref: s} do
      assert {:error, %{"kind" => "arithmetic"}} =
               Actor.call(root, {:watch_then_fail, s, "undone"})

      assert Actor.call(root, {:watch, s, "kept"}) == {:ok, nil}
      :ok = Actor.stop(store)

      assert_receive {:glebe_event,
                      %{
                        actor: %Glebe.Ref{pid: ^root},
                        definition: "Root",
                        error: %{"message" => "kept"}
                      }}

      refute_receive {:glebe_event,
                      %{
                        actor: %Glebe.Ref{pid: ^root},
                        definition: "Root",
                        error: %{"message" => "undone"}
                      }},
                     50
    end

    test "gives a handler that takes one more argument the reason", %{
      root: root,
      store_ref: s
    } do
      assert Actor.call(root, {:watch_why, s, "store"}) == {:ok, nil}
      {:ok, nil} = Actor.call(s, {:quit})

      assert_receive {:glebe_event,
                      %{
                        actor: %Glebe.Ref{pid: ^root},
                        error: %{
                          "kind" => "ended",
                          "message" => "store:stopped:the actor no longer exists"
                        }
                      }}
    end

    test "gives the reason for an actor that already ended", %{
      root: root,
      store: store,
      store_ref: s
    } do
      :ok = Actor.stop(store)
      assert Actor.call(root, {:watch_why, s, "gone"}) == {:ok, nil}

      assert_receive {:glebe_event, %{error: %{"message" => "gone:stopped:" <> _}}}
    end

    test "gives memory for an actor that passed its memory limit", %{root: root} do
      assert Actor.call(root, {:watch_grower}) == {:ok, nil}

      assert_receive {:glebe_event,
                      %{
                        error: %{
                          "message" => "grower:memory:the actor exceeded its memory limit"
                        }
                      }},
                     5_000
    end

    test "gives internal for an actor that failed", %{root: root, store: store, store_ref: s} do
      assert Actor.call(root, {:watch_why, s, "crashed"}) == {:ok, nil}
      Process.exit(store, :boom)

      assert_receive {:glebe_event, %{error: %{"message" => "crashed:internal:the actor failed"}}}
    end

    test "reports a handler that takes two or more extra arguments", %{
      root: root,
      store_ref: s
    } do
      assert Actor.call(root, {:watch_too_many, s}) == {:ok, nil}
      :ok = Actor.stop(s.pid)

      assert_receive {:glebe_event, %{error: %{"kind" => "no_handler"}}}
    end

    test "takes a message", %{root: root, store_ref: s} do
      assert Actor.call(root, {:watch_bad, s}) == {:ok, "type"}
    end
  end

  describe "revocable" do
    test "reaches the actor until revoked", %{root: root} do
      {:ok, nil} = Actor.call(root, {:wrap})
      assert Actor.call(root, {:put_r, "a"}) == {:ok, 1}
      assert Actor.call(root, {:revoke}) == {:ok, nil}
      assert Actor.call(root, {:put_r, "b"}) == {:ok, "revoked"}
      assert Actor.call(root, {:put_store, "c"}) == {:ok, 2}
      assert Actor.call(root, {:revoke}) == {:ok, nil}
    end

    test "fails sends through a revoked reference with revoked", %{root: root} do
      {:ok, nil} = Actor.call(root, {:wrap})
      {:ok, nil} = Actor.call(root, {:revoke})
      {:ok, nil} = Actor.call(root, {:send_r, "x"})
      # The store bounced the send before it answers this call.
      assert Actor.call(root, {:put_store, "y"}) == {:ok, 1}
      assert Actor.call(root, {:got}) == {:ok, [{"x", "revoked"}]}
    end

    test "revoking a reference revokes those made from it", %{root: root} do
      {:ok, nil} = Actor.call(root, {:wrap})
      assert Actor.call(root, {:nested}) == {:ok, {1, nil, "revoked"}}
    end

    test "revoking a reference leaves the one it was made from", %{root: root} do
      {:ok, nil} = Actor.call(root, {:wrap})
      assert Actor.call(root, {:nested_outer}) == {:ok, {"revoked", 1}}
    end

    test "a revoker takes only (:revoke,)", %{root: root} do
      {:ok, nil} = Actor.call(root, {:wrap})
      assert Actor.call(root, {:revoker_message}) == {:ok, "no_handler"}
      assert Actor.call(root, {:wrap_revoker}) == {:ok, "type"}
    end

    test "an actor can revoke a reference to itself", %{root: root} do
      assert Actor.call(root, {:wrap_self}) == {:ok, {nil, nil}}
    end
  end
end
