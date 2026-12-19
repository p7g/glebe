defmodule Glebe.NativeTest do
  use ExUnit.Case, async: true

  alias Glebe.{Code, Native, Ref, Runtime}

  defmodule Store do
    @moduledoc false
    @behaviour Glebe.Native

    # `opts[:inits]` is an atomics array that counts calls to init.
    @impl true
    def init(opts) do
      if inits = opts[:inits], do: :atomics.add(inits, 1, 1)

      if opts[:fail_init],
        do: {:error, %{"kind" => "init_failed", "message" => "no store"}},
        else: {:ok, %{data: %{}, test: opts[:test]}}
    end

    @impl true
    def handle_message({:put, key, value}, _from, state),
      do: {:reply, nil, put_in(state.data[key], value)}

    def handle_message({:get, key}, _from, state), do: {:reply, Map.get(state.data, key), state}
    def handle_message({:size}, _from, state), do: {:reply, map_size(state.data), state}

    def handle_message({:fail}, _from, state),
      do: {:error, %{"kind" => "store_failed", "message" => "on purpose", "code" => 7}, state}

    def handle_message({:crash}, _from, _state), do: raise("store crashed")
    def handle_message({:bad_reply}, _from, state), do: {:reply, self(), state}

    def handle_message({:later, value}, from, state) do
      spawn(fn -> Native.reply(from, value) end)
      {:noreply, state}
    end

    def handle_message({:held}, from, state) do
      test = state.test

      spawn(fn ->
        send(test, {:holding, self()})
        receive do: (:go -> Native.reply(from, "held"))
      end)

      {:noreply, state}
    end

    def handle_message({:later_fail}, from, state) do
      spawn(fn -> Native.reply_error(from, %{"kind" => "late", "message" => "failed later"}) end)
      {:noreply, state}
    end

    @impl true
    def handle_info({:ping, value}, state) do
      send(state.test, {:pong, value})
      {:noreply, state}
    end
  end

  @source """
  actor Client {
    native = nil
    last = nil

    on use(native) {
      this.native = native
    }

    on ask(msg) {
      return call(this.native, msg)
    }

    on try_ask(msg) {
      try {
        return call(this.native, msg)
      } catch e {
        return (e["kind"], e["message"])
      }
    }

    on tell(msg) {
      send(this.native, msg, (:failed,))
    }

    on failed(e) {
      this.last = e
    }

    on last() {
      return this.last
    }

    on revoked_get() {
      let r, revoke = revocable(this.native)
      call(r, (:put, "a", 1))
      call(revoke, (:revoke,))
      try {
        call(r, (:get, "a"))
      } catch e {
        return e["kind"]
      }
    }
  }
  """

  setup do
    test = self()
    {:ok, rt} = Runtime.start_link(on_error: &Kernel.send(test, {:glebe_event, &1}))
    {:ok, _} = Code.load(rt, %{"main" => @source})
    {:ok, client, _} = Runtime.spawn_root(rt, "main.Client")
    %{rt: rt, client: client}
  end

  defp native!(rt, opts \\ []) do
    {:ok, store} = Native.start(rt, Store, Keyword.put_new(opts, :test, self()))
    store
  end

  defp use!(rt, client, store), do: {:ok, nil} = Runtime.call(rt, client, {:use, store})

  defp ended?(pid) do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, _, _} -> true
    after
      1_000 -> false
    end
  end

  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(10) && eventually(fun, tries - 1)
    end
  end

  test "guest code calls a native actor", %{rt: rt, client: client} do
    store = native!(rt)
    use!(rt, client, store)
    assert {:ok, nil} = Runtime.call(rt, client, {:ask, {:put, "a", [1, 2]}})
    assert {:ok, [1, 2]} = Runtime.call(rt, client, {:ask, {:get, "a"}})
    # Elixir reaches the same state through the same reference.
    assert {:ok, 1} = Runtime.call(rt, store, {:size})
  end

  test "a native actor's error reaches the guest caller", %{rt: rt, client: client} do
    use!(rt, client, native!(rt))

    assert {:ok, {"store_failed", "on purpose"}} = Runtime.call(rt, client, {:try_ask, {:fail}})
    # Fields beyond kind and message survive the trip.
    assert {:error, %{"kind" => "store_failed", "code" => 7}} =
             Runtime.call(rt, client, {:ask, {:fail}})
  end

  test "an error for a send goes to the sender's on_error", %{rt: rt, client: client} do
    use!(rt, client, native!(rt))
    {:ok, nil} = Runtime.call(rt, client, {:tell, {:fail}})

    assert eventually(fn ->
             match?({:ok, %{"kind" => "store_failed"}}, Runtime.call(rt, client, {:last}))
           end)
  end

  test "a native actor can reply later", %{rt: rt, client: client} do
    use!(rt, client, native!(rt))
    assert {:ok, "done"} = Runtime.call(rt, client, {:ask, {:later, "done"}})
    assert {:ok, {"late", "failed later"}} = Runtime.call(rt, client, {:try_ask, {:later_fail}})
  end

  test "a reply with no Glebe equivalent fails with bad_value", %{rt: rt, client: client} do
    use!(rt, client, native!(rt))
    assert {:ok, {"bad_value", _}} = Runtime.call(rt, client, {:try_ask, {:bad_reply}})
  end

  test "a revoked reference to a native actor fails with revoked", %{rt: rt, client: client} do
    store = native!(rt)
    use!(rt, client, store)
    assert {:ok, "revoked"} = Runtime.call(rt, client, {:revoked_get})
    # The unrevoked reference still works.
    assert {:ok, 1} = Runtime.call(rt, store, {:get, "a"})
  end

  test "a crash answers native_crash and keeps the state from before the message",
       %{rt: rt, client: client} do
    inits = :atomics.new(1, [])
    store = native!(rt, inits: inits)
    use!(rt, client, store)
    {:ok, nil} = Runtime.call(rt, store, {:put, "a", 1})

    assert {:ok, {"native_crash", "store crashed"}} =
             Runtime.call(rt, client, {:try_ask, {:crash}})

    assert_receive {:glebe_event, %{reason: :native_crash, actor: ^store, definition: definition}}
    assert definition == inspect(Store)

    # init didn't run again, and the state is what it was.
    assert :atomics.get(inits, 1) == 1
    assert {:ok, 1} = Runtime.call(rt, client, {:ask, {:get, "a"}})
  end

  test "a call waiting for a later reply still gets it after a crash", %{rt: rt, client: client} do
    store = native!(rt)
    use!(rt, client, store)
    # Hold the reply until the store has crashed on another message.
    waiting = Task.async(fn -> Runtime.call(rt, store, {:held}) end)

    assert_receive {:holding, release}
    assert {:error, %{"kind" => "native_crash"}} = Runtime.call(rt, store, {:crash})
    send(release, :go)
    assert {:ok, "held"} = Task.await(waiting)
  end

  test "start returns init's error", %{rt: rt} do
    assert {:error, %{"kind" => "init_failed"}} = Native.start(rt, Store, fail_init: true)
  end

  test "other messages go to handle_info", %{rt: rt} do
    store = native!(rt)
    send(store.pid, {:ping, 3})
    assert_receive {:pong, 3}
  end

  test "a native actor ends with its runtime, and stop ends it", %{rt: rt} do
    store = native!(rt)
    other = native!(rt)
    :ok = Native.stop(other)
    assert {:error, %{"kind" => "stopped"}} = Runtime.call(rt, other, {:size})

    :ok = Runtime.stop(rt)
    assert ended?(store.pid)
  end

  test "a reference to a native actor is an ordinary reference", %{rt: rt} do
    assert %Ref{gates: []} = native!(rt)
  end
end
