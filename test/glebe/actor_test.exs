defmodule Glebe.ActorTest do
  use ExUnit.Case, async: true

  alias Glebe.Actor

  @counter """
  actor Counter {
    count = 0

    fn add(by) {
      this.count = this.count + by
    }

    on initialize(start) {
      this.count = start
    }

    on inc(by) {
      add(by)
      return this.count
    }

    on get() {
      return this.count
    }

    on fail_after(by) {
      add(by)
      return by / 0
    }

    on spin() {
      add(1)
      while true { }
    }
  }
  """

  # The scenario's TaskList without its store and clock: tasks are kept
  # only in a field, and `created` counts additions.
  @task_list """
  fn clean_tags(tags) {
    let result = []
    for tag in tags {
      let t = String.lower(String.trim(tag))
      if !String.is_empty(t) && !List.contains(result, t) {
        List.push(result, t)
      }
    }
    return result
  }

  actor TaskList {
    tasks = {}
    next_id = 1

    fn find(id) {
      if !Map.has(this.tasks, id) {
        raise {"kind": "not_found", "message": "no task " + string(id)}
      }
      return this.tasks[id]
    }

    on add(title, tags) {
      let t = String.trim(title)
      if String.is_empty(t) {
        raise {"kind": "invalid_input", "message": "a task needs a title"}
      }
      let task = {"id": this.next_id, "title": t, "tags": clean_tags(tags), "done": false, "created": this.next_id}
      this.next_id += 1
      this.tasks[task["id"]] = task
      return task["id"]
    }

    on complete(id) {
      let task = find(id)
      task["done"] = true
    }

    on tag(id, tag) {
      let task = find(id)
      task["tags"] = clean_tags(List.concat(task["tags"], [tag]))
    }

    on remove(id) {
      find(id)
      Map.delete(this.tasks, id)
    }

    on open(tag) {
      let result = []
      for task in Map.values(this.tasks) {
        if !task["done"] && (tag == nil || List.contains(task["tags"], tag)) {
          List.push(result, task["title"])
        }
      }
      return result
    }

    on counts() {
      let open = List.count(Map.values(this.tasks), fn(t) => !t["done"])
      return {"open": open, "done": Map.len(this.tasks) - open}
    }
  }
  """

  defp start(source, name, limits \\ %{}) do
    {:ok, modules} = Glebe.load(%{"main" => source})
    {:ok, pid} = Actor.start(modules["main"], name, limits)
    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    pid
  end

  defp kind({:error, %{"kind" => kind}}), do: kind

  describe "turns" do
    test "the spec's Counter keeps its count between turns" do
      c = start(@counter, "Counter")
      assert Actor.call(c, {:get}) == {:ok, 0}
      assert Actor.call(c, {:initialize, 10}) == {:ok, nil}
      assert Actor.call(c, {:inc, 5}) == {:ok, 15}
      assert Actor.call(c, {:get}) == {:ok, 15}
    end

    test "a bare name reads and writes a field unless a local shadows it" do
      source = """
      let count = 100

      actor Bare {
        count = 0

        fn add(by) {
          count += by
        }

        on inc(by) {
          this.add(by)
          let later = fn() => count
          count = count * 2
          return later()
        }

        on shadowed(count) {
          return count + this.count
        }
      }
      """

      c = start(source, "Bare")
      assert Actor.call(c, {:inc, 3}) == {:ok, 6}
      assert Actor.call(c, {:shadowed, 1}) == {:ok, 7}
    end

    test "a failed turn leaves the state as it was" do
      c = start(@counter, "Counter")
      Actor.call(c, {:inc, 5})
      assert kind(Actor.call(c, {:fail_after, 100})) == "arithmetic"
      assert Actor.call(c, {:get}) == {:ok, 5}
    end

    test "each actor gets its own lists and maps" do
      a = start(@task_list, "TaskList")
      b = start(@task_list, "TaskList")
      Actor.call(a, {:add, "write", []})
      assert Actor.call(b, {:counts}) == {:ok, %{"open" => 0, "done" => 0}}
    end

    test "the scenario's TaskList runs its handlers" do
      t = start(@task_list, "TaskList")
      assert Actor.call(t, {:add, " Write plan ", ["Work", "work", " "]}) == {:ok, 1}
      assert Actor.call(t, {:add, "Shop", []}) == {:ok, 2}
      assert Actor.call(t, {:tag, 2, "Home"}) == {:ok, nil}
      assert Actor.call(t, {:complete, 1}) == {:ok, nil}
      assert Actor.call(t, {:open, nil}) == {:ok, ["Shop"]}
      assert Actor.call(t, {:open, "home"}) == {:ok, ["Shop"]}
      assert Actor.call(t, {:counts}) == {:ok, %{"open" => 1, "done" => 1}}

      assert Actor.call(t, {:add, "  ", []}) ==
               {:error, %{"kind" => "invalid_input", "message" => "a task needs a title"}}

      assert Actor.call(t, {:remove, 7}) ==
               {:error, %{"kind" => "not_found", "message" => "no task 7"}}

      assert Actor.call(t, {:remove, 1}) == {:ok, nil}
      assert Actor.call(t, {:counts}) == {:ok, %{"open" => 1, "done" => 0}}
    end
  end

  describe "messages" do
    test "a message names a handler and passes the rest as arguments" do
      c = start(@counter, "Counter")

      assert {:error, %{"kind" => "no_handler", "message" => message}} = Actor.call(c, {:dec, 1})
      assert message =~ ~r/\ACounter \(version [0-9a-f]{8}\) has no handler dec\z/

      assert {:error, %{"kind" => "no_handler", "message" => message}} = Actor.call(c, {:inc})

      assert message =~
               ~r/\ACounter's handler inc \(version [0-9a-f]{8}\) takes 1 arguments, not 0\z/

      assert kind(Actor.call(c, :inc)) == "type"
      assert kind(Actor.call(c, {"inc", 1})) == "type"
      assert Actor.call(c, {%Glebe.Value.Symbol{name: "inc"}, 2}) == {:ok, 2}
    end

    test "an argument with no Glebe equivalent fails the turn with bad_value" do
      c = start(@counter, "Counter")
      assert kind(Actor.call(c, {:inc, self()})) == "bad_value"
      assert Actor.call(c, {:get}) == {:ok, 0}
    end
  end

  describe "limits" do
    test "a turn that runs out of fuel is undone, the same way every time" do
      c = start(@counter, "Counter", fuel: 5_000)
      assert kind(Actor.call(c, {:spin})) == "fuel"
      first = Actor.last_fuel(c)
      assert kind(Actor.call(c, {:spin})) == "fuel"
      assert Actor.last_fuel(c) == first
      assert first > 5_000
      assert Actor.call(c, {:get}) == {:ok, 0}
    end

    test "a turn past its reduction limit fails with cpu and is undone" do
      c = start(@counter, "Counter", fuel: 10_000_000, cpu: 20_000)
      assert kind(Actor.call(c, {:spin})) == "cpu"
      assert Actor.call(c, {:get}) == {:ok, 0}
    end

    test "the watchdog ends an actor whose turn runs too long" do
      c = start(@counter, "Counter", fuel: 1_000_000_000, cpu: 1_000_000_000_000, watchdog: 50)
      assert kind(Actor.call(c, {:spin})) == "cpu"
      assert kind(Actor.call(c, {:get})) == "stopped"
    end

    test "the watchdog leaves an actor alone once its turn has ended" do
      c = start(@counter, "Counter", watchdog: 20)
      assert Actor.call(c, {:inc, 1}) == {:ok, 1}
      Process.sleep(60)
      assert Actor.call(c, {:get}) == {:ok, 1}
    end

    test "an actor past its memory limit ends" do
      source = """
      actor Hog {
        xs = []
        on grow(n) { for i in 0..n { List.push(this.xs, i) } }
      }
      """

      h = start(source, "Hog", memory: 2_000_000)
      assert kind(Actor.call(h, {:grow, 1_000_000})) == "memory"
      assert kind(Actor.call(h, {:grow, 1})) == "stopped"
    end
  end

  describe "collection" do
    test "objects the fields no longer reach are dropped between turns" do
      source = """
      actor Churn {
        keep = [1]
        on churn(n) {
          for i in 0..n { let garbage = [i, i] }
          return List.len(this.keep)
        }
      }
      """

      c = start(source, "Churn")
      assert Actor.call(c, {:churn, 2_000}) == {:ok, 1}
      {:dictionary, dict} = Process.info(c, :dictionary)
      assert Enum.count(dict, fn {key, _} -> is_integer(key) end) == 1
    end
  end
end
