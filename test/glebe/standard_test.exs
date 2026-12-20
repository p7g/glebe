defmodule Glebe.StandardTest do
  use ExUnit.Case, async: true

  alias Glebe.{Clock, Code, Ref, Runtime, Store}

  @source """
  actor User {
    clock = nil
    got = []
    errors = []

    on use(clock) {
      this.clock = clock
    }

    on ask(target, msg) {
      return call(target, msg)
    }

    on try_ask(target, msg) {
      try {
        return call(target, msg)
      } catch e {
        return e["kind"]
      }
    }

    on store_this(store) {
      try {
        call(store, (:put, "me", this))
      } catch e {
        return e["kind"]
      }
    }

    on store_fn(store) {
      try {
        call(store, (:put, "f", fn() => 1))
      } catch e {
        return e["kind"]
      }
    }

    on revoke_scope(store) {
      let scoped = call(store, (:scope, "a/"))
      let r, revoke = revocable(scoped)
      call(r, (:put, "x", 1))
      call(revoke, (:revoke,))
      try {
        call(r, (:get, "x"))
      } catch e {
        return e["kind"]
      }
    }

    on schedule(seconds, msg, on_error) {
      return call(this.clock, (:after, seconds, this, msg, on_error))
    }

    on tick(n) {
      List.push(this.got, n)
    }

    on boom() {
      raise {"kind": "boom", "message": "on purpose"}
    }

    on boomed(e) {
      List.push(this.errors, e["kind"])
    }

    on got() {
      return this.got
    }

    on errors() {
      return this.errors
    }
  }
  """

  setup do
    test = self()
    {:ok, rt} = Runtime.start_link(on_error: &Kernel.send(test, {:glebe_event, &1}))
    {:ok, _} = Code.load(rt, %{"main" => @source})
    {:ok, user, _} = Runtime.spawn_root(rt, "main.User")
    %{rt: rt, user: user}
  end

  defp ask(rt, user, target, msg), do: Runtime.call(rt, user, {:ask, target, msg})

  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(10) && eventually(fun, tries - 1)
    end
  end

  describe "store" do
    test "puts, gets, deletes and lists keys", %{rt: rt, user: user} do
      {:ok, store} = Store.start(rt, Store.Memory)
      assert {:ok, nil} = ask(rt, user, store, {:put, "b", %{"n" => [1, 2.5, :sym]}})
      assert {:ok, nil} = ask(rt, user, store, {:put, "a", "one"})
      assert {:ok, %{"n" => [1, 2.5, :sym]}} = ask(rt, user, store, {:get, "b"})
      assert {:ok, ["a", "b"]} = ask(rt, user, store, {:keys})
      assert {:ok, nil} = ask(rt, user, store, {:delete, "a"})
      assert {:ok, nil} = ask(rt, user, store, {:get, "a"})
      assert {:ok, ["b"]} = ask(rt, user, store, {:keys})
    end

    test "a scope sees only the keys under its prefix", %{rt: rt, user: user} do
      {:ok, store} = Store.start(rt, Store.Memory)
      {:ok, nil} = ask(rt, user, store, {:put, "tasks/1", "first"})
      {:ok, nil} = ask(rt, user, store, {:put, "notes/1", "other"})

      {:ok, %Ref{pid: pid} = tasks} = ask(rt, user, store, {:scope, "tasks/"})
      # A scope is the same store process, reached through another facet.
      assert pid == store.pid
      assert {:ok, ["1"]} = ask(rt, user, tasks, {:keys})
      assert {:ok, "first"} = ask(rt, user, tasks, {:get, "1"})
      assert {:ok, nil} = ask(rt, user, tasks, {:get, "notes/1"})

      {:ok, nil} = ask(rt, user, tasks, {:put, "2", "second"})
      assert {:ok, "second"} = ask(rt, user, store, {:get, "tasks/2"})

      {:ok, done} = ask(rt, user, tasks, {:scope, "done/"})
      {:ok, nil} = ask(rt, user, done, {:put, "3", "third"})

      assert {:ok, ["tasks/1", "tasks/2", "tasks/done/3"]} =
               ask(rt, user, store, {:keys, "tasks/"})

      assert {:ok, ["3"]} = ask(rt, user, done, {:keys})
    end

    test "a revoked scope fails with revoked", %{rt: rt, user: user} do
      {:ok, store} = Store.start(rt, Store.Memory)
      assert {:ok, "revoked"} = Runtime.call(rt, user, {:revoke_scope, store})
      assert {:ok, 1} = ask(rt, user, store, {:get, "a/x"})
    end

    test "refuses references, functions and keys that aren't strings", %{rt: rt, user: user} do
      {:ok, store} = Store.start(rt, Store.Memory)
      assert {:ok, "bad_value"} = Runtime.call(rt, user, {:store_this, store})
      assert {:ok, "bad_value"} = Runtime.call(rt, user, {:store_fn, store})
      assert {:ok, "type"} = Runtime.call(rt, user, {:try_ask, store, {:get, 1}})
      assert {:ok, "no_handler"} = Runtime.call(rt, user, {:try_ask, store, {:clear}})
      assert {:ok, []} = ask(rt, user, store, {:keys})
    end

    @tag :tmp_dir
    test "a DETS store keeps its data across a runtime restart", %{tmp_dir: dir} do
      path = Path.join(dir, "app.dets")

      {:ok, rt} = Runtime.start_link()
      {:ok, store} = Store.start(rt, Store.DETS, path: path)
      {:ok, nil} = Runtime.call(rt, store, {:put, "k", [1, "two"]})
      ref = Process.monitor(store.pid)
      :ok = Runtime.stop(rt)
      assert_receive {:DOWN, ^ref, :process, _, _}

      {:ok, rt} = Runtime.start_link()
      {:ok, store} = Store.start(rt, Store.DETS, path: path)
      assert {:ok, [1, "two"]} = Runtime.call(rt, store, {:get, "k"})
      assert {:ok, ["k"]} = Runtime.call(rt, store, {:keys})
    end
  end

  describe "clock" do
    test "now returns the seconds since the epoch", %{rt: rt} do
      {:ok, clock} = Clock.start(rt)
      before = System.os_time(:microsecond) / 1_000_000
      {:ok, now} = Runtime.call(rt, clock, {:now})
      assert is_float(now)
      assert now >= before and now - before < 1
    end

    test "after delivers its message to the target", %{rt: rt, user: user} do
      {:ok, clock} = Clock.start(rt)
      {:ok, nil} = Runtime.call(rt, user, {:use, clock})
      {:ok, nil} = Runtime.call(rt, user, {:schedule, 0.05, {:tick, 2}, nil})
      {:ok, nil} = Runtime.call(rt, user, {:schedule, 0, {:tick, 1}, nil})

      assert eventually(fn -> Runtime.call(rt, user, {:got}) == {:ok, [1, 2]} end)
    end

    test "a failed message brings on_error back to the target", %{rt: rt, user: user} do
      {:ok, clock} = Clock.start(rt)
      {:ok, nil} = Runtime.call(rt, user, {:use, clock})
      {:ok, nil} = Runtime.call(rt, user, {:schedule, 0, {:boom}, {:boomed}})
      assert eventually(fn -> Runtime.call(rt, user, {:errors}) == {:ok, ["boom"]} end)

      {:ok, nil} = Runtime.call(rt, user, {:schedule, 0, {:boom}, nil})

      assert_receive {:glebe_event,
                      %{reason: :no_on_error, error: %{"kind" => "boom"}, actor: ^user}}
    end

    test "after refuses bad arguments", %{rt: rt, user: user} do
      {:ok, clock} = Clock.start(rt)

      assert {:ok, "type"} =
               Runtime.call(rt, user, {:try_ask, clock, {:after, -1, user, {:tick, 1}, nil}})

      assert {:ok, "type"} =
               Runtime.call(rt, user, {:try_ask, clock, {:after, 1, "me", {:tick, 1}, nil}})

      assert {:ok, "type"} =
               Runtime.call(rt, user, {:try_ask, clock, {:after, 1.0e9, user, {:tick, 1}, nil}})
    end
  end

  describe "library" do
    @library_user """
    import "glebe/clock"
    import "glebe/store"
    import "glebe/random"

    actor Library {
      on run(clock, store, random) {
        Store.put(store, "n", Random.int(random, 5, 5))
        let scoped = Store.scope(store, "a/")
        Store.put(scoped, "x", Store.get(store, "n") + 1)
        Store.delete(store, "n")
        Clock.after(clock, 0, this, (:done,), nil)
        return (Clock.now(clock) > 0, Store.keys(store), Store.keys_under(store, "a"),
          Bytes.len(Random.bytes(random, 3)), Random.float(random) < 1)
      }

      on done() {}
    }
    """

    test "wraps each reference's messages", %{rt: rt} do
      assert {:ok, versions} = Code.load(rt, %{"lib_user" => @library_user})
      assert Map.keys(versions) == ["glebe/clock", "glebe/random", "glebe/store", "lib_user"]

      {:ok, user, _} = Runtime.spawn_root(rt, "lib_user.Library")
      {:ok, clock} = Clock.start(rt)
      {:ok, store} = Store.start(rt, Store.Memory)
      {:ok, random} = Glebe.Random.start(rt)

      assert {:ok, {true, ["a/x"], ["a/x"], 3, true}} =
               Runtime.call(rt, user, {:run, clock, store, random})

      assert {:ok, 6} = Runtime.call(rt, store, {:get, "a/x"})
    end

    test "a wrong number of arguments fails when the module loads", %{rt: rt} do
      source = "import \"glebe/clock\"\nfn f(c) { return Clock.now(c, 1) }"

      assert {:error, [%{module: "m", line: 2, message: "now takes 1 argument, not 2"}]} =
               Code.load(rt, %{"m" => source})
    end

    test "a library module's path can't be taken, and other glebe/ paths can", %{rt: rt} do
      assert {:error, [%{module: "glebe/websocket", message: message}]} =
               Code.load(rt, %{"glebe/websocket" => "fn f() {}"})

      assert message ==
               ~s(the path "glebe/websocket" is the standard library's module, so no other module can take it)

      assert {:ok, %{"glebe/mine" => _}} = Code.load(rt, %{"glebe/mine" => "fn f() { return 1 }"})
    end

    test "every library module checks on its own" do
      for path <- Map.keys(Glebe.Library.sources()) do
        assert {:ok, _} = Glebe.Check.run(%{"m" => ~s(import "#{path}")}), path
      end
    end
  end

  describe "random" do
    test "returns values in range", %{rt: rt} do
      {:ok, random} = Glebe.Random.start(rt)

      for _ <- 1..50 do
        {:ok, n} = Runtime.call(rt, random, {:int, -2, 2})
        assert n in -2..2
        {:ok, x} = Runtime.call(rt, random, {:float})
        assert x >= 0.0 and x < 1.0
      end

      assert {:ok, %Glebe.Bytes{data: data}} = Runtime.call(rt, random, {:bytes, 16})
      assert byte_size(data) == 16
      assert {:error, %{"kind" => "type"}} = Runtime.call(rt, random, {:int, 3, 1})
      assert {:error, %{"kind" => "type"}} = Runtime.call(rt, random, {:bytes, 100_000})
    end

    test "the same seed gives the same values", %{rt: rt} do
      values = fn ->
        {:ok, random} = Glebe.Random.start(rt, seed: 42)
        for msg <- [{:int, 1, 1000}, {:float}, {:bytes, 4}], do: Runtime.call(rt, random, msg)
      end

      assert values.() == values.()
    end
  end
end
