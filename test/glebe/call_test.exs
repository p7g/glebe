defmodule Glebe.CallTest do
  use ExUnit.Case, async: true

  alias Glebe.Actor

  @source """
  actor Store {
    items = []
    log = []

    on put(item) {
      List.push(this.items, item)
      return List.len(this.items)
    }

    on items() {
      return this.items
    }

    on mutate(xs) {
      List.push(xs, "callee")
      return xs
    }

    on fail(n) {
      List.push(this.items, n)
      raise {"kind": "refused", "message": "no " + string(n), "n": n}
    }

    on divide(n) {
      return 1 / n
    }

    on quit() {
      exit()
      return "bye"
    }

    on quit_then_fail() {
      exit()
      return 1 / 0
    }

    on grow(n) {
      for i in 0..n { List.push(this.items, i) }
    }

    on noted(tag, error) {
      List.push(this.log, (tag, error["kind"]))
    }
  }

  actor Client {
    store = nil
    got = []

    on setup() {
      this.store = spawn(Store)[0]
      return this.store
    }

    on put(item) {
      return call(this.store, (:put, item))
    }

    on roundtrip() {
      let xs = ["caller"]
      let back = call(this.store, (:mutate, xs))
      return (xs, back)
    }

    on catch_fail(n) {
      try {
        call(this.store, (:fail, n))
      } catch e {
        return (e["kind"], e["message"], e["n"])
      }
    }

    on uncaught(n) {
      call(this.store, (:fail, n))
    }

    on missing() {
      try {
        call(this.store, (:nothing,))
      } catch e {
        return e["kind"]
      }
    }

    on self_call() {
      call(this, (:missing,))
    }

    on send_failing(n) {
      send(this.store, (:divide, n), (:failed, n))
      // Messages from one actor arrive in order, so the store has sent
      // the error back before it answers this.
      return call(this.store, (:items,))
    }

    on failed(tag, error) {
      List.push(this.got, (tag, error["kind"]))
    }

    on got() {
      return this.got
    }

    on send_nil(n) {
      send(this.store, (:divide, n), nil)
    }

    on send_to(ref, tag) {
      send(ref, (:put, 1), (:failed, tag))
    }

    on call_kind(msg) {
      try {
        call(this.store, msg)
      } catch e {
        return e["kind"]
      }
    }

    on call_ref(ref) {
      return call(ref, (:hello, 1))
    }

    on describe() {
      return (type(this.store), inspect(this.store), type(this))
    }

    on bad_message() {
      try { send(this.store, "put", nil) } catch e { return e["kind"] }
    }
  }
  """

  defp start(name, limits) do
    {:ok, modules} = Glebe.load(%{"main" => @source})
    {:ok, pid} = Actor.start(modules["main"], name, limits, errors: self())
    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    pid
  end

  # Starts a Client with a Store, and returns both pids.
  defp client(limits \\ %{}) do
    c = start("Client", limits)
    {:ok, %Glebe.Ref{pid: store, gates: []}} = Actor.call(c, {:setup})
    {c, store}
  end

  defp kind({:error, %{"kind" => kind}}), do: kind

  defp packed(term) do
    {value, heap} = Glebe.Value.from_elixir(term, Glebe.Heap.new())
    {packed, _count} = Glebe.Value.pack(value, heap, 100_000)
    packed
  end

  describe "call" do
    test "returns the handler's result, and the callee keeps its state" do
      {c, _store} = client()
      assert Actor.call(c, {:put, "a"}) == {:ok, 1}
      assert Actor.call(c, {:put, "b"}) == {:ok, 2}
    end

    test "copies the message and the result" do
      {c, _store} = client()
      assert Actor.call(c, {:roundtrip}) == {:ok, {["caller"], ["caller", "callee"]}}
    end

    test "raises in the caller what the handler raised, and the callee's turn is undone" do
      {c, store} = client()
      assert Actor.call(c, {:catch_fail, 3}) == {:ok, {"refused", "no 3", 3}}

      assert Actor.call(c, {:uncaught, 4}) ==
               {:error, %{"kind" => "refused", "message" => "no 4", "n" => 4}}

      assert Actor.call(store, {:items}) == {:ok, []}
    end

    test "raises no_handler for a message the callee has no handler for" do
      {c, _store} = client()
      assert Actor.call(c, {:missing}) == {:ok, "no_handler"}
    end

    test "raises deadlock when an actor calls itself" do
      {c, _store} = client()
      assert kind(Actor.call(c, {:self_call})) == "deadlock"
    end

    test "raises stopped once the callee has ended" do
      {c, _store} = client()
      assert Actor.call(c, {:call_kind, {:quit}}) == {:ok, nil}
      assert Actor.call(c, {:call_kind, {:items}}) == {:ok, "stopped"}
    end

    test "raises memory when the callee is killed for memory" do
      {c, _store} = client(memory: 4_000_000)
      assert Actor.call(c, {:call_kind, {:grow, 1_000_000}}) == {:ok, "memory"}
      assert Actor.call(c, {:call_kind, {:items}}) == {:ok, "stopped"}
    end

    test "time spent waiting doesn't count toward the watchdog" do
      c = start("Client", watchdog: 100)
      test = self()

      # Stand in for an actor that takes longer to answer than the
      # caller's watchdog allows.
      task =
        Task.async(fn ->
          receive do
            {:glebe_call, reply_to, _msg, _deadline, _gates} ->
              Process.sleep(300)
              {packed, _} = Glebe.Value.pack("late", Glebe.Heap.new(), 100_000)
              send(reply_to, {:glebe_reply, reply_to, {:ok, packed}})
              send(test, :replied)
          end
        end)

      ref = %Glebe.Ref{pid: task.pid, gates: []}
      assert Actor.call(c, {:call_ref, ref}) == {:ok, "late"}
      assert_received :replied
      Task.await(task)
    end
  end

  describe "send" do
    test "delivers on_error with the error appended when the handler fails" do
      {c, _store} = client()
      assert Actor.call(c, {:send_failing, 0}) == {:ok, []}
      assert Actor.call(c, {:got}) == {:ok, [{0, "arithmetic"}]}
    end

    test "reports the error when on_error is nil" do
      {c, _store} = client()
      assert Actor.call(c, {:send_nil, 0}) == {:ok, nil}
      assert_receive {:glebe_event, %{definition: "Store", error: %{"kind" => "arithmetic"}}}
    end

    test "delivers stopped to on_error when the target has ended" do
      {c, store} = client()
      :ok = Actor.stop(store)
      ref = %Glebe.Ref{pid: store, gates: []}
      assert Actor.call(c, {:send_to, ref, :gone}) == {:ok, nil}
      assert Actor.call(c, {:got}) == {:ok, [{:gone, "stopped"}]}
    end

    test "raises type for a message that isn't a tuple starting with a symbol" do
      {c, _store} = client()
      assert Actor.call(c, {:bad_message}) == {:ok, "type"}
    end
  end

  describe "exit" do
    test "ends the actor after its turn, and answers what was queued with stopped" do
      {_c, store} = client()
      ref = Process.monitor(store)

      # Queue both messages before the store runs either.
      :erlang.suspend_process(store)
      send(store, {:glebe_send, self(), packed({:quit}), nil, []})
      send(store, {:glebe_send, self(), packed({:put, 1}), nil, []})
      :erlang.resume_process(store)

      assert_receive {:DOWN, ^ref, :process, _, :normal}
      assert_receive {:glebe_event, %{definition: "Store", error: %{"kind" => "stopped"}}}
    end

    test "is undone when the turn fails" do
      {c, store} = client()
      assert kind(Actor.call(store, {:quit_then_fail})) == "arithmetic"
      assert Actor.call(c, {:put, "still here"}) == {:ok, 1}
    end
  end

  describe "spawn" do
    test "returns a reference, and the child ends with its owner" do
      {c, store} = client()
      assert Actor.call(c, {:describe}) == {:ok, {"reference", "<reference>", "reference"}}
      ref = Process.monitor(store)
      :ok = Actor.stop(c)
      assert_receive {:DOWN, ^ref, :process, _, :normal}
    end
  end
end
