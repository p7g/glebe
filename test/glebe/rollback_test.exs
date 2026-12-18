defmodule Glebe.RollbackTest do
  use ExUnit.Case, async: true

  alias Glebe.{Actor, Heap, Turn}

  # Each failing handler changes every kind of object the actor holds,
  # directly, in a nested call and inside a `try` that catches, allocates
  # new objects and stores them in old ones, then fails.
  @source """
  fn touch(xs, m) {
    xs[1] = "nested"
    m["nested"] = [1, 2]
    Map.delete(m, "a")
  }

  actor Store {
    xs = [1, 2, 3]
    m = {"a": 1, "b": [4]}
    counter = nil

    on setup() {
      let c = 0
      this.counter = fn() {
        c += 1
        return c
      }
    }

    fn change() {
      this.xs[0] = 100
      List.push(this.xs, [5])
      List.pop(this.xs)
      this.xs = List.sort(this.xs)
      this.m["b"][0] = "inner"
      this.m["c"] = {"fresh": [6]}
      let f = this.counter
      f()
      touch(this.xs, this.m)
      try {
        List.push(this.xs, "in try")
        this.m["try"] = 1
        f()
        raise {"kind": "caught"}
      } catch err { }
    }

    on fail_error() {
      change()
      return 1 / 0
    }

    on fail_raise() {
      change()
      raise {"kind": "mine", "list": this.xs}
    }

    on fail_fuel() {
      change()
      while true { List.push(this.xs, [0]) }
    }

    on succeed() {
      change()
    }

    on state() {
      let f = this.counter
      return (this.xs, this.m, f())
    }
  }
  """

  defp start(limits \\ %{}) do
    {:ok, modules} = Glebe.load(%{"main" => @source})
    {:ok, pid} = Actor.start(modules["main"], "Store", limits)
    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    {:ok, nil} = Actor.call(pid, {:setup})
    pid
  end

  defp object_count(pid) do
    {:dictionary, dict} = Process.info(pid, :dictionary)
    Enum.count(dict, fn {key, _} -> is_integer(key) end)
  end

  test "a failed turn undoes list, map and box writes and allocations" do
    a = start(%{fuel: 100_000})
    objects = object_count(a)

    assert {:error, %{"kind" => "arithmetic"}} = Actor.call(a, {:fail_error})
    assert {:error, %{"kind" => "mine", "list" => list}} = Actor.call(a, {:fail_raise})
    # The error is built before the turn is undone.
    assert list == [2, "nested", 100, "in try"]
    assert {:error, %{"kind" => "fuel"}} = Actor.call(a, {:fail_fuel})

    assert object_count(a) == objects
    # The box behind the counter was never incremented by a failed turn.
    assert Actor.call(a, {:state}) == {:ok, {[1, 2, 3], %{"a" => 1, "b" => [4]}, 1}}
  end

  test "a successful turn keeps its changes, and a later failure undoes only its own" do
    a = start()
    assert Actor.call(a, {:succeed}) == {:ok, nil}
    {:ok, {xs, m, 3}} = Actor.call(a, {:state})
    assert {:error, _} = Actor.call(a, {:fail_error})
    assert Actor.call(a, {:state}) == {:ok, {xs, m, 4}}
  end

  test "Turn.run leaves the heap as it was after an error" do
    {{:obj, id} = list, heap} = Heap.new_list(Heap.new(), [1])
    {{:obj, box}, heap} = Heap.new_box(heap, list)
    ids = Heap.ids()

    assert {:error, %{"kind" => "k"}, _} =
             Turn.run(heap, {}, 1000, fn ->
               Turn.put_heap(Heap.list_push(Turn.heap(), id, 2))
               Turn.alloc(&Heap.new_list(&1, [3]))
               Turn.put_heap(Heap.box_set(Turn.heap(), box, nil))
               throw({:glebe_error, :k, "m"})
             end)

    assert Heap.ids() == ids
    assert Heap.list_items(heap, id) == [1]
    assert Heap.box_get(heap, box) == list

    # Ids freed by the failed turn are handed out again.
    {{:obj, next}, _} = Heap.new_list(heap, [])
    assert next == List.last(ids) + 1
  end

  test "Heap.scratch erases what it allocated" do
    {_, heap} = Heap.new_list(Heap.new(), [])
    ids = Heap.ids()
    assert Heap.scratch(fn -> elem(Heap.new_map(heap, [{1, 2}]), 0) end) == {:obj, 1}
    assert Heap.ids() == ids
  end
end
