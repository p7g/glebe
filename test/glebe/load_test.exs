defmodule Glebe.LoadTest do
  use ExUnit.Case, async: true

  alias Glebe.{Code, Runtime}

  defp lib(n), do: "fn n() { return #{n} }"

  @app ~s|import "lib"\nactor App { on n() { return Lib.n() } }|
  @other ~s|import "lib"\nactor Other { on n() { return Lib.n() * 10 } }|
  @top ~s|import "app"\nactor Top { on ok() { return true } }|

  setup do
    {:ok, rt} = Runtime.start_link()
    %{rt: rt}
  end

  defp spawn_call(rt, name, message) do
    {:ok, ref, _control} = Runtime.spawn_root(rt, name)
    Runtime.call(rt, ref, message)
  end

  test "a module imports one loaded earlier", %{rt: rt} do
    {:ok, %{"lib" => lib_hash}} = Code.load(rt, %{"lib" => lib(1)})
    assert {:ok, versions} = Code.load(rt, %{"app" => @app})
    assert versions["lib"] == lib_hash
    assert {:ok, 1} = spawn_call(rt, "app.App", {:n})
  end

  test "a changed module gives its importers new versions, and running actors keep theirs",
       %{rt: rt} do
    {:ok, v1} = Code.load(rt, %{"lib" => lib(1)})
    {:ok, v1} = Code.load(rt, %{"app" => @app, "top" => @top}) |> merge(v1)
    {:ok, old, _} = Runtime.spawn_root(rt, "app.App")

    {:ok, v2} = Code.load(rt, %{"lib" => lib(2)})

    # The importer and its importer are rebuilt, though neither changed.
    assert Map.keys(v2) == ["app", "lib", "top"]
    for path <- ["app", "lib", "top"], do: assert(v2[path] != v1[path])
    assert Runtime.registry(rt) == v2

    assert {:ok, 2} = spawn_call(rt, "app.App", {:n})
    assert {:ok, 1} = Runtime.call(rt, old, {:n})
  end

  test "a load leaves alone the registered modules it doesn't touch", %{rt: rt} do
    {:ok, _} = Code.load(rt, %{"lib" => lib(1), "app" => @app, "unrelated" => "fn f() {}"})
    before = Runtime.registry(rt)
    {:ok, versions} = Code.load(rt, %{"other" => @other})

    assert Map.keys(versions) == ["lib", "other"]
    assert Map.delete(Runtime.registry(rt), "other") == before
  end

  test "an importer that no longer checks fails the load, and nothing moves", %{rt: rt} do
    {:ok, _} = Code.load(rt, %{"lib" => lib(1), "app" => @app})
    before = Runtime.registry(rt)

    assert {:error, [%{module: "app", line: 2, message: message}]} =
             Code.load(rt, %{"lib" => "fn m() { return 1 }"})

    assert message == "module Lib has no function, definition or constant n"
    assert Runtime.registry(rt) == before
  end

  test "register: false compiles without moving names, to the versions a load gives",
       %{rt: rt} do
    {:ok, v1} = Code.load(rt, %{"lib" => lib(1), "app" => @app})
    {:ok, trial} = Code.load(rt, %{"lib" => lib(2)}, register: false)

    assert Runtime.registry(rt) == v1
    assert {:ok, 1} = spawn_call(rt, "app.App", {:n})

    assert {:ok, ^trial} = Code.load(rt, %{"lib" => lib(2)})
  end

  test "a load compiled against names that moved since fails with a conflict", %{rt: rt} do
    {:ok, _} = Code.load(rt, %{"lib" => lib(1), "app" => @app})

    # Compile `other` against lib 1, as a load that started first would,
    # then let a load of lib 2 move the names before it registers.
    {:ok, other} = Code.load(rt, %{"other" => @other}, register: false)
    {:ok, _} = Code.load(rt, %{"lib" => lib(2)})
    before = Runtime.registry(rt)

    assert {:error, :conflict} = Runtime.register(rt, %{"other" => other["other"]})
    assert Runtime.registry(rt) == before
  end

  test "a snapshot loads back to the same versions", %{rt: rt} do
    {:ok, _} = Code.load(rt, %{"lib" => lib(1), "app" => @app})
    {:ok, _} = Code.load(rt, %{"lib" => lib(3)})
    snapshot = Code.snapshot(rt)

    assert Map.keys(snapshot) == ["app", "lib"]
    assert snapshot["lib"].source == lib(3)

    {:ok, fresh} = Runtime.start_link()
    assert {:ok, _} = Code.load_snapshot(fresh, snapshot)
    assert Runtime.registry(fresh) == Runtime.registry(rt)
    assert {:ok, 3} = spawn_call(fresh, "app.App", {:n})
  end

  test "a snapshot whose code compiles to other versions loads nothing", %{rt: rt} do
    {:ok, _} = Code.load(rt, %{"lib" => lib(1), "app" => @app})
    snapshot = put_in(Code.snapshot(rt)["lib"].hash, "another version")

    {:ok, fresh} = Runtime.start_link()
    assert {:error, {:changed, ["lib"]}} = Code.load_snapshot(fresh, snapshot)
    assert Runtime.registry(fresh) == %{}
  end

  defp merge({:ok, versions}, more), do: {:ok, Map.merge(more, versions)}
end
