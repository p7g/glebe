defmodule Glebe.ExamplesTest do
  use ExUnit.Case, async: true

  alias Glebe.{Code, CodeLoader, Registry, Runtime}

  @upgrade Path.expand("../../examples/upgrade", __DIR__)

  defp source(name), do: File.read!(Path.join(@upgrade, name))

  describe "examples/upgrade" do
    setup do
      {:ok, rt} = Runtime.start_link()

      {:ok, _} =
        Code.load(rt, %{"worker" => source("worker.glebe"), "updater" => source("updater.glebe")})

      {:ok, registry} = Registry.start(rt)
      {:ok, code} = CodeLoader.start(rt)
      {:ok, updater, _} = Runtime.spawn_root(rt, "updater.Updater")
      {:ok, nil} = Runtime.call(rt, updater, {:initialize, registry, code})

      workers =
        for n <- [10, 20] do
          {:ok, worker} = Runtime.call(rt, updater, {:spawn_worker})
          {:ok, ^n} = Runtime.call(rt, worker, {:add, n})
          worker
        end

      %{rt: rt, updater: updater, workers: workers}
    end

    test "the updater tests new code, registers it and upgrades its workers", c do
      v2 = %{"worker" => source("worker_v2.glebe")}
      assert {:ok, []} = Runtime.call(c.rt, c.updater, {:update, v2, %{"adds" => 1}})

      for {worker, n} <- Enum.zip(c.workers, [10, 20]) do
        assert {:ok, 1} = Runtime.call(c.rt, worker, {:adds})
        assert {:ok, total} = Runtime.call(c.rt, worker, {:add, 5})
        assert total == n + 5
        assert {:ok, 2} = Runtime.call(c.rt, worker, {:adds})
      end

      # New workers start from the registered version.
      {:ok, worker} = Runtime.call(c.rt, c.updater, {:spawn_worker})
      assert {:ok, 0} = Runtime.call(c.rt, worker, {:adds})
    end

    test "code that fails the check is not registered", c do
      broken = String.replace(source("worker_v2.glebe"), "this.total + n", "this.total - n")
      before = Runtime.registry(c.rt)

      assert {:error, %{"kind" => "check_failed", "message" => "adding 2 and 3 gave -5"}} =
               Runtime.call(c.rt, c.updater, {:update, %{"worker" => broken}, %{}})

      assert Runtime.registry(c.rt) == before
      assert {:error, %{"kind" => "no_handler"}} = Runtime.call(c.rt, hd(c.workers), {:adds})
    end

    test "code that doesn't check raises eval", c do
      assert {:error, %{"kind" => "eval", "issues" => [%{"module" => "worker"} | _]}} =
               Runtime.call(
                 c.rt,
                 c.updater,
                 {:update, %{"worker" => "actor Worker { on add(n) { m } }"}, %{}}
               )
    end
  end
end
