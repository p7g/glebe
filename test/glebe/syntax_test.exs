defmodule Glebe.SyntaxTest do
  use ExUnit.Case, async: true

  import Glebe.TestHelpers

  alias Glebe.Syntax

  @spec_examples Path.expand("../fixtures/spec", __DIR__)
  @scenario Path.expand("../fixtures/scenario", __DIR__)

  defp parse!(source) do
    {:ok, body} = Syntax.parse(source)
    lines(body)
  end

  defp expr!(source) do
    [expr] = parse!(source)
    expr
  end

  defp error(source) do
    {:error, %{line: line, message: message}} = Syntax.parse(source)
    {line, message}
  end

  describe "fixtures" do
    # The spec's code blocks use `...` for code left out, which isn't
    # Glebe. Each placeholder stands for statements or for nothing.
    for path <- Path.wildcard(Path.join(@spec_examples, "*.glebe")) do
      test "the spec's #{Path.basename(path, ".glebe")} example parses" do
        source = unquote(path) |> File.read!() |> String.replace("...", "")
        assert {:ok, _} = Syntax.parse(source)
      end
    end

    for path <- Path.wildcard(Path.join(@scenario, "*.glebe")) do
      test "the scenario's #{Path.basename(path, ".glebe")} module parses" do
        assert {:ok, _} = Syntax.parse(File.read!(unquote(path)))
      end
    end
  end

  describe "literals" do
    test "numbers, strings, symbols and constants" do
      assert expr!("42") == {:lit, 1, 42}
      assert expr!("1_000_000") == {:lit, 1, 1_000_000}
      assert expr!("3.5") == {:lit, 1, 3.5}
      assert expr!("1.5e3") == {:lit, 1, 1500.0}
      assert expr!(~S("a\n\"b\"")) == {:lit, 1, "a\n\"b\""}
      assert expr!(~S("café")) == {:lit, 1, "café"}
      assert expr!(":inc") == {:sym, 1, "inc"}
      assert expr!("nil") == {:lit, 1, nil}
      assert expr!("true") == {:lit, 1, true}
    end

    test "a minus before a number is an operator" do
      assert expr!("-1") == {:unop, 1, :-, {:lit, 1, 1}}
      assert expr!("-x") == {:unop, 1, :-, {:var, 1, "x"}}
    end

    test "tuples, lists and maps" do
      assert expr!("()") == {:tuple, 1, []}
      assert expr!("(1,)") == {:tuple, 1, [{:lit, 1, 1}]}
      assert expr!("(1)") == {:lit, 1, 1}
      assert expr!("(:inc, 5)") == {:tuple, 1, [{:sym, 1, "inc"}, {:lit, 1, 5}]}
      assert expr!("[1, 2,]") == {:list, 1, [{:lit, 1, 1}, {:lit, 1, 2}]}
      assert expr!("{}") == {:map, 1, []}
    end

    test "a map key is an expression, also when written name:" do
      assert expr!(~S({"a": 1})) == {:map, 1, [{{:lit, 1, "a"}, {:lit, 1, 1}}]}
      assert expr!("{name: 1}") == {:map, 1, [{{:var, 1, "name"}, {:lit, 1, 1}}]}
      assert expr!(~S({"k":v})) == {:map, 1, [{{:lit, 1, "k"}, {:var, 1, "v"}}]}
      assert expr!(~S({"k": :v})) == {:map, 1, [{{:lit, 1, "k"}, {:sym, 1, "v"}}]}
    end
  end

  describe "expressions" do
    test "operators bind as in C" do
      assert expr!("1 + 2 * 3") ==
               {:binop, 1, :+, {:lit, 1, 1}, {:binop, 1, :*, {:lit, 1, 2}, {:lit, 1, 3}}}

      assert expr!("a || b && c") ==
               {:binop, 1, :||, {:var, 1, "a"}, {:binop, 1, :&&, {:var, 1, "b"}, {:var, 1, "c"}}}

      assert expr!("!a == b") ==
               {:binop, 1, :==, {:unop, 1, :!, {:var, 1, "a"}}, {:var, 1, "b"}}

      assert expr!("a % b is c") ==
               {:binop, 1, :is, {:binop, 1, :%, {:var, 1, "a"}, {:var, 1, "b"}}, {:var, 1, "c"}}
    end

    test "ranges" do
      assert expr!("0..n") == {:range, 1, {:lit, 1, 0}, {:var, 1, "n"}, false}

      assert expr!("1..=n + 1") ==
               {:range, 1, {:lit, 1, 1}, {:binop, 1, :+, {:var, 1, "n"}, {:lit, 1, 1}}, true}
    end

    test "a dot after this reads a field, and after a capitalized name a module's member" do
      assert expr!("this.count") == {:field, 1, "count"}
      assert expr!("this") == {:this, 1}

      assert expr!("List.push(xs, 4)") ==
               {:call, 1, {:qualified, 1, "List", "push"}, [{:var, 1, "xs"}, {:lit, 1, 4}]}

      assert expr!("spawn(Tasks.TaskList)") ==
               {:call, 1, {:var, 1, "spawn"}, [{:qualified, 1, "Tasks", "TaskList"}]}
    end

    test "calls and indexes chain" do
      assert expr!(~S{f(x)["a"][0]}) ==
               {:index, 1,
                {:index, 1, {:call, 1, {:var, 1, "f"}, [{:var, 1, "x"}]}, {:lit, 1, "a"}},
                {:lit, 1, 0}}
    end

    test "an arrow lambda returns its expression" do
      assert expr!("fn(x) => x * 2") ==
               {:fn, 1, ["x"], [{:return, 1, {:binop, 1, :*, {:var, 1, "x"}, {:lit, 1, 2}}}]}
    end

    test "a lambda with a block" do
      assert expr!("fn() { count = count + 1 }") ==
               {:fn, 1, [],
                [
                  {:assign, 1, :=, {:var, 1, "count"},
                   {:binop, 1, :+, {:var, 1, "count"}, {:lit, 1, 1}}}
                ]}
    end
  end

  describe "statements" do
    test "let declares one or more names" do
      assert parse!("let a, b = t") == [{:let, 1, ["a", "b"], {:var, 1, "t"}}]
    end

    test "assignments to variables, fields and elements" do
      assert parse!("x += 1\nthis.n = 2\nm[k] = 3") == [
               {:assign, 1, :"+=", {:var, 1, "x"}, {:lit, 1, 1}},
               {:assign, 2, :=, {:field, 2, "n"}, {:lit, 2, 2}},
               {:assign, 3, :=, {:index, 3, {:var, 3, "m"}, {:var, 3, "k"}}, {:lit, 3, 3}}
             ]
    end

    test "if, else if and else" do
      source = """
      if a {
        x = 1
      } else if b {
        x = 2
      }
      else {
        x = 3
      }
      """

      assert [{:if, 1, [{{:var, 1, "a"}, [_]}, {{:var, 3, "b"}, [_]}], [_]}] = parse!(source)
    end

    test "for unpacks names, and try has catch and finally" do
      source = """
      for k, v in Map.items(m) { continue }
      try { raise e } catch err { break } finally { return }
      try { f() } finally { g() }
      """

      assert [
               {:for, 1, ["k", "v"], {:call, 1, _, _}, [{:continue, 1}]},
               {:try, 2, [{:raise, 2, _}], "err", [{:break, 2}], [{:return, 2, nil}]},
               {:try, 3, [_], nil, nil, [_]}
             ] = parse!(source)
    end

    test "newlines end statements, except where the statement plainly continues" do
      source = """
      let x = f(a,
        b) +
        c
      let y = [
        1,
        2,
      ]
      let z = {
        "a": 1,
      }
      """

      assert [
               {:let, 1, ["x"], _},
               {:let, 4, ["y"], {:list, 4, [_, _]}},
               {:let, 8, ["z"], {:map, 8, [_]}}
             ] =
               parse!(source)
    end

    test "semicolons separate statements, and comments are ignored" do
      assert parse!("a(); b() // done\n// alone\nc()") == [
               {:call, 1, {:var, 1, "a"}, []},
               {:call, 1, {:var, 1, "b"}, []},
               {:call, 3, {:var, 3, "c"}, []}
             ]
    end

    test "imports, with and without a name" do
      assert parse!(~s(import "mail/client"\nimport "tasks" as T)) == [
               {:import, 1, "mail/client", nil},
               {:import, 2, "tasks", "T"}
             ]
    end
  end

  describe "actors" do
    test "members are grouped by kind" do
      source = """
      actor TaskList {
        version 3
        tasks = {}
        next_id = 1

        fn find(id) { return this.tasks[id] }

        on add(title) { return title }

        migrate(2, old, params) {
          return old
        }
      }
      """

      assert [{:actor, 1, "TaskList", members}] = parse!(source)
      assert [{:version, 2, 3}] = members.versions

      assert [{:field, 3, "tasks", {:map, 3, []}}, {:field, 4, "next_id", {:lit, 4, 1}}] =
               members.fields

      assert [{:fn_def, 6, "find", ["id"], _}] = members.functions
      assert [{:on, 8, "add", ["title"], _}] = members.handlers
      assert [{:migrate, 10, 2, ["old", "params"], [_]}] = members.migrations
    end

    test "an empty actor" do
      assert parse!("actor Empty {}") == [
               {:actor, 1, "Empty",
                %{fields: [], versions: [], migrations: [], functions: [], handlers: []}}
             ]
    end
  end

  describe "positions" do
    test "each node holds the line and column where it starts" do
      {:ok, [stmt]} = Syntax.parse("let x =\n\tf(a, -1)")

      assert {:let, {1, 1}, ["x"],
              {:call, {2, 3}, {:var, {2, 2}, "f"},
               [{:var, {2, 4}, "a"}, {:unop, {2, 7}, :-, {:lit, {2, 8}, 1}}]}} = stmt
    end

    test "a column counts characters, not bytes" do
      assert {:ok, [{:binop, {1, 8}, :+, {:lit, {1, 1}, "café"}, {:var, {1, 10}, "x"}}]} =
               Syntax.parse(~S("café" + x))
    end

    test "a key split from a symbol keeps its column" do
      assert {:ok, [{:map, {1, 1}, [{{:var, {1, 2}, "a"}, {:var, {1, 4}, "b"}}]}]} =
               Syntax.parse("{a:b}")
    end
  end

  describe "triple-quoted strings" do
    test "hold everything between the quotes as written" do
      assert expr!(~S("""say "hi"\n""")) == {:lit, 1, ~S(say "hi"\n)}
      assert expr!(~S("""\""")) == {:lit, 1, "\\"}
      assert expr!(~S("""""")) == {:lit, 1, ""}
      assert expr!(~S("""a""b""")) == {:lit, 1, ~S(a""b)}
      assert expr!(~S("""~^ café""")) == {:lit, 1, "~^ café"}
    end

    test "span lines, keeping every line break and indentation" do
      assert expr!(~s("""\n  a\r\n\n\tb\n""")) == {:lit, 1, "\n  a\r\n\n\tb\n"}
    end

    test "end at the first closing quotes, so two on one line are two strings" do
      assert expr!(~S("""a""" + """b""")) ==
               {:binop, 1, :+, {:lit, 1, "a"}, {:lit, 1, "b"}}

      assert expr!(~S("""a""" + "\"\"\"" + """b""")) |> elem(0) == :binop
    end

    test "may start with quotes but not end with one" do
      assert expr!(~S(""""a" b""")) == {:lit, 1, ~S("a" b)}
      assert expr!(~S("""""a" b""")) == {:lit, 1, ~S(""a" b)}

      message =
        ~S(this quote follows the """ that ends the string; to end the text with a quote, add it: """text""" + "\"")

      assert {:error, %{line: 1, column: 21, message: ^message}} =
               Syntax.parse(~S(let s = """say "é"""" + x))

      assert {:error, %{line: 2, column: 9, message: ^message}} =
               Syntax.parse(~s(let s = """a\n\té "b"""" + "c"))
    end

    test "hold comments and definitions as text" do
      source = ~s|let s = """\n/// Not a doc.\nfn f() {} // text\n"""\n/// A doc.\nfn g() {}|

      assert {:ok, [{:let, _, ["s"], {:lit, _, text}}, {:fn_def, {6, 1}, "g", [], []}],
              %{{:fn, "g"} => "A doc."}} = Syntax.parse_documented(source)

      assert text == "\n/// Not a doc.\nfn f() {} // text\n"
    end

    test "are allowed wherever a string is" do
      assert expr!(~S({"""a""": 1})) == expr!(~S({"a": 1}))
      assert expr!(~S({"""k""":v})) == expr!(~S({"k":v}))
      assert parse!(~S(import """glebe/http""" as H)) == [{:import, 1, "glebe/http", "H"}]
      assert expr!(~S(m["""k"""])) == expr!(~S(m["k"]))
    end

    test "a statement ends after one, and positions after it are right" do
      assert {:ok, [{:let, {1, 1}, _, _}, {:let, {3, 1}, _, _}]} =
               Syntax.parse(~s(let a = """x\ny"""\nlet b = 1))

      assert {:error, %{line: 3, column: 9, message: "unexpected character @"}} =
               Syntax.parse(~s(let a = """x\n\té\n\té""" + @))

      assert {:ok, [{:binop, _, :+, _, {:var, {2, 8}, "y"}}]} =
               Syntax.parse(~s("""x\né""" + y))
    end

    test "one never closed is an error where it starts" do
      message = ~S(this string starts with """ and is never closed)

      for text <- [~s(a\nlet y = "b"\n), ~S(a""), ~S(a"), "", ~S(")] do
        assert {:error, %{line: 2, column: 9, message: ^message}} =
                 Syntax.parse(~s(let x = 1\nlet s = """) <> text)
      end
    end

    test "didn't parse before: an empty string never comes just before a string" do
      assert {1, "syntax error before: " <> _} = error(~S("" "a"))
      assert expr!(~S("" + "a")) == {:binop, 1, :+, {:lit, 1, ""}, {:lit, 1, "a"}}
    end
  end

  describe "errors" do
    test "a syntax error names its position and the token" do
      assert {:error, %{line: 2, column: 5, message: "syntax error before: '='"}} =
               Syntax.parse("let x = 1\nlet = 2")

      assert {:error, %{line: 1, column: 10, message: "unexpected end of source"}} =
               Syntax.parse("x = (1 + ")
    end

    test "a dot after anything but this or a module name" do
      assert error(~S(m.name)) ==
               {1, ~S(a dot follows only `this` or a module name; read a map's key with m["key"])}

      assert {1, _} = error("this.a.b")
    end

    test "only variables, fields and elements can be assigned to" do
      assert error("f() = 1") == {1, "only a variable, a field or an element can be assigned to"}
    end

    test "try needs a catch or a finally" do
      assert error("try { f() }") == {1, "try needs a catch or a finally"}
    end

    test "a field is declared without let" do
      assert {:error,
              %{line: 2, column: 3, message: "declare a field as `name = value`, without `let`"}} =
               Syntax.parse("actor A {\n  let count = 0\n}")
    end

    test "an actor's body holds only its members" do
      message = "an actor's body holds only fields, `version`, `migrate`, `fn` and `on`"
      assert error("actor A {\n  schema 2\n}") == {2, message}
      assert error("actor A {\n  setup(1, a, b) {}\n}") == {2, message}
      assert {2, "syntax error before: " <> _} = error("actor A {\n  f()\n}")
    end

    test "source that isn't valid UTF-8" do
      assert {:error, %{line: 2, column: 4, message: "the source is not valid UTF-8"}} =
               Syntax.parse("x = 1\nab " <> <<0xFF>> <> " c")
    end

    test "characters and escapes Glebe doesn't use" do
      assert {:error, %{line: 2, column: 11, message: "unexpected character @"}} =
               Syntax.parse("let x = 1\nlet y = x @ 2")

      assert error(~S(let s = "a\qb")) == {1, ~S(unexpected character \q)}
    end
  end

  describe "strip_comments/1" do
    test "removes plain comments and keeps doc comments, strings and lines" do
      source = """
      // A plain comment.
      /// Says hi.
      fn hi() {
        let a = "// not a comment" // a trailing one
        let b = "a \\" quote" //// four slashes
        return a + b
      }
      """

      assert Syntax.strip_comments(source) == """

             /// Says hi.
             fn hi() {
               let a = "// not a comment"
               let b = "a \\" quote"
               return a + b
             }
             """
    end

    test "keeps triple-quoted strings whole, and finds the comments after them" do
      source = ~S'''
      let a = """keep // this "
        and   // this
        /// and this""" // drop
      let b = """x""" + "// y" // drop """
      /// Doc with """ in it
      fn f() {} // drop "
      // drop """
      let c = 1 // drop
      '''

      stripped = Syntax.strip_comments(source)
      refute stripped =~ "drop"
      assert stripped =~ ~s(keep // this "\n  and   // this\n  /// and this"""\n)

      assert stripped =~
               ~s|let b = """x""" + "// y"\n/// Doc with """ in it\nfn f() {}\n\nlet c = 1\n|

      assert Syntax.parse_documented(stripped) == Syntax.parse_documented(source)
    end

    test "keeps what every library module parses to" do
      for path <- Path.wildcard(Application.app_dir(:glebe, "priv/library/*.glebe")) do
        source = File.read!(path)

        assert Syntax.parse_documented(Syntax.strip_comments(source)) ==
                 Syntax.parse_documented(source),
               path
      end
    end
  end

  describe "Segments.split/1" do
    alias Glebe.Syntax.Segments

    # The lexer and Segments each find the strings of a source. Compare
    # them on random mixes of what starts, ends and escapes a string.
    test "finds the strings the lexer finds" do
      pieces = [~S("), ~S("""), "//", "///", "\\", "\n", " ", "x", "é"]
      :rand.seed(:exsss, {1, 2, 3})

      for _ <- 1..20_000 do
        source = Enum.map_join(1..:rand.uniform(14), fn _ -> Enum.random(pieces) end)
        segments = Segments.split(source)
        assert Enum.map_join(segments, &elem(&1, 1)) == source

        {:ok, tokens, _} = source |> String.to_charlist() |> :glebe_lexer.string()

        # A string with an escape Glebe doesn't use is an `illegal` token
        # of two characters. After an extra quote the two may differ,
        # which is harmless since the source doesn't parse.
        unless List.keymember?(tokens, :extra_quote, 0) do
          strings =
            Enum.count(tokens, fn token ->
              match?({:string, _, _}, token) or
                match?({:illegal, _, <<"\\", _, _::binary>>}, token)
            end)

          assert strings == Enum.count(segments, &(elem(&1, 0) == :string)), inspect(source)
          docs = for {:doc, _, text} <- tokens, do: text
          assert docs == for({:doc, text} <- segments, do: text), inspect(source)
        end
      end
    end
  end
end
