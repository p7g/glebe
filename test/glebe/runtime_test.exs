defmodule Glebe.RuntimeTest do
  use ExUnit.Case, async: true

  alias Glebe.{Actor, Code, Ref, Runtime}

  @source """
  actor App {
    child = nil
    peer = nil

    on initialize(peer) {
      this.peer = peer
      this.child = spawn(Worker)[0]
      return this.child
    }

    on peer() {
      return this.peer
    }

    on spin(n) {
      let total = 0
      for i in 0..n {
        total = total + i
      }
      return total
    }

    on forward(n) {
      let xs = []
      for i in 0..n {
        List.push(xs, i)
      }
      return call(this.child, (:take, xs))
    }

    on fail() {
      raise {"kind": "app_failed", "message": "failed on purpose"}
    }
  }

  actor Worker {
    on take(xs) {
      return List.len(xs)
    }
  }
  """

  defp start!(opts \\ []) do
    test = self()
    opts = Keyword.put_new(opts, :on_error, &Kernel.send(test, {:glebe_event, &1}))
    {:ok, rt} = Runtime.start_link(opts)
    {:ok, _} = Code.load(rt, %{"app" => @source})
    rt
  end

  defp ended?(pid) do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, _, _} -> true
    after
      1_000 -> false
    end
  end

  test "load returns each module's version, and spawn_root starts an actor from it" do
    {:ok, rt} = Runtime.start_link()
    assert {:ok, %{"app" => hash}} = Code.load(rt, %{"app" => @source})
    assert is_binary(hash)

    assert {:ok, %Ref{gates: []} = app, %Ref{gates: [{:control, _}]} = control} =
             Runtime.spawn_root(rt, "app.App")

    assert app.pid == control.pid
    assert {:ok, %Ref{}} = Runtime.call(rt, app, {:initialize, nil})
  end

  test "spawn_root reports a definition that isn't loaded" do
    rt = start!()
    assert {:error, %{"kind" => "not_found"}} = Runtime.spawn_root(rt, "app.Missing")
    assert {:error, %{"kind" => "not_found"}} = Runtime.spawn_root(rt, "other.App")
    assert {:error, %{"kind" => "not_found"}} = Runtime.spawn_root(rt, "App")
  end

  test "a load that fails to check loads nothing" do
    rt = start!()
    assert {:error, _errors} = Code.load(rt, %{"bad" => "actor B { on f() { return x } }"})
    assert {:error, %{"kind" => "not_found"}} = Runtime.spawn_root(rt, "bad.B")
  end

  test "references pass from Elixir to guest code and back" do
    rt = start!()
    {:ok, a, _} = Runtime.spawn_root(rt, "app.App")
    {:ok, b, _} = Runtime.spawn_root(rt, "app.App")
    {:ok, _} = Runtime.call(rt, a, {:initialize, b})
    assert Runtime.call(rt, a, {:peer}) == {:ok, b}
  end

  test "stopping the runtime ends every root and its tree" do
    {:ok, rt} = Runtime.start_link()
    {:ok, _} = Code.load(rt, %{"app" => @source})
    {:ok, app, _} = Runtime.spawn_root(rt, "app.App")
    {:ok, child} = Runtime.call(rt, app, {:initialize, nil})

    :ok = Runtime.stop(rt)
    assert ended?(app.pid)
    assert ended?(child.pid)
  end

  test "the control capability stops a root, and Elixir can raise its limits" do
    rt = start!(limits: [fuel: 1_000])
    {:ok, app, control} = Runtime.spawn_root(rt, "app.App")
    assert {:error, %{"kind" => "fuel"}} = Runtime.call(rt, app, {:spin, 10_000})

    # A root has no owner's limits to stay under.
    assert {:ok, nil} = Runtime.call(rt, control, {:limits, %{"fuel" => 10_000_000}})
    assert {:ok, _} = Runtime.call(rt, app, {:spin, 10_000})

    assert {:ok, nil} = Runtime.call(rt, control, {:stop})
    assert ended?(app.pid)
  end

  test "two runtimes keep their own limits and code" do
    low = start!(limits: [fuel: 1_000])
    {:ok, high} = Runtime.start_link(limits: %{fuel: 10_000_000})

    {:ok, app, _} = Runtime.spawn_root(low, "app.App")
    assert {:error, %{"kind" => "fuel"}} = Runtime.call(low, app, {:spin, 10_000})

    assert {:error, %{"kind" => "not_found"}} = Runtime.spawn_root(high, "app.App")
    {:ok, _} = Code.load(high, %{"app" => @source})
    {:ok, app, _} = Runtime.spawn_root(high, "app.App")
    assert {:ok, _} = Runtime.call(high, app, {:spin, 10_000})
  end

  test "a root's limits can be higher than the runtime's defaults" do
    rt = start!(limits: [fuel: 1_000])
    {:ok, app, _} = Runtime.spawn_root(rt, "app.App", limits: [fuel: 10_000_000])
    assert {:ok, _} = Runtime.call(rt, app, {:spin, 10_000})
    assert %{fuel: 10_000_000, cpu: 10_000_000_000} = Actor.current_limits(app.pid)
  end

  test "the message limit applies to messages between actors" do
    rt = start!(limits: [message: 100])
    {:ok, app, _} = Runtime.spawn_root(rt, "app.App")
    {:ok, _} = Runtime.call(rt, app, {:initialize, nil})
    assert {:ok, 50} = Runtime.call(rt, app, {:forward, 50})
    assert {:error, %{"kind" => "bad_value"}} = Runtime.call(rt, app, {:forward, 200})
  end

  test "send returns at once, and an error it causes goes to the runtime's errors" do
    rt = start!()
    {:ok, app, _} = Runtime.spawn_root(rt, "app.App")
    assert :ok = Runtime.send(rt, app, {:fail})
    pid = app.pid

    assert_receive {:glebe_event,
                    %{
                      actor: %Glebe.Ref{pid: ^pid},
                      definition: "App",
                      error: %{"kind" => "app_failed"}
                    }}
  end

  test "call refuses what isn't a message" do
    rt = start!()
    {:ok, app, _} = Runtime.spawn_root(rt, "app.App")
    assert {:error, %{"kind" => "type"}} = Runtime.call(rt, app, :spin)
    assert {:error, %{"kind" => "type"}} = Runtime.call(rt, app, {"spin", 1})
    assert {:error, %{"kind" => "bad_value"}} = Runtime.call(rt, app, {:spin, self()})
  end

  test "an invalid limit raises" do
    assert_raise ArgumentError, fn -> Runtime.start_link(limits: [fule: 10]) end
    rt = start!()
    assert_raise ArgumentError, fn -> Runtime.spawn_root(rt, "app.App", limits: [fuel: 0]) end
  end

  describe "turn reports" do
    test "go to a pid, for every actor in the runtime, children included" do
      rt = start!(turns: self())
      {:ok, app, _} = Runtime.spawn_root(rt, "app.App")
      {:ok, %Ref{pid: worker}} = Runtime.call(rt, app, {:initialize, nil})
      {:ok, 3} = Runtime.call(rt, app, {:forward, 3})
      {:error, _} = Runtime.call(rt, app, {:fail})
      {:error, %{"kind" => "fuel"}} = Runtime.call(rt, app, {:spin, 10_000_000})

      app_pid = app.pid

      assert_receive {:glebe_turn,
                      %{actor: %Ref{pid: ^app_pid}, definition: "App", handler: "initialize"} =
                        first}

      assert first.result == :ok and first.fuel > 0 and is_integer(first.time)
      assert is_binary(first.version)

      assert_receive {:glebe_turn,
                      %{actor: %Ref{pid: ^worker}, definition: "Worker", handler: "take"}}

      assert_receive {:glebe_turn, %{handler: "forward", result: :ok}}
      assert_receive {:glebe_turn, %{handler: "fail", result: {:error, "app_failed"}}}

      assert_receive {:glebe_turn, %{handler: "spin", result: {:error, "fuel"}, fuel: fuel}}
      assert fuel >= Actor.defaults().fuel
    end

    test "go to a function, called in the actor's process" do
      test = self()
      rt = start!(turns: fn report -> send(test, {:report, self(), report.handler}) end)
      {:ok, app, _} = Runtime.spawn_root(rt, "app.App")
      {:ok, 45} = Runtime.call(rt, app, {:spin, 10})
      app_pid = app.pid
      assert_receive {:report, ^app_pid, "spin"}
    end

    test "a function that raises is logged, and the actor goes on" do
      rt = start!(turns: fn _ -> raise "broken reporter" end)
      {:ok, app, _} = Runtime.spawn_root(rt, "app.App")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, 45} = Runtime.call(rt, app, {:spin, 10})
          assert {:ok, 3} = Runtime.call(rt, app, {:spin, 3})
        end)

      assert log =~ "broken reporter"
    end

    test "start_link refuses anything else" do
      assert_raise ArgumentError, fn -> Runtime.start_link(turns: :nope) end
      assert_raise ArgumentError, fn -> Runtime.start_link(turns: fn -> :ok end) end
    end
  end
end
