defmodule Glebe.CheckTest do
  use ExUnit.Case, async: true

  import Glebe.TestHelpers

  alias Glebe.Check

  @scenario Path.expand("../fixtures/scenario", __DIR__)
  @spec_examples Path.expand("../fixtures/spec", __DIR__)

  defp check!(source, others \\ %{}) do
    {:ok, modules} = Check.run(Map.put(others, "m", source))
    lines(modules["m"])
  end

  # Returns the errors in module "m" as {line, message} pairs.
  defp errors(source, others) do
    {:error, errors} = Check.run(Map.put(others, "m", source))
    for %{module: "m", line: line, message: message} <- errors, do: {line, message}
  end

  defp error(source, others \\ %{}) do
    [error] = errors(source, others)
    error
  end

  defp actor(body), do: "actor A {\n" <> body <> "\n}"

  describe "fixtures" do
    test "the scenario modules check together" do
      sources =
        for path <- Path.wildcard(Path.join(@scenario, "*.glebe")),
            into: %{},
            do: {Path.basename(path, ".glebe"), File.read!(path)}

      assert {:ok, modules} = Check.run(sources)
      assert Enum.sort(Map.keys(modules)) == ["app", "digest", "gateway", "tasks"]

      assert modules["app"].imports == %{
               "Tasks" => "tasks",
               "Gateway" => "gateway",
               "Digest" => "digest"
             }
    end

    # The spec's other examples are statements, not whole modules.
    test "the spec's TaskList module checks" do
      source = File.read!(Path.join(@spec_examples, "task_list_migrate.glebe"))
      assert {:ok, _} = Check.run(%{"tasks" => source})
    end
  end

  describe "a module's top level" do
    test "holds only imports, constants, functions and actor definitions" do
      assert error("f()") ==
               {1, "a module holds only imports, constants, functions and actor definitions"}
    end

    test "a constant is a literal with one name" do
      assert [n, m] = check!("let N = -1\nlet M = (\"a\", (1, :x))").constants

      assert %{name: "N", pos: 1, params: [], body: [{:return, 1, {:lit, 1, -1}}]} = n
      assert %{name: "M", body: [{:return, 2, {:tuple, 2, [{:lit, 2, "a"}, {:tuple, 2, _}]}}]} = m

      assert error("let A, B = (1, 2)") == {1, "a constant declares one name"}
    end

    test "a constant is a constant expression, which runs no code" do
      source = """
      import "t"
      let A = (B, f, Act, T.G)
      let B = -2
      let C = fn(x) => x + B
      fn f() {}
      actor Act {}
      """

      [a, _b, c] = check!(source, %{"t" => "fn G() {}"}).constants

      assert a.body == [
               {:return, 2,
                {:tuple, 2,
                 [
                   {:const, 2, "m", "B"},
                   {:fn_ref, 2, "m", "f"},
                   {:def_ref, 2, "m", "Act"},
                   {:fn_ref, 2, "t", "G"}
                 ]}}
             ]

      assert [{:return, 4, {:fn, 4, [0], _, []}}] = c.body
      assert c.locals == %{0 => "x"}

      for code <- ["f()", "[1][0]", "spawn", "List.len", "[] is []"] do
        assert error("fn f() {}\nlet N = " <> code) ==
                 {2,
                  "a constant's value must be a constant expression: literals, operators, names of constants, functions and definitions, lambdas, and collections of these"},
               code
      end
    end

    test "operators are computed when the module is checked" do
      source = """
      import "t"
      let DAY = 24 * HOUR
      let HOUR = 60 * MINUTE
      let MINUTE = T.SECONDS
      let NEG = -HOUR
      let HALF = 7 / 2
      let MOD = -1 % 7
      let SAME = 1 == 1.0 && !(:a == :b)
      let SKIP = false && 1 / 0
      let RANGE = 0..HOUR - 1
      """

      m = check!(source, %{"t" => "let SECONDS = 60"})
      values = Map.new(m.constants, fn %{name: n, body: [{:return, _, e}]} -> {n, e} end)

      assert values == %{
               "DAY" => {:lit, 2, 86400},
               "HOUR" => {:lit, 3, 3600},
               "MINUTE" => {:const, 4, "t", "SECONDS"},
               "NEG" => {:lit, 5, -3600},
               "HALF" => {:lit, 6, 3.5},
               "MOD" => {:lit, 7, 6},
               "SAME" => {:lit, 8, true},
               "SKIP" => {:lit, 9, false},
               "RANGE" => {:range, 10, {:lit, 10, 0}, {:lit, 10, 3599}, false}
             }
    end

    test "collections, truthiness and tuple ordering are computed" do
      source = """
      let T = (1, (2, "a"))
      let SAME = T == (1.0, (2, "a"))
      let NAME = nil || "untitled"
      let EMPTY = !""
      let FIRST = (1, "b") < (1, "c")
      let F = fn(x) => x
      let G = F == F && (fn(x) => x) != F
      actor A {
        same = [1, (2, {"a": 1})] == [1.0, (2, {"a": 1})]
        list = [] || T
      }
      """

      m = check!(source)
      values = Map.new(m.constants, fn %{name: n, body: [{:return, _, e}]} -> {n, e} end)

      assert values["SAME"] == {:lit, 2, true}
      assert values["NAME"] == {:lit, 3, "untitled"}
      assert values["EMPTY"] == {:lit, 4, true}
      assert values["FIRST"] == {:lit, 5, true}
      assert values["G"] == {:lit, 7, true}

      fields = Map.new(hd(m.actors).fields, fn %{name: n, body: [{:return, _, e}]} -> {n, e} end)
      assert fields["same"] == {:lit, 9, true}
      assert fields["list"] == {:const, 10, "m", "T"}
    end

    test "a constant can't hold a list or a map" do
      message =
        "a constant can't hold a list or a map, which code could change; use a tuple, " <>
          "and copy it with List.from or Map.from_items where code needs a list or map"

      assert {:error, [%{line: 1, column: 9, message: ^message}]} =
               Check.run(%{"m" => "let A = [1]"})

      assert {:error, [%{line: 1, column: 13, message: ^message}]} =
               Check.run(%{"m" => ~s|let A = (1, {"a": 1})|})

      assert error("let A = [1] + [2]") == {1, message}

      # A lambda's body runs when it is called, so it may build a list.
      assert %{} = check!("let A = fn() => [1]")
      # Each actor gets its own field.
      assert %{} = check!(actor("xs = [1]"))
    end

    test "a field's initial value is computed too" do
      a = check!("let MINUTE = 60\n" <> actor("timeout = 5 * MINUTE")).actors |> hd()
      assert [%{name: "timeout", body: [{:return, 3, {:lit, 3, 300}}]}] = a.fields
    end

    test "an operator that would raise is an error at the operator" do
      assert {:error, [%{line: 1, column: 15, message: message}]} =
               Check.run(%{"m" => "let N = 1 + 1 / 0"})

      assert message == "a constant's value raises `arithmetic`: division by zero"

      assert error(~s(let N = 1 + "a")) ==
               {1,
                "a constant's value raises `type`: `+` takes two numbers, two strings or two bytes values, not a number and a string"}

      assert error("let T = (1,)\nlet N = T + 1") ==
               {2,
                "a constant's value raises `type`: `+` takes two numbers, two strings or two bytes values, not a tuple and a number"}

      assert error("let N = (1, :a) < (1, :b)") ==
               {1, "a constant's value raises `type`: `<` can't order a symbol and a symbol"}

      assert error(actor("m = {[1]: 2}")) ==
               {2,
                "a field's initial value raises `bad_key`: a list or map can't be a map key, because it can change"}

      assert error("let R = 1..2.5") ==
               {1, "a constant's value raises `type`: a range's ends must be integers"}
    end

    test "an undefined name in a value is reported once" do
      assert error("let N = nope") == {1, "nope is not defined"}
    end

    test "constants can't refer to each other in a cycle" do
      assert error("let A = (B,)\nlet B = (A,)") ==
               {2, "constants refer to each other in a cycle: A -> B -> A"}

      assert error("let A = A") == {1, "constants refer to each other in a cycle: A -> A"}
      assert %{} = check!("let A = fn() => B\nlet B = A")
    end

    test "a name is defined once" do
      assert error("fn f() {}\nlet f = 1") == {2, "f is already defined in this module"}
      assert error("fn f() {}\nactor f {}") == {2, "f is already defined in this module"}
    end

    test "functions call each other in any order" do
      assert %{functions: [_, _]} = check!("fn a() { return b() }\nfn b() { return a() }")
    end
  end

  describe "imports" do
    test "bind the module under its capitalized last name, or the name after as" do
      others = %{"mail/client" => "fn compose(to) { return to }"}
      m = check!(~s[import "mail/client"\nfn f() { return Client.compose(1) }], others)
      assert m.imports == %{"Client" => "mail/client"}

      m = check!(~s[import "mail/client" as Mail\nfn f() { return Mail.compose }], others)
      assert [%{body: [{:return, 2, {:fn_ref, 2, "mail/client", "compose"}}]}] = m.functions
    end

    test "name a module in the set, other than the importer" do
      assert error(~s(import "nowhere")) == {1, ~s(no module "nowhere" to import)}
      assert error(~s(import "m")) == {1, "a module can't import itself"}
    end

    test "are named with a capital, and not as a built-in module" do
      others = %{"x" => ""}

      assert error(~s(import "x" as lower), others) ==
               {1, "a module's name must be capitalized: lower"}

      assert error(~s(import "x" as List), others) ==
               {1, "List is a built-in module; import it under another name with `as`"}
    end

    test "can't form a cycle" do
      {:error, errors} =
        Check.run(%{"a" => ~s(import "b"), "b" => ~s(import "c"), "c" => ~s(import "a")})

      assert [%{module: _, line: 1, message: "imports form a cycle: " <> _}] = errors
    end

    test "reach only what the imported module defines" do
      others = %{"t" => "fn f() {}"}

      assert error(~s[import "t"\nfn g() { return T.nope }], others) ==
               {2, "module T has no function, definition or constant nope"}
    end
  end

  describe "names" do
    test "a local is declared before it is used" do
      assert error("fn f() {\n  x = 1\n}") == {2, "x isn't declared; declare it with let x = ..."}
      assert error("fn f() {\n  return y\n  let y = 1\n}") == {2, "y is not defined"}
    end

    test "constants, functions and definitions can't be assigned to" do
      assert error("let N = 1\nfn f() { N = 2 }") ==
               {2, "N is a constant and can't be assigned to"}

      assert error("fn f() { f = 2 }") == {1, "f is a function and can't be assigned to"}

      assert error("fn f() { spawn = 2 }") ==
               {1, "spawn is a built-in function and can't be assigned to"}
    end

    test "a name is declared once per block, and may shadow an outer one" do
      assert error("fn f(a) {\n  let a = 1\n}") == {2, "a is already declared in this block"}
      assert error("fn f(a, a) {}") == {1, "a is declared twice"}
      assert %{} = check!("fn f(a) {\n  if a {\n    let a = 2\n  }\n}")
    end

    test "a variable can't take a module's name" do
      assert error("fn f() { let List = 1 }") ==
               {1, "List is a module's name and can't name a variable"}
    end

    test "a module's name alone isn't a value" do
      assert error("fn f() { return List }") ==
               {1, "List is a module; name one of its functions, as in List.f"}
    end

    test "a qualified name needs a module" do
      assert error("fn f() { return Nope.g() }") == {1, "Nope isn't a module; import it first"}
      assert error("fn f() { return List.nope() }") == {1, "module List has no function nope"}
    end

    test "names resolve to what they refer to" do
      source = """
      let N = 1
      fn g() {}
      actor A {}
      fn f(x) {
        return (x, N, g, A, spawn, List.push)
      }
      """

      assert [_, %{params: [0], body: [{:return, 5, {:tuple, 5, items}}]}] =
               check!(source).functions

      assert items == [
               {:local, 5, 0},
               {:const, 5, "m", "N"},
               {:fn_ref, 5, "m", "g"},
               {:def_ref, 5, "m", "A"},
               {:builtin, 5, nil, "spawn"},
               {:builtin, 5, "List", "push"}
             ]
    end
  end

  describe "lambdas" do
    test "record the outer locals they capture, and box them" do
      source = """
      fn counter() {
        let count = 0
        let inc = fn() {
          count = count + 1
          return fn() => count
        }
        return inc
      }
      """

      [f] = check!(source).functions
      assert f.locals == %{0 => "count", 1 => "inc"}
      assert f.boxed == MapSet.new([0])

      assert [
               {:let, 2, [0], _},
               {:let, 3, [1], {:fn, 3, [], [_, {:return, 5, {:fn, 5, [], _, [0]}}], [0]}},
               _
             ] = f.body
    end

    test "don't box locals only they use" do
      [f] = check!("fn f(xs) { return List.map(xs, fn(x) => x + 1) }").functions
      assert f.boxed == MapSet.new()
      assert f.locals == %{0 => "xs", 1 => "x"}
    end

    test "start outside any loop" do
      assert error("fn f() {\n  while true {\n    let g = fn() { break }\n  }\n}") ==
               {3, "break is used only inside a loop"}
    end
  end

  describe "statements" do
    test "break and continue are used inside loops" do
      assert error("fn f() { continue }") == {1, "continue is used only inside a loop"}
      assert %{} = check!("fn f(xs) { for x in xs { if x { break } } }")
    end

    test "functions, actors and imports are defined at the top" do
      assert error("fn f() {\n  fn g() {}\n}") ==
               {2,
                "define g at the top of a module or in an actor; inside a function, write let g = fn(...) { ... }"}

      assert error("fn f() {\n  actor B {}\n}") == {2, "define actors at the top of a module"}
    end

    test "for and catch declare their names in their own block" do
      [f] = check!("fn f(xs) {\n  for i, x in xs {}\n  try {} catch e { raise e }\n}").functions

      assert [
               {:for, 2, [1, 2], {:local, 2, 0}, []},
               {:try, 3, [], 3, [{:raise, 3, {:local, 3, 3}}], nil}
             ] = f.body
    end
  end

  describe "calls" do
    test "a built-in or a known function is called with an arity it takes" do
      assert error("fn f() { spawn() }") == {1, "spawn takes 1 or 2 arguments, not 0"}
      assert error("fn f() { List.push(1) }") == {1, "List.push takes 2 arguments, not 1"}
      assert error("fn g(a) {}\nfn f() { g() }") == {2, "g takes 1 argument, not 0"}
      assert error("fn f(r) { send(r, (:x,)) }") == {1, "send takes 3 arguments, not 2"}
    end

    test "a definition or a constant isn't called" do
      assert error("actor A {}\nfn f() { A() }") ==
               {2, "A is an actor definition, not a function; start one with spawn(A)"}

      assert error("let N = 1\nfn f() { N() }") == {2, "N is a constant, not a function"}
    end
  end

  describe "actors" do
    test "fields are values declared once, read by index" do
      a = check!(actor("count = 0\ntags = []\non get() { return this.tags }")).actors |> hd()

      assert [
               %{name: "count", body: [{:return, 2, {:lit, 2, 0}}]},
               %{name: "tags", body: [{:return, 3, {:list, 3, []}}]}
             ] = a.fields

      assert [%{name: "get", body: [{:return, 4, {:field, 4, "tags", 1}}]}] = a.handlers

      assert error("fn f() {}\n" <> actor("x = f()")) ==
               {3,
                "a field's initial value must be a constant expression: literals, operators, names of constants, functions and definitions, lambdas, and collections of these"}

      assert error(actor("x = 1\nx = 2")) == {3, "field x is declared twice"}
    end

    test "a field's initial value can't use this" do
      assert error(actor("x = 1\ny = this.x")) == {3, "a field's initial value can't use `this`"}

      assert error(actor("x = fn() => this")) ==
               {2, "a field's initial value can't use `this`"}
    end

    test "a bare name reaches a field after locals and before the module's names" do
      assert check!("let x = 1\n" <> actor("x = 2\non f() { x += 1\nreturn x }"))
      assert check!(actor("x = 2\non f(x) { return x + this.x }"))
      assert check!(actor("x = 2\non f() { return fn() => x }"))

      # A field's initial value has no `this`, so another field's name
      # reaches nothing.
      assert error(actor("x = 1\ny = x")) == {3, "x is not defined"}
    end

    test "this.name reaches a helper too" do
      assert check!(actor("fn h(x) { return x }\non f() { return this.h(1) }"))

      assert error(actor("fn h(x) { return x }\non f() { this.h = 1 }")) ==
               {3, "h is a helper and can't be assigned to"}
    end

    test "a field and a helper can't share a name" do
      assert error(actor("h = 1\nfn h() {}")) ==
               {3, "h is both a field and a helper of this actor"}
    end

    test "a migration reaches no field by bare name" do
      assert error(actor("version 2\nx = 1\nmigrate(1, old, p) { return {\"x\": x} }")) ==
               {4, "x is not defined"}
    end

    test "an undeclared field is an error" do
      assert error(actor("on f() { this.nope = 1 }")) ==
               {2, "field nope isn't declared in this actor"}
    end

    test "this is used only inside an actor" do
      assert error("fn f() { return this }") == {1, "`this` is used only inside an actor"}
      assert error("fn f() { return this.x }") == {1, "`this` is used only inside an actor"}
    end

    test "helpers are called by bare name" do
      a = check!(actor("fn h(x) { return x }\non f() { return h(1) }")).actors |> hd()
      assert [%{body: [{:return, 3, {:call, 3, {:helper, 3, "h"}, [_]}}]}] = a.handlers
      assert error(actor("fn h(x) {}\non f() { h() }")) == {3, "h takes 1 argument, not 0"}
    end

    test "helpers and handlers are each defined once" do
      assert error(actor("fn h() {}\nfn h() {}")) == {3, "helper h is defined twice"}
      assert error(actor("on h() {}\non h() {}")) == {3, "handler h is defined twice"}
    end

    test "a schema version is declared once, and is 1 or more" do
      assert check!(actor("version 3")).actors |> hd() |> Map.get(:version) == 3
      assert check!(actor("")).actors |> hd() |> Map.get(:version) == 1
      assert error(actor("version 0")) == {2, "a schema version must be 1 or more"}
      assert error(actor("version 2\nversion 3")) == {3, "an actor declares one schema version"}
    end

    test "migrations start from earlier versions, once each" do
      a =
        check!(
          actor("version 3\nmigrate(1, old, p) { return old }\nmigrate(2, old, p) { return old }")
        ).actors
        |> hd()

      assert [%{name: 1, params: [0, 1]}, %{name: 2}] = a.migrations

      assert error(actor("migrate(1, old, p) {}")) ==
               {2, "an actor with a migration declares its schema version"}

      assert error(actor("version 2\nmigrate(2, old, p) {}")) ==
               {3, "a migration starts from a version between 1 and 1"}

      assert error(actor("version 3\nmigrate(1, old, p) {}\nmigrate(1, old, p) {}")) ==
               {4, "two migrations start from version 1"}
    end

    test "a migration has no this, no helpers and no effects" do
      base = "version 2\nx = 0\nfn h() {}\n"

      assert error(actor(base <> "migrate(1, old, p) { return this.x }")) ==
               {5, "a migration has no `this`; it reads the old fields from its second parameter"}

      assert error(actor(base <> "migrate(1, old, p) { h() }")) ==
               {5, "a migration can't call the actor's helpers"}

      assert error(actor(base <> "migrate(1, old, p) { call(old[\"store\"], (:x,)) }")) ==
               {5, "a migration can't use call"}
    end
  end

  test "errors from several modules are all reported, sorted" do
    {:error, errors} = Check.run(%{"b" => "fn f() { x }", "a" => "fn f() { y }\nfn g() { z }"})

    assert Enum.map(errors, &{&1.module, &1.line}) == [{"a", 1}, {"a", 2}, {"b", 1}]
  end

  test "an error holds the column where its node starts" do
    assert {:error, [%{line: 2, column: 14, message: "y is not defined"}]} =
             Check.run(%{"m" => "fn f() {\n  return 1 + y\n}"})
  end

  test "a syntax error is reported with its module" do
    assert {:error, [%{module: "m", line: 2, message: "syntax error before: " <> _}]} =
             Check.run(%{"m" => "fn f() {}\nlet = 1"})
  end
end
