defmodule Glebe.DeadlineTest do
  use ExUnit.Case, async: true

  alias Glebe.{Actor, Heap, Value}
  alias Glebe.Value.Opaque

  @source """
  actor Node {
    next = nil

    on link(next) {
      this.next = next
    }

    // Calls along the chain of nodes until one calls the first again.
    on pass(first, hops) {
      if hops == 0 {
        return call(first, (:hello,))
      }
      try {
        return call(this.next, (:pass, first, hops - 1))
      } catch e {
        return (e["kind"], e["message"])
      }
    }

    on start(hops) {
      try {
        return call(this.next, (:pass, this, hops))
      } catch e {
        return (e["kind"], e["message"])
      }
    }

    on hello() {
      return "hello"
    }

    on ask(ref, seconds) {
      try {
        return call(ref, (:hello,), seconds)
      } catch e {
        return e["kind"]
      }
    }

    on ask_twice(ref) {
      let first = nil
      try { call(ref, (:hello,), 0.05) } catch e { first = e["kind"] }
      return (first, call(this.next, (:hello,)))
    }

    on forward(ref, seconds) {
      send(this.next, (:ask, ref, seconds), nil)
    }

    on bad_deadline(ref) {
      try { call(ref, (:hello,), 0) } catch e { return e["kind"] }
    }
  }
  """

  setup do
    {:ok, modules} = Glebe.load(%{"main" => @source})
    %{module: modules["main"]}
  end

  defp start(module) do
    {:ok, pid} = Actor.start(module, "Node", %{}, errors: self())
    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    pid
  end

  defp ref(pid), do: %Opaque{value: {:ref, pid, []}}

  # Links `pids` in a ring, each to the next.
  defp ring(pids) do
    pids
    |> Enum.zip(tl(pids) ++ [hd(pids)])
    |> Enum.each(fn {a, b} -> {:ok, nil} = Actor.call(a, {:link, ref(b)}) end)
  end

  # Starts a process that receives one call, sends its deadline to the
  # test, and answers after `delay` milliseconds, or never.
  defp stand_in(delay) do
    test = self()

    pid =
      spawn_link(fn ->
        receive do
          {:glebe_call, _from, reply_to, _msg, deadline, _gates} ->
            send(test, {:deadline, deadline})

            if delay != :never do
              Process.sleep(delay)
              {packed, _} = Value.pack("late", Heap.new())
              send(reply_to, {:glebe_reply, reply_to, {:ok, packed}})
            end

            receive do: (:never -> :ok)
        end
      end)

    ref(pid)
  end

  describe "deadlock detection" do
    test "fails the call that closes a cycle of two, and the other call finishes", %{module: m} do
      [a, b] = Enum.map(1..2, fn _ -> start(m) end)
      ring([a, b])

      # a calls b, and b's call back to a closes the cycle.
      assert {:ok, {"deadlock", message}} = Actor.call(a, {:start, 0})
      assert message =~ "this call closes a cycle of actors waiting on each other"
      assert message =~ "Node #{inspect(b)} -> Node #{inspect(a)} -> Node #{inspect(b)}"
    end

    test "fails only the call that closes a cycle of three", %{module: m} do
      [a, b, c] = Enum.map(1..3, fn _ -> start(m) end)
      ring([a, b, c])

      # a calls b, b calls c, and c's call to a closes the cycle, so c's
      # call fails and c returns the error to b, which returns it to a.
      assert {:ok, {"deadlock", message}} = Actor.call(a, {:start, 1})
      assert message =~ "Node #{inspect(c)} -> Node #{inspect(a)} -> Node #{inspect(b)} -> Node #{inspect(c)}"
    end
  end

  describe "deadlines" do
    test "a call past its deadline raises timeout, and the late reply is dropped", %{module: m} do
      [a, b] = Enum.map(1..2, fn _ -> start(m) end)
      {:ok, nil} = Actor.call(a, {:link, ref(b)})
      assert Actor.call(a, {:ask_twice, stand_in(200)}) == {:ok, {"timeout", "hello"}}
      Process.sleep(300)
      assert Actor.call(a, {:hello}) == {:ok, "hello"}
      assert {:messages, []} = Process.info(a, :messages)
    end

    test "a nested call never waits longer than its caller", %{module: m} do
      a = start(m)
      assert Actor.call(a, {:ask, stand_in(0), 30}, 2_000) == {:ok, "late"}
      assert_receive {:deadline, left}
      assert left <= 2_000

      assert Actor.call(a, {:ask, stand_in(0), 1}) == {:ok, "late"}
      assert_receive {:deadline, left}
      assert left <= 1_000
    end

    test "a turn started by send has no deadline of its own", %{module: m} do
      [a, b] = Enum.map(1..2, fn _ -> start(m) end)
      {:ok, nil} = Actor.call(a, {:link, ref(b)})
      {:ok, nil} = Actor.call(a, {:forward, stand_in(0), nil}, 1_000)
      assert_receive {:deadline, :infinity}
    end

    test "a deadline must be a positive number of seconds", %{module: m} do
      a = start(m)
      assert Actor.call(a, {:bad_deadline, stand_in(:never)}) == {:ok, "type"}
    end
  end
end
