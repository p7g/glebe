defmodule Glebe.RegistryTest do
  # Not async: one test runs a collection pass, which erases every module
  # no actor refers to.
  use ExUnit.Case, async: false

  alias Glebe.{Code, CodeLoader, Registry, Runtime}

  defp lib(n), do: "fn n() { return #{n} }"

  @app ~s|import "lib"\nactor App { on n() { return Lib.n() } }|

  @agent """
  import "glebe/registry"
  import "glebe/code"

  actor Agent {
    kept = nil

    on spawn_named(registry, name, msg) {
      let a = spawn(Registry.lookup(registry, name))[0]
      return call(a, msg)
    }

    on missing(registry, name) {
      return Registry.lookup(registry, name) == nil
    }

    on names(registry) {
      return Registry.names(registry)
    }

    on load(registry, sources) {
      let defs = Registry.load(registry, sources)
      return Map.keys(defs)
    }

    on trial(code, sources, name, msg) {
      let defs = Code.load(code, sources)
      let a = spawn(defs[name])[0]
      return call(a, msg)
    }

    on keep(code, sources, name) {
      this.kept = Code.load(code, sources)[name]
    }

    on clear() {
      this.kept = nil
    }

    on failed_load(registry, sources) {
      try {
        Registry.load(registry, sources)
      } catch err {
        return (err["kind"], err["issues"][0]["module"], err["issues"][0]["line"])
      }
    }

    on read_only(registry, sources) {
      let ro = Registry.read_only(registry)
      let found = Registry.lookup(ro, "app.App") != nil
      try {
        Registry.load(ro, sources)
      } catch err {
        return (found, err["kind"])
      }
    }

    on eval_import(source) {
      return eval(source, {})
    }
  }
  """

  setup do
    {:ok, rt} = Runtime.start_link()
    {:ok, _} = Code.load(rt, %{"lib" => lib(1), "app" => @app, "agent" => @agent})
    {:ok, registry} = Registry.start(rt)
    {:ok, code} = CodeLoader.start(rt)
    {:ok, agent, _} = Runtime.spawn_root(rt, "agent.Agent")
    %{rt: rt, registry: registry, code: code, agent: agent}
  end

  test "a looked-up definition spawns at its registered version", c do
    assert {:ok, 1} = Runtime.call(c.rt, c.agent, {:spawn_named, c.registry, "app.App", {:n}})
    assert {:ok, true} = Runtime.call(c.rt, c.agent, {:missing, c.registry, "app.Nope"})
    assert {:ok, true} = Runtime.call(c.rt, c.agent, {:missing, c.registry, "nope.App"})
  end

  test "names lists the registered definitions, sorted", c do
    assert {:ok, ["agent.Agent", "app.App"]} = Runtime.call(c.rt, c.agent, {:names, c.registry})
  end

  test "a load through the registry moves names, its importers' too", c do
    assert {:ok, names} = Runtime.call(c.rt, c.agent, {:load, c.registry, %{"lib" => lib(5)}})
    assert Enum.sort(names) == ["app.App"]
    assert {:ok, 5} = Runtime.call(c.rt, c.agent, {:spawn_named, c.registry, "app.App", {:n}})
  end

  test "a read-only registry looks up but doesn't load", c do
    assert {:ok, {true, "no_handler"}} =
             Runtime.call(c.rt, c.agent, {:read_only, c.registry, %{"lib" => lib(5)}})

    assert {:ok, 1} = Runtime.call(c.rt, c.agent, {:spawn_named, c.registry, "app.App", {:n}})
  end

  test "source returns a registered module's text, through a read-only registry too", c do
    {:ok, read_only} = Runtime.call(c.rt, c.registry, {:read_only})
    assert {:ok, lib_source} = Runtime.call(c.rt, read_only, {:source, "lib"})
    assert lib_source == lib(1)
    assert {:ok, nil} = Runtime.call(c.rt, c.registry, {:source, "nope"})
    assert {:error, %{"kind" => "type"}} = Runtime.call(c.rt, c.registry, {:source, 3})
  end

  test "source returns a standard library module's text", c do
    assert {:ok, source} = Runtime.call(c.rt, c.registry, {:source, "glebe/http"})
    assert source == Glebe.Library.sources()["glebe/http"]
    assert source =~ "///"
  end

  test "source returns the built-ins' doc comments, which can't be imported", c do
    assert {:ok, bytes} = Runtime.call(c.rt, c.registry, {:source, "glebe/builtins/bytes"})
    assert bytes == Glebe.Builtins.source("glebe/builtins/bytes")
    assert bytes =~ ~r/^\/\/ The built-in module Bytes\./

    assert bytes =~
             ~r/^\/\/\/ Returns the position of the first `part`.*\n(\/\/\/.*\n)*fn index_of\(b, part, from\?\)\n/m

    assert {:ok, globals} = Runtime.call(c.rt, c.registry, {:source, "glebe/builtins"})
    assert globals =~ "\nfn spawn(definition, limits?)\n"
    assert globals =~ "glebe/builtins/url"
    assert {:ok, nil} = Runtime.call(c.rt, c.registry, {:source, "glebe/builtins/nope"})

    assert {:error, %{"kind" => "eval"}} =
             Runtime.call(c.rt, c.agent, {:eval_import, ~s|import "glebe/builtins/bytes"\n1|})
  end

  test "a load through the code reference moves no names", c do
    before = Runtime.registry(c.rt)

    assert {:ok, 7} =
             Runtime.call(c.rt, c.agent, {:trial, c.code, %{"lib" => lib(7)}, "app.App", {:n}})

    assert Runtime.registry(c.rt) == before
    assert {:ok, 1} = Runtime.call(c.rt, c.agent, {:spawn_named, c.registry, "app.App", {:n}})
  end

  test "a load that doesn't check raises eval with its issues", c do
    assert {:ok, {"eval", "app", 2}} =
             Runtime.call(c.rt, c.agent, {:failed_load, c.registry, %{"lib" => "fn m() {}"}})
  end

  test "eval code imports a registered module", c do
    assert {:ok, 1} = Runtime.call(c.rt, c.agent, {:eval_import, ~s|import "lib"\nLib.n()|})
    {:ok, _} = Code.load(c.rt, %{"lib" => lib(4)})
    assert {:ok, 4} = Runtime.call(c.rt, c.agent, {:eval_import, ~s|import "lib"\nLib.n()|})
  end

  test "a version loaded through the code reference stays while a value refers to it", c do
    {:ok, nil} = Runtime.call(c.rt, c.agent, {:keep, c.code, %{"lib" => lib(9)}, "app.App"})
    {:ok, trial} = Code.load(c.rt, %{"lib" => lib(9)}, register: false)

    Code.collect()
    assert registered?(trial["app"])
    assert registered?(trial["lib"])

    {:ok, nil} = Runtime.call(c.rt, c.agent, {:clear})
    Code.collect()
    refute registered?(trial["app"])
    refute registered?(trial["lib"])
  end

  defp registered?(hash), do: :persistent_term.get({Glebe.Code, hash}, nil) != nil
end
