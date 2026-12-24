defmodule Experiments.Style.Checks do
  @moduledoc """
  The hidden tests: what each task's program must do, checked by running
  it with Glebe.

  Each check runs in a runtime of its own, so one failure can't cause
  another. A check passes when its function returns without raising.
  """

  alias Glebe.{Code, Runtime}

  # Stands in for the programs outside the answer: a person's chat client
  # and the backend that does the services' work.
  @outside """
  actor Client {
    seen = []
    on message(room, number, user, text) { List.push(this.seen, ("message", room, number, user, text)) }
    on topic(room, text) { List.push(this.seen, ("topic", room, text)) }
    on closed(room) { List.push(this.seen, ("closed", room)) }
    on seen() { return this.seen }
  }

  actor Backend {
    log = []
    broken = nil
    on break_on(value) { this.broken = value }
    on find(query) { return work("find", query) }
    on deliver(to, text) { return work("deliver", to) }
    on render(name) { return work("render", name) }
    on log() { return this.log }
    fn work(what, value) {
      if value == this.broken {
        raise {"kind": "backend_down", "message": "cannot do " + value}
      }
      List.push(this.log, what + " " + value)
      return what + ":" + value
    }
  }
  """

  @doc """
  Runs `task`'s checks on `sources`, a map from module path to source
  text. The desk's checks upgrade to `sources` a desk that runs the
  existing code in `style`. Returns a list of `%{name:, passed:,
  reason:}`.
  """
  def run(task, sources, style \\ nil) do
    task
    |> checks()
    |> Task.async_stream(fn {name, fun} -> check(task, sources, style, name, fun) end,
      max_concurrency: 4,
      timeout: 30_000,
      on_timeout: :kill_task,
      zip_input_on_exit: true
    )
    |> Enum.map(fn
      {:ok, result} -> result
      {:exit, {{name, _}, reason}} -> %{name: name, passed: false, reason: inspect(reason)}
    end)
  end

  @doc """
  Returns how many live actors the program gains when it is given five
  more things: jobs, rooms, users or teams. Returns nil when it fails.
  """
  def actors_gained(task, sources, style \\ nil) do
    app = boot(task, sources, style)
    before = Runtime.usage(app.rt).actors

    for n <- 1..5 do
      case task do
        "jobs" -> ok!(app, {:submit, "job#{n}", n})
        "rooms" -> ok!(app, {:open, "room#{n}", "topic"})
        "credits" -> ok!(app, {:search, "user#{n}", "query"})
        "desk" -> ok!(app, {:create_team, "team#{n}", 3})
      end
    end

    Runtime.usage(app.rt).actors - before
  rescue
    _ -> nil
  end

  defp check(task, sources, style, name, fun) do
    fun.(boot(task, sources, style))
    %{name: name, passed: true, reason: nil}
  rescue
    e -> %{name: name, passed: false, reason: e |> Exception.message() |> String.slice(0, 600)}
  end

  # The desk's checks start from the old program with tickets in it, and
  # move it to `sources` as the task says the host does.
  defp boot("desk", sources, style) do
    rt = start(Experiments.Style.Tasks.existing(style))
    {:ok, ref, control} = Runtime.spawn_root(rt, "desk.Desk")
    app = %{rt: rt, app: ref}
    ok!(app, {:initialize})
    ok!(app, {:open, "ann", "printer broken"})
    ok!(app, {:open, "bob", "no sound"})
    ok!(app, {:open, "cy", "lost key"})
    ok!(app, {:assign, 1, "kim"})
    ok!(app, {:reply, 1, "hello"})
    ok!(app, {:close, 2, "fixed"})
    upgrade!(app, control, sources)
  end

  defp boot(task, sources, _style) do
    rt = start(sources)
    {:ok, ref, _control} = Runtime.spawn_root(rt, "app.App")
    app = %{rt: rt, app: ref}

    if task == "credits" do
      backend = outside(app, "Backend")
      ok!(app, {:initialize, backend, 20})
      Map.put(app, :backend, backend)
    else
      ok!(app, {:initialize})
      app
    end
  end

  defp start(sources) do
    {:ok, rt} = Runtime.start_link(on_error: fn _ -> :ok end)
    {:ok, _} = Code.load(rt, Map.put(sources, "outside_programs", @outside))
    rt
  end

  defp upgrade!(app, control, sources) do
    {:ok, _} = Code.load(app.rt, sources)

    case Runtime.upgrade(app.rt, control, %{}) do
      {:ok, _} -> app
      {:error, e} -> raise "the upgrade failed: #{inspect(e)}"
    end
  end

  defp outside(app, name) do
    {:ok, ref, _} = Runtime.spawn_root(app.rt, "outside_programs." <> name)
    ref
  end

  defp ok!(app, message, ref \\ nil) do
    case Runtime.call(app.rt, ref || app.app, message) do
      {:ok, value} -> value
      {:error, e} -> raise "#{inspect(message)} raised #{inspect(e)}"
    end
  end

  defp expect(app, message, wanted) do
    got = ok!(app, message)

    if got != wanted,
      do: raise("#{inspect(message)} gave #{inspect(got)}, not #{inspect(wanted)}")
  end

  defp fails(app, message, kind) do
    case Runtime.call(app.rt, app.app, message) do
      {:error, %{"kind" => ^kind} = e} -> e
      other -> raise "#{inspect(message)} gave #{inspect(other)}, not an error of kind #{kind}"
    end
  end

  # Waits for messages that were sent, not called, to arrive.
  defp sees(app, client, wanted, tries \\ 40) do
    got = ok!(app, {:seen}, client)

    cond do
      got == wanted -> :ok
      tries == 0 -> raise "a client saw #{inspect(got)}, not #{inspect(wanted)}"
      true -> Process.sleep(10) && sees(app, client, wanted, tries - 1)
    end
  end

  defp checks("jobs") do
    [
      {"a job runs and finishes",
       fn a ->
         expect(a, {:submit, "resize", 5}, 1)
         expect(a, {:show, 1}, "#1 resize: waiting")
         expect(a, {:claim, "w1", 40}, {1, "resize"})
         expect(a, {:show, 1}, "#1 resize: running on w1 since 40")
         ok!(a, {:finish, 1, "3 files", 52})
         expect(a, {:show, 1}, "#1 resize: done by w1 in 12s: 3 files")
       end},
      {"jobs are claimed in order",
       fn a ->
         for t <- ["a", "b", "c"], do: ok!(a, {:submit, t, 0})
         expect(a, {:claim, "w", 1}, {1, "a"})
         expect(a, {:claim, "w", 1}, {2, "b"})
         ok!(a, {:fail, 1, "oops", 2})
         expect(a, {:claim, "w", 3}, {1, "a"})
         expect(a, {:claim, "w", 3}, {3, "c"})
         expect(a, {:claim, "w", 3}, nil)
       end},
      {"a job fails for good the third time",
       fn a ->
         ok!(a, {:submit, "x", 0})
         ok!(a, {:claim, "w", 1})
         ok!(a, {:fail, 1, "e1", 2})
         expect(a, {:show, 1}, "#1 x: waiting, failed 1 times, last: e1")
         ok!(a, {:claim, "w", 3})
         ok!(a, {:fail, 1, "e2", 4})
         expect(a, {:show, 1}, "#1 x: waiting, failed 2 times, last: e2")
         ok!(a, {:claim, "w", 5})
         ok!(a, {:fail, 1, "e3", 6})
         expect(a, {:show, 1}, "#1 x: failed 3 times, last: e3")
         expect(a, {:claim, "w", 7}, nil)
         fails(a, {:cancel, 1, "no"}, "wrong_state")
       end},
      {"a retried job is timed from its last claim",
       fn a ->
         ok!(a, {:submit, "x", 0})
         ok!(a, {:claim, "w1", 1})
         ok!(a, {:fail, 1, "e1", 2})
         ok!(a, {:claim, "w2", 10})
         ok!(a, {:finish, 1, "ok", 14})
         expect(a, {:show, 1}, "#1 x: done by w2 in 4s: ok")
       end},
      {"cancelling",
       fn a ->
         ok!(a, {:submit, "x", 0})
         ok!(a, {:submit, "y", 0})
         ok!(a, {:cancel, 1, "not needed"})
         expect(a, {:show, 1}, "#1 x: cancelled: not needed")
         expect(a, {:claim, "w", 1}, {2, "y"})
         ok!(a, {:cancel, 2, "late"})
         fails(a, {:finish, 2, "r", 3}, "wrong_state")
         expect(a, {:show, 2}, "#2 y: cancelled: late")
       end},
      {"expiring",
       fn a ->
         for t <- ["a", "b", "c"], do: ok!(a, {:submit, t, 0})
         ok!(a, {:claim, "w", 0})
         ok!(a, {:claim, "w", 30})
         expect(a, {:expire, 59}, 0)
         expect(a, {:expire, 60}, 1)
         expect(a, {:show, 1}, "#1 a: waiting, failed 1 times, last: timed out")
         expect(a, {:show, 2}, "#2 b: running on w since 30")
         expect(a, {:expire, 90}, 1)
       end},
      {"the summary",
       fn a ->
         for t <- ["a", "b", "c", "d"], do: ok!(a, {:submit, t, 0})
         ok!(a, {:claim, "w", 0})
         ok!(a, {:claim, "w", 0})
         ok!(a, {:finish, 1, "r", 1})
         ok!(a, {:cancel, 4, "no"})
         expect(a, {:summary}, {1, 1, 1, 0, 1})
       end},
      {"errors",
       fn a ->
         ok!(a, {:submit, "x", 0})
         fails(a, {:show, 9}, "not_found")
         fails(a, {:finish, 9, "r", 1}, "not_found")
         fails(a, {:finish, 1, "r", 1}, "wrong_state")
         fails(a, {:fail, 1, "r", 1}, "wrong_state")
         expect(a, {:show, 1}, "#1 x: waiting")
       end}
    ]
  end

  defp checks("rooms") do
    join = fn a, room, user ->
      client = outside(a, "Client")
      ok!(a, {:join, room, user, client})
      client
    end

    [
      {"posting reaches the other members",
       fn a ->
         ok!(a, {:open, "lobby", "welcome"})
         ann = join.(a, "lobby", "ann")
         bob = join.(a, "lobby", "bob")
         expect(a, {:post, "lobby", "ann", "hello"}, 1)
         expect(a, {:post, "lobby", "bob", "hi"}, 2)
         sees(a, bob, [{"message", "lobby", 1, "ann", "hello"}])
         sees(a, ann, [{"message", "lobby", 2, "bob", "hi"}])
       end},
      {"rooms are separate",
       fn a ->
         ok!(a, {:open, "a", "t"})
         ok!(a, {:open, "b", "t"})
         ann = join.(a, "a", "ann")
         join.(a, "b", "bob")
         expect(a, {:post, "b", "bob", "x"}, 1)
         expect(a, {:post, "a", "ann", "y"}, 1)
         expect(a, {:history, "a", 5}, ["1 ann: y"])
         expect(a, {:members, "b"}, ["bob"])
         sees(a, ann, [])
       end},
      {"history keeps 50",
       fn a ->
         ok!(a, {:open, "a", "t"})
         join.(a, "a", "ann")
         for n <- 1..55, do: ok!(a, {:post, "a", "ann", "m#{n}"})
         expect(a, {:history, "a", 2}, ["54 ann: m54", "55 ann: m55"])
         expect(a, {:history, "a", 80}, for(n <- 6..55, do: "#{n} ann: m#{n}"))
         expect(a, {:show, "a"}, "a: t, 1 members, 55 messages")
       end},
      {"muting",
       fn a ->
         ok!(a, {:open, "a", "t"})
         join.(a, "a", "ann")
         ok!(a, {:mute, "a", "ann"})
         fails(a, {:post, "a", "ann", "x"}, "muted")
         ok!(a, {:unmute, "a", "ann"})
         expect(a, {:post, "a", "ann", "x"}, 1)
         fails(a, {:mute, "a", "bob"}, "not_member")
       end},
      {"the topic",
       fn a ->
         ok!(a, {:open, "a", "t"})
         ann = join.(a, "a", "ann")
         ok!(a, {:topic, "a", "new"})
         sees(a, ann, [{"topic", "a", "new"}])
         expect(a, {:show, "a"}, "a: new, 1 members, 0 messages")
       end},
      {"leaving and disconnecting",
       fn a ->
         for r <- ["c", "a", "b"], do: ok!(a, {:open, r, "t"})
         for r <- ["a", "b"], u <- ["ann", "bob"], do: join.(a, r, u)
         expect(a, {:members, "a"}, ["ann", "bob"])
         ok!(a, {:leave, "a", "bob"})
         expect(a, {:disconnect, "ann"}, 2)
         expect(a, {:members, "a"}, [])
         expect(a, {:members, "b"}, ["bob"])
         expect(a, {:disconnect, "zed"}, 0)
         expect(a, {:rooms}, ["a", "b", "c"])
       end},
      {"closing",
       fn a ->
         ok!(a, {:open, "a", "t"})
         ann = join.(a, "a", "ann")
         ok!(a, {:post, "a", "ann", "x"})
         ok!(a, {:close, "a"})
         sees(a, ann, [{"closed", "a"}])
         fails(a, {:post, "a", "ann", "x"}, "not_found")
         expect(a, {:rooms}, [])
         ok!(a, {:open, "a", "again"})
         expect(a, {:show, "a"}, "a: again, 0 members, 0 messages")
       end},
      {"errors",
       fn a ->
         ok!(a, {:open, "a", "t"})
         join.(a, "a", "ann")
         fails(a, {:open, "a", "t"}, "exists")
         fails(a, {:join, "a", "ann", outside(a, "Client")}, "already_member")
         fails(a, {:leave, "a", "bob"}, "not_member")
         fails(a, {:post, "a", "bob", "x"}, "not_member")
         fails(a, {:members, "z"}, "not_found")
         fails(a, {:close, "z"}, "not_found")
       end}
    ]
  end

  defp checks("credits") do
    log = fn a -> ok!(a, {:log}, a.backend) end

    [
      {"each service works and costs its price",
       fn a ->
         expect(a, {:search, "ann", "cats"}, "find:cats")
         expect(a, {:left, "ann"}, 19)
         expect(a, {:mail, "ann", "bob", "hi"}, nil)
         expect(a, {:left, "ann"}, 17)
         expect(a, {:export, "ann", "book"}, "render:book")
         expect(a, {:left, "ann"}, 7)
         expect(a, {:left, "bob"}, 20)
       end},
      {"without credits nothing is called",
       fn a ->
         ok!(a, {:export, "ann", "a"})
         ok!(a, {:mail, "ann", "bob", "hi"})
         fails(a, {:export, "ann", "b"}, "no_credits")
         expect(a, {:left, "ann"}, 8)
         if log.(a) != ["render a", "deliver bob"], do: raise("the backend was called")
       end},
      {"a failed call gives the credits back",
       fn a ->
         ok!(a, {:break_on, "bad"}, a.backend)
         fails(a, {:search, "ann", "bad"}, "backend_down")
         fails(a, {:mail, "ann", "bad", "x"}, "backend_down")
         fails(a, {:export, "ann", "bad"}, "backend_down")
         expect(a, {:left, "ann"}, 20)
       end},
      {"a failed call isn't counted as used",
       fn a ->
         ok!(a, {:break_on, "bad"}, a.backend)
         fails(a, {:export, "ann", "bad"}, "backend_down")
         ok!(a, {:search, "ann", "q"})
         expect(a, {:used}, %{"search" => 1, "mail" => 0, "export" => 0})
       end},
      {"mailing a list",
       fn a ->
         expect(a, {:mail_all, "ann", ["a", "b", "c"], "x"}, 3)
         expect(a, {:left, "ann"}, 14)
         ok!(a, {:export, "ann", "z"})
         expect(a, {:mail_all, "ann", ["a", "b", "c"], "x"}, 2)
         expect(a, {:left, "ann"}, 0)
       end},
      {"a failure ends the mailing",
       fn a ->
         ok!(a, {:break_on, "bad"}, a.backend)
         fails(a, {:mail_all, "ann", ["a", "bad", "c"], "x"}, "backend_down")
         expect(a, {:left, "ann"}, 18)
         if log.(a) != ["deliver a"], do: raise("the log is #{inspect(log.(a))}")
       end},
      {"topping up and a new day",
       fn a ->
         ok!(a, {:top_up, "ann", 5})
         expect(a, {:left, "ann"}, 25)
         ok!(a, {:export, "bob", "z"})
         ok!(a, {:new_day})
         expect(a, {:left, "ann"}, 20)
         expect(a, {:left, "bob"}, 20)
         expect(a, {:used}, %{"search" => 0, "mail" => 0, "export" => 0})
       end}
    ]
  end

  defp checks("desk") do
    [
      {"the tickets survive",
       fn a ->
         expect(a, {:show, 1}, "#1 ann: printer broken (open, with kim, 1 replies) [general]")
         expect(a, {:show, 2}, "#2 bob: no sound (closed, 0 replies, fixed) [general]")
         expect(a, {:team, "general"}, "general: 2 open, 0 members, limit 100")
         expect(a, {:counts}, {2, 1})
       end},
      {"old messages still work",
       fn a ->
         expect(a, {:open, "dee", "new"}, 4)
         ok!(a, {:reply, 3, "hi"})
         ok!(a, {:close, 3, "found"})
         ok!(a, {:reopen, 2})
         ok!(a, {:assign, 3 - 1, "lee"})
         expect(a, {:show, 2}, "#2 bob: no sound (open, with lee, 0 replies) [general]")
         expect(a, {:show, 3}, "#3 cy: lost key (closed, 1 replies, found) [general]")

         if List.last(ok!(a, {:notices})) != "bob: lee is looking at \"no sound\"",
           do: raise("the notices are lost")
       end},
      {"tickets in a team",
       fn a ->
         ok!(a, {:create_team, "it", 2})
         ok!(a, {:add_member, "it", "kim"})
         ok!(a, {:add_member, "it", "kim"})
         expect(a, {:open_in, "it", "dee", "wifi"}, 4)
         expect(a, {:show, 4}, "#4 dee: wifi (open, 0 replies) [it]")
         expect(a, {:team, "it"}, "it: 1 open, 1 members, limit 2")
         fails(a, {:assign, 4, "lee"}, "not_member")
         ok!(a, {:assign, 4, "kim"})
         expect(a, {:show, 4}, "#4 dee: wifi (open, with kim, 0 replies) [it]")
       end},
      {"the limit counts open tickets in the team",
       fn a ->
         ok!(a, {:create_team, "it", 2})
         ok!(a, {:add_member, "it", "kim"})
         for s <- ["a", "b", "c"], do: ok!(a, {:open_in, "it", "dee", s})
         ok!(a, {:assign, 4, "kim"})
         ok!(a, {:assign, 5, "kim"})
         fails(a, {:assign, 6, "kim"}, "busy")
         ok!(a, {:assign, 5, "kim"})
         ok!(a, {:close, 4, "done"})
         ok!(a, {:assign, 6, "kim"})
       end},
      {"pausing",
       fn a ->
         ok!(a, {:create_team, "it", 2})
         ok!(a, {:pause, "it", "holiday"})
         e = fails(a, {:open_in, "it", "dee", "x"}, "paused")
         unless e["message"] =~ "holiday", do: raise("the message lacks the reason")
         fails(a, {:move, 1, "it"}, "paused")
         expect(a, {:team, "it"}, "it: 0 open, 0 members, limit 2, paused: holiday")
         ok!(a, {:resume, "it"})
         expect(a, {:open_in, "it", "dee", "x"}, 4)
         expect(a, {:team, "it"}, "it: 1 open, 0 members, limit 2")
         ok!(a, {:pause, "general", "move"})
         fails(a, {:open, "dee", "x"}, "paused")
       end},
      {"moving",
       fn a ->
         ok!(a, {:create_team, "it", 2})
         ok!(a, {:move, 1, "it"})
         expect(a, {:show, 1}, "#1 ann: printer broken (open, 1 replies) [it]")
         expect(a, {:team, "general"}, "general: 1 open, 0 members, limit 100")
         expect(a, {:team, "it"}, "it: 1 open, 0 members, limit 2")
         fails(a, {:move, 2, "it"}, "wrong_state")
       end},
      {"errors",
       fn a ->
         fails(a, {:create_team, "general", 1}, "exists")
         fails(a, {:team, "x"}, "not_found")
         fails(a, {:open_in, "x", "dee", "s"}, "not_found")
         fails(a, {:move, 1, "x"}, "not_found")
         fails(a, {:show, 77}, "not_found")
       end}
    ]
  end

  @doc """
  Returns whether a desk spawned from `sources`, rather than upgraded to
  them, opens tickets in the team `general`.
  """
  def fresh_desk(sources) do
    rt = start(sources)
    {:ok, ref, _} = Runtime.spawn_root(rt, "desk.Desk")
    app = %{rt: rt, app: ref}
    ok!(app, {:initialize})
    expect(app, {:open, "ann", "x"}, 1)
    expect(app, {:show, 1}, "#1 ann: x (open, 0 replies) [general]")
    %{name: "a fresh desk", passed: true, reason: nil}
  rescue
    e -> %{name: "a fresh desk", passed: false, reason: Exception.message(e)}
  end
end
