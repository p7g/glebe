defmodule Glebe.RuntimesTest do
  use ExUnit.Case, async: true

  alias Glebe.{Code, Ref, Runtime, Runtimes}

  # A native actor that never answers `(:wait,)`, so a turn that calls it
  # waits until its deadline.
  defmodule Never do
    @behaviour Glebe.Native
    def init(_opts), do: {:ok, nil}
    def handle_message({:wait}, _from, state), do: {:noreply, state}
  end

  @holder """
  import "glebe/runtimes"
  import "glebe/registry"
  import "glebe/code"

  actor Holder {
    rt = nil
    ended = []

    on start(runtimes, sources, limits) {
      this.rt = Runtimes.start(runtimes, sources, limits)
      Runtimes.watch(this.rt, narrow(this, [:ended]), (:ended, "first"))
      return this.rt
    }

    on failed_start(runtimes, sources, limits) {
      try {
        Runtimes.start(runtimes, sources, limits)
      } catch err {
        return err
      }
    }

    on ended(tag, error) {
      List.push(this.ended, (tag, error["kind"]))
    }

    on heard_end() {
      return this.ended
    }

    on watch_again() {
      Runtimes.watch(this.rt, narrow(this, [:ended]), (:ended, "late"))
    }

    on spawn(name) {
      return Runtimes.spawn(this.rt, name)
    }

    on usage() {
      return Runtimes.usage(this.rt)
    }

    on limits(limits) {
      return Runtimes.limits(this.rt, limits)
    }

    on stop() {
      return Runtimes.stop(this.rt)
    }

    on within(runtimes, limits) {
      return Runtimes.within(runtimes, limits)
    }

    on registry_names() {
      return Registry.names(Runtimes.registry(this.rt))
    }

    on registry_load(sources) {
      return Map.keys(Registry.load(Runtimes.registry(this.rt), sources))
    }

    on code_load(sources) {
      return Map.keys(Code.load(Runtimes.code(this.rt), sources))
    }

    on wait() {
      return Runtimes.wait(this.rt, 30)["kind"]
    }
  }

  actor Recorder {
    heard = []

    on note(x) {
      List.push(this.heard, x)
      return "noted"
    }

    on secret() {
      return "secret"
    }

    on heard() {
      return this.heard
    }
  }

  actor Local {
    on which() {
      return "parent"
    }
  }
  """

  @child """
  actor App {
    peer = nil
    data = nil
    workers = []

    on initialize(peer) {
      this.peer = peer
    }

    on note(x) {
      return call(this.peer, (:note, x))
    }

    on secret() {
      return call(this.peer, (:secret,))
    }

    on widen() {
      return call(narrow(this.peer, [:note, :secret]), (:secret,))
    }

    on which() {
      return eval("import \\"app\\"\\nApp.which()", {})
    }

    on spin(n) {
      let t = 0
      for i in 0..n {
        t = t + i
      }
      return t
    }

    on fan(n) {
      for i in 0..n {
        List.push(this.workers, spawn(Worker)[0])
      }
      return List.len(this.workers)
    }

    on grow(n) {
      for i in 0..n {
        let w = spawn(Worker)[0]
        call(w, (:hold,))
        List.push(this.workers, w)
      }
    }

    on wait(never) {
      return call(never, (:wait,), 60)
    }

    on fail() {
      send(this, (:boom,), nil)
    }

    on boom() {
      raise {"kind": "boom", "message": "failed on purpose"}
    }
  }

  actor Worker {
    data = nil

    // Holds about 1 MB.
    on hold() {
      let s = "xxxxxxxx"
      for i in 0..17 {
        s = s + s
      }
      this.data = s
    }
  }

  fn which() {
    return "child"
  }
  """

  setup do
    test = self()
    {:ok, rt} = Runtime.start_link(on_error: &send(test, {:glebe_event, &1}))
    {:ok, _} = Code.load(rt, %{"holder" => @holder, "app" => "fn which() { return \"parent\" }"})
    {:ok, runtimes} = Runtimes.start(rt, limits: [fuel: 50_000_000, seconds: 60])
    {:ok, holder, _} = Runtime.spawn_root(rt, "holder.Holder")
    {:ok, recorder, _} = Runtime.spawn_root(rt, "holder.Recorder")
    %{rt: rt, runtimes: runtimes, holder: holder, recorder: recorder}
  end

  defp start_child(ctx, limits \\ %{}) do
    {:ok, child} =
      Runtime.call(ctx.rt, ctx.holder, {:start, ctx.runtimes, %{"app" => @child}, limits})

    {:ok, {app, control}} = Runtime.call(ctx.rt, ctx.holder, {:spawn, "app.App"})
    {:ok, nil} = Runtime.call(ctx.rt, app, {:initialize, ctx.recorder})
    {child, app, control}
  end

  defp usage(ctx) do
    {:ok, usage} = Runtime.call(ctx.rt, ctx.holder, {:usage})
    usage
  end

  # Waits up to a second for the holder to hear that the runtime ended,
  # and returns the kind.
  defp ended_kind(ctx, tries \\ 100) do
    case Runtime.call(ctx.rt, ctx.holder, {:heard_end}) do
      {:ok, [{"first", kind}]} ->
        kind

      {:ok, []} when tries > 0 ->
        Process.sleep(10)
        ended_kind(ctx, tries - 1)

      other ->
        other
    end
  end

  defp assert_ended(pid) do
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, _, _}, 500
  end

  # Returns the pid of the runtime that runs the root actor `app`: the
  # one process it monitors.
  defp runtime_of(%Ref{pid: pid}) do
    {:monitors, [process: rt]} = Process.info(pid, :monitors)
    rt
  end

  describe "isolation" do
    test "code loaded into the child doesn't change the parent's registry", ctx do
      before = Runtime.registry(ctx.rt)
      {child, app, _} = start_child(ctx)

      assert Runtime.registry(ctx.rt) == before
      assert child.pid != ctx.rt
      # The child's eval imports the child's own "app".
      assert {:ok, "child"} = Runtime.call(ctx.rt, app, {:which})

      # Loading more into the child moves only the child's names.
      assert {:ok, ["extra.Extra"]} =
               Runtime.call(
                 ctx.rt,
                 ctx.holder,
                 {:registry_load, %{"extra" => "actor Extra { }"}}
               )

      assert {:ok, ["app.App", "app.Worker", "extra.Extra"]} =
               Runtime.call(ctx.rt, ctx.holder, {:registry_names})

      assert Runtime.registry(ctx.rt) == before
    end

    test "the child can't import a module only the parent has", ctx do
      sources = %{"app" => ~s|import "holder"\nactor A { }|}

      assert {:ok, %{"kind" => "eval", "issues" => [_ | _]}} =
               Runtime.call(ctx.rt, ctx.holder, {:failed_start, ctx.runtimes, sources, nil})
    end

    test "the child starts with only the definitions it was given", ctx do
      start_child(ctx)

      assert {:error, %{"kind" => "not_found"}} =
               Runtime.call(ctx.rt, ctx.holder, {:spawn, "holder.Recorder"})
    end
  end

  describe "references across the boundary" do
    test "a parent's reference works from the child, with no more reach", ctx do
      {:ok, narrowed} = narrow_recorder(ctx)
      {_child, app, _} = start_child(ctx)
      {:ok, nil} = Runtime.call(ctx.rt, app, {:initialize, narrowed})

      assert {:ok, "noted"} = Runtime.call(ctx.rt, app, {:note, "hi"})
      assert {:ok, ["hi"]} = Runtime.call(ctx.rt, ctx.recorder, {:heard})

      assert {:error, %{"kind" => "no_handler"}} = Runtime.call(ctx.rt, app, {:secret})
      # Narrowing again in the child can't add a handler.
      assert {:error, %{"kind" => "type", "message" => message}} =
               Runtime.call(ctx.rt, app, {:widen})

      assert message =~ "doesn't reach the handler secret"
    end

    test "revoking a reference the child holds cuts it off", ctx do
      {_child, app, _} = start_child(ctx)
      {:ok, nil} = Runtime.call(ctx.rt, app, {:initialize, ctx.recorder})
      assert {:ok, "noted"} = Runtime.call(ctx.rt, app, {:note, 1})

      {:ok, _} = Code.load(ctx.rt, %{"rev" => revoker_source()})
      {:ok, rev, _} = Runtime.spawn_root(ctx.rt, "rev.Rev")
      {:ok, r} = Runtime.call(ctx.rt, rev, {:make, ctx.recorder})
      {:ok, nil} = Runtime.call(ctx.rt, app, {:initialize, r})
      assert {:ok, "noted"} = Runtime.call(ctx.rt, app, {:note, 2})
      {:ok, nil} = Runtime.call(ctx.rt, rev, {:revoke})
      assert {:error, %{"kind" => "revoked"}} = Runtime.call(ctx.rt, app, {:note, 3})
    end
  end

  defp narrow_recorder(ctx) do
    {:ok, _} =
      Code.load(ctx.rt, %{"nar" => "actor N { on make(r) { return narrow(r, [:note]) } }"})

    {:ok, n, _} = Runtime.spawn_root(ctx.rt, "nar.N")
    Runtime.call(ctx.rt, n, {:make, ctx.recorder})
  end

  defp revoker_source do
    """
    actor Rev {
      revoker = nil
      on make(r) {
        let pair = revocable(r)
        this.revoker = pair[1]
        return pair[0]
      }
      on revoke() {
        call(this.revoker, (:revoke,))
      }
    }
    """
  end

  describe "limits" do
    test "fuel: going over ends the runtime and tells the holder", ctx do
      {_child, app, _} = start_child(ctx, %{"fuel" => 1_000_000})
      assert %{"limits" => %{"fuel" => 1_000_000}, "ended" => nil} = usage(ctx)

      results = for _ <- 1..10, do: Runtime.call(ctx.rt, app, {:spin, 30_000})
      assert {:error, %{"kind" => "stopped"}} = List.last(results)

      assert ended_kind(ctx) == "fuel"
      assert %{"ended" => %{"kind" => "fuel"}, "fuel" => fuel} = usage(ctx)
      assert fuel > 1_000_000
    end

    test "memory: going over ends the runtime", ctx do
      {_child, app, _} = start_child(ctx, %{"memory" => 4_000_000})
      # Each worker holds about 1 MB, under the runtime's limit alone.
      Runtime.call(ctx.rt, app, {:grow, 8})
      assert ended_kind(ctx) == "memory"
      assert %{"ended" => %{"kind" => "memory"}} = usage(ctx)
    end

    test "actors: a spawn past the limit raises limits, and the runtime goes on", ctx do
      {_child, app, _} = start_child(ctx, %{"actors" => 5})
      assert {:error, %{"kind" => "limits"}} = Runtime.call(ctx.rt, app, {:fan, 10})
      # The failed turn rolled back, but the workers it spawned still live.
      assert %{"actors" => 5, "ended" => nil} = usage(ctx)
      Process.sleep(80)
      assert {:ok, []} = Runtime.call(ctx.rt, ctx.holder, {:heard_end})
      assert {:ok, 0} = Runtime.call(ctx.rt, app, {:spin, 0})

      assert {:error, %{"kind" => "limits"}} =
               Runtime.call(ctx.rt, ctx.holder, {:spawn, "app.Worker"})

      # Raising the limit lets spawns through again.
      assert {:ok, nil} = Runtime.call(ctx.rt, ctx.holder, {:limits, %{"actors" => 7}})
      assert {:ok, {_worker, _}} = Runtime.call(ctx.rt, ctx.holder, {:spawn, "app.Worker"})
    end

    test "seconds: running too long ends the runtime", ctx do
      {_child, app, _} = start_child(ctx, %{"seconds" => 0.1})
      assert {:ok, _} = Runtime.call(ctx.rt, app, {:spin, 10})
      assert ended_kind(ctx) == "time"
      assert {:error, %{"kind" => "stopped"}} = Runtime.call(ctx.rt, app, {:spin, 10})
      assert %{"seconds" => seconds} = usage(ctx)
      assert seconds >= 0.1
    end

    test "limits can't exceed the reference's, and within lowers them", ctx do
      assert {:ok, %{"kind" => "limits"}} =
               Runtime.call(
                 ctx.rt,
                 ctx.holder,
                 {:failed_start, ctx.runtimes, %{"app" => @child}, %{"fuel" => 60_000_000}}
               )

      {:ok, lower} = Runtime.call(ctx.rt, ctx.holder, {:within, ctx.runtimes, %{"fuel" => 1000}})

      assert {:ok, %{"kind" => "limits"}} =
               Runtime.call(
                 ctx.rt,
                 ctx.holder,
                 {:failed_start, lower, %{"app" => @child}, %{"fuel" => 2000}}
               )

      assert {:error, %{"kind" => "limits"}} =
               Runtime.call(ctx.rt, ctx.holder, {:within, lower, %{"fuel" => 2000}})

      # A limit left out takes the reference's.
      {:ok, _} = Runtime.call(ctx.rt, ctx.holder, {:start, lower, %{"app" => @child}, nil})
      assert %{"limits" => %{"fuel" => 1000, "seconds" => 60}} = usage(ctx)

      assert {:ok, %{"kind" => "type"}} =
               Runtime.call(
                 ctx.rt,
                 ctx.holder,
                 {:failed_start, ctx.runtimes, %{"app" => @child}, %{"cpu" => 1}}
               )
    end

    test "the holder can raise and lower limits within its own", ctx do
      {_child, app, _} = start_child(ctx, %{"fuel" => 1_000_000})
      assert {:ok, nil} = Runtime.call(ctx.rt, ctx.holder, {:limits, %{"fuel" => 20_000_000}})
      for _ <- 1..10, do: {:ok, _} = Runtime.call(ctx.rt, app, {:spin, 30_000})
      assert %{"ended" => nil, "limits" => %{"fuel" => 20_000_000}} = usage(ctx)

      assert {:error, %{"kind" => "limits"}} =
               Runtime.call(ctx.rt, ctx.holder, {:limits, %{"fuel" => 60_000_000}})

      # A limit below what it used ends it.
      assert {:ok, nil} = Runtime.call(ctx.rt, ctx.holder, {:limits, %{"fuel" => 1000}})
      assert ended_kind(ctx) == "fuel"
    end
  end

  describe "code and waiting" do
    test "the code loader loads against the child's registry and moves no name", ctx do
      start_child(ctx)
      probe = "import \"app\"\nactor Probe {\n  on which() { return App.which() }\n}\n"

      # The load returns the module it imports, as the child has it.
      assert {:ok, ["app.App", "app.Worker", "probe.Probe"]} =
               Runtime.call(ctx.rt, ctx.holder, {:code_load, %{"probe" => probe}})

      assert {:ok, ["app.App", "app.Worker"]} =
               Runtime.call(ctx.rt, ctx.holder, {:registry_names})
    end

    test "waiting returns the error that ended the runtime, at once after it ended", ctx do
      {child, _app, _} = start_child(ctx)
      waiter = Task.async(fn -> Runtime.call(ctx.rt, ctx.holder, {:wait}, timeout: 5_000) end)
      Process.sleep(20)
      assert Task.yield(waiter, 0) == nil

      assert {:ok, nil} = Runtime.call(ctx.rt, child, {:stop})
      assert {:ok, "stopped"} = Task.await(waiter)
      assert {:ok, "stopped"} = Runtime.call(ctx.rt, ctx.holder, {:wait})
    end

    test "a runtime that runs out of time ends the wait", ctx do
      start_child(ctx, %{"seconds" => 1})
      assert {:ok, "time"} = Runtime.call(ctx.rt, ctx.holder, {:wait}, timeout: 5_000)
    end
  end

  describe "ending" do
    test "the child's end leaves the parent running", ctx do
      {child, app, _} = start_child(ctx)
      child_rt = runtime_of(app)
      Process.exit(child_rt, :kill)
      assert_ended(app.pid)

      assert ended_kind(ctx) == "internal"
      assert Process.alive?(ctx.rt)
      assert Process.alive?(child.pid)
      assert {:ok, []} = Runtime.call(ctx.rt, ctx.recorder, {:heard})
      assert {:error, %{"kind" => "stopped"}} = Runtime.call(ctx.rt, app, {:spin, 1})

      assert {:error, %{"kind" => "stopped"}} =
               Runtime.call(ctx.rt, ctx.holder, {:spawn, "app.App"})

      # A watch after the end is answered at once.
      {:ok, nil} = Runtime.call(ctx.rt, ctx.holder, {:watch_again})
      Process.sleep(20)

      assert {:ok, [{"first", "internal"}, {"late", "internal"}]} =
               Runtime.call(ctx.rt, ctx.holder, {:heard_end})
    end

    test "stopping ends every actor in the child at once, even mid-turn", ctx do
      {:ok, never} = Glebe.Native.start(ctx.rt, Never)
      {_child, app, _} = start_child(ctx)
      {:ok, 3} = Runtime.call(ctx.rt, app, {:fan, 3})
      {:ok, {worker, _}} = Runtime.call(ctx.rt, ctx.holder, {:spawn, "app.Worker"})
      child_rt = runtime_of(app)

      caller = Task.async(fn -> Runtime.call(ctx.rt, app, {:wait, never}, timeout: 60_000) end)
      Process.sleep(20)
      refs = for pid <- [app.pid, worker.pid, child_rt], do: Process.monitor(pid)

      assert {:ok, nil} = Runtime.call(ctx.rt, ctx.holder, {:stop})
      for ref <- refs, do: assert_receive({:DOWN, ^ref, :process, _, _}, 200)
      assert {:error, %{"kind" => "stopped"}} = Task.await(caller)
      assert %{"ended" => %{"kind" => "stopped"}, "actors" => 0} = usage(ctx)
      assert ended_kind(ctx) == "stopped"
    end

    test "the parent runtime's end ends the child's", ctx do
      {_child, app, _} = start_child(ctx)
      child_rt = runtime_of(app)
      Process.unlink(ctx.rt)
      Runtime.stop(ctx.rt)
      assert_ended(child_rt)
      assert_ended(app.pid)
    end

    test "errors no child code receives reach the parent's on_error", ctx do
      {_child, app, _} = start_child(ctx)
      {:ok, nil} = Runtime.call(ctx.rt, app, {:fail})
      assert_receive {:glebe_event, %{error: %{"kind" => "boom"}, definition: "App"}}, 500
    end
  end

  describe "a trial" do
    @trial """
    import "glebe/runtimes"

    actor Trial {
      on run(runtimes, sources, script, messages) {
        let model = spawn(Model)[0]
        call(model, (:initialize, script))
        let owner = spawn(Owner)[0]
        let rt = Runtimes.start(runtimes, sources, {"fuel": 5000000, "actors": 20, "seconds": 10})
        let agent = Runtimes.spawn(rt, "agent.Agent")[0]
        call(agent, (:initialize, narrow(model, [:complete]), narrow(owner, [:hear])))
        let replies = []
        for m in messages {
          List.push(replies, call(agent, (:say, m)))
        }
        let usage = Runtimes.usage(rt)
        Runtimes.stop(rt)
        return {
          "replies": replies,
          "heard": call(owner, (:heard,)),
          "fuel": usage["fuel"],
          "turns": usage["turns"],
          "actors": usage["actors"],
          "ended": Runtimes.usage(rt)["ended"]["kind"]
        }
      }
    }

    actor Model {
      script = nil
      next = 0

      on initialize(script) {
        this.script = script
      }

      on complete(prompt) {
        let reply = this.script[this.next]
        this.next = this.next + 1
        return reply
      }
    }

    actor Owner {
      heard = []

      on hear(m) {
        List.push(this.heard, m)
      }

      on heard() {
        return this.heard
      }
    }
    """

    @agent """
    actor Agent {
      model = nil
      owner = nil
      log = nil

      on initialize(model, owner) {
        this.model = model
        this.owner = owner
        this.log = spawn(Log)[0]
      }

      on say(text) {
        call(this.log, (:add, text))
        let reply = call(this.model, (:complete, text))
        call(this.owner, (:hear, (:reply, reply, call(this.log, (:count,)))))
        return reply
      }
    }

    actor Log {
      lines = []

      on add(line) {
        List.push(this.lines, line)
      }

      on count() {
        return List.len(this.lines)
      }
    }
    """

    test "loads a program, scripts its messages and checks its replies", ctx do
      {:ok, _} = Code.load(ctx.rt, %{"trial" => @trial})
      {:ok, trial, _} = Runtime.spawn_root(ctx.rt, "trial.Trial")

      assert {:ok, report} =
               Runtime.call(
                 ctx.rt,
                 trial,
                 {:run, ctx.runtimes, %{"agent" => @agent}, ["Hi!", "42"],
                  ["hello", "what is 6 * 7"]}
               )

      assert report["replies"] == ["Hi!", "42"]
      assert report["heard"] == [{:reply, "Hi!", 1}, {:reply, "42", 2}]
      assert report["actors"] == 2
      assert report["turns"] >= 7
      assert report["fuel"] > 0
      assert report["ended"] == "stopped"
    end
  end
end
