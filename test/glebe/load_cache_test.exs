defmodule Glebe.LoadCacheTest do
  # Not async: the test counts calls to the compiler, which other tests
  # would make too.
  use ExUnit.Case, async: false

  alias Glebe.{Code, Runtime}

  @lib "fn n() { return 1 }"
  @app ~s|import "lib"\nimport "glebe/clock"\nactor App { on n() { return Lib.n() } }|

  setup do
    :erlang.trace_pattern({Glebe.Compile, :run, :_}, true, [:call_count])
    on_exit(fn -> :erlang.trace_pattern({Glebe.Compile, :run, :_}, false, [:call_count]) end)
  end

  defp compiles do
    {:call_count, n} = :erlang.trace_info({Glebe.Compile, :run, 2}, :call_count)
    n
  end

  defp runtime do
    {:ok, rt} = Runtime.start_link()
    rt
  end

  test "a repeated load into a fresh runtime compiles nothing and gives the same versions" do
    sources = %{"lib" => @lib, "app" => @app <> "\n// #{System.unique_integer()}"}
    rt1 = runtime()
    {:ok, v1} = Code.load(rt1, sources)
    assert compiles() == 1

    rt2 = runtime()
    assert {:ok, ^v1} = Code.load(rt2, sources)
    assert compiles() == 1
    assert Runtime.registry(rt2) == Map.take(v1, ["app", "lib"])
    {:ok, app, _} = Runtime.spawn_root(rt2, "app.App")
    assert {:ok, 1} = Runtime.call(rt2, app, {:n})

    # Against another registry the load is another load.
    assert {:ok, ^v1} = Code.load(rt2, sources)
    assert compiles() == 2
  end

  test "a load whose modules were collected compiles them again" do
    sources = %{"lib" => @lib, "app" => @app <> "\n// #{System.unique_integer()}"}
    rt = runtime()
    {:ok, versions} = Code.load(rt, sources)
    Runtime.stop(rt)
    Code.collect()
    assert {:glebe_error, :internal, _} = catch_throw(Code.fetch(versions["app"]))

    rt = runtime()
    assert {:ok, ^versions} = Code.load(rt, sources)
    assert compiles() == 2
    {:ok, app, _} = Runtime.spawn_root(rt, "app.App")
    assert {:ok, 1} = Runtime.call(rt, app, {:n})
  end

  test "a repeated load under other compile options compiles again" do
    sources = %{"lib" => @lib, "app" => @app <> "\n// #{System.unique_integer()}"}
    {:ok, metered} = Code.load(runtime(), sources)
    assert compiles() == 1

    Application.put_env(:glebe, :compile_opts, fuel: false)
    on_exit(fn -> Application.delete_env(:glebe, :compile_opts) end)
    rt = runtime()
    assert {:ok, unmetered} = Code.load(rt, sources)
    assert compiles() == 2
    assert unmetered["app"] != metered["app"]
    {:ok, app, _} = Runtime.spawn_root(rt, "app.App")
    assert {:ok, 1} = Runtime.call(rt, app, {:n})
  end

  test "a load that fails is not kept" do
    sources = %{"app" => @app}
    rt = runtime()
    assert {:error, [_ | _]} = Code.load(rt, sources)
    assert {:error, [_ | _]} = Code.load(runtime(), sources)
  end
end
