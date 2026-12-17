defmodule Experiments.SyntaxTest do
  use ExUnit.Case, async: true

  alias Experiments.Syntax

  # Returns the tree for `source` with line numbers replaced by 0, so trees
  # from the two styles compare equal when they mean the same program.
  defp parse!(source, style) do
    {:ok, body} = Syntax.parse(source, style)
    strip(body)
  end

  defp strip(list) when is_list(list), do: Enum.map(list, &strip/1)

  defp strip(tuple) when is_tuple(tuple) do
    case Tuple.to_list(tuple) do
      [kind, line | rest] when is_atom(kind) and is_integer(line) ->
        List.to_tuple([kind, 0 | strip(rest)])

      items ->
        items |> strip() |> List.to_tuple()
    end
  end

  defp strip(other), do: other

  test "an actor parses to the same tree in both styles" do
    braces = """
    actor Counter(start) {
      let count = start

      fn add(by) {
        count += by
      }

      on inc(by) {
        add(by)
        return count
      }
    }

    let c = spawn(Counter, 0)
    call(c, :inc(5))
    """

    do_end = """
    actor Counter(start)
      let count = start

      def add(by)
        count += by
      end

      on inc(by) do
        add(by)
        return count
      end
    end

    let c = spawn(Counter, 0)
    call(c, :inc(5))
    """

    assert parse!(braces, :braces) == parse!(do_end, :do_end)

    assert [{:actor, 0, "Counter", ["start"], [_let, _def, {:on, 0, "inc", ["by"], _}]}, _, call] =
             parse!(braces, :braces)

    assert {:call, 0, {:var, 0, "call"}, [{:var, 0, "c"}, {:msg, 0, "inc", [{:lit, 0, 5}]}]} =
             call
  end

  test "control flow parses to the same tree in both styles" do
    braces = """
    if score > 90 {
      grade = "A"
    } else if score > 80 {
      grade = "B"
    }
    else {
      grade = "C"
    }

    for name, n in items(counts) { total += n }

    try {
      let v = call(store, :get("k"))
    } catch err {
      raise err
    } finally {
      done = true
    }
    """

    do_end = """
    if score > 90
      grade = "A"
    elsif score > 80 do
      grade = "B"
    else
      grade = "C"
    end

    for name, n in items(counts) do total += n end

    try
      let v = call(store, :get("k"))
    catch err
      raise err
    finally
      done = true
    end
    """

    assert parse!(braces, :braces) == parse!(do_end, :do_end)
  end

  test "newlines inside brackets and after operators continue a statement" do
    source = """
    let total = a +
      b
    let xs = [
      1,
      2,
    ]
    let m = {
      "a": 1,
      "b": (1, 2)
    }
    let ys = xs
      .map(f)
    """

    assert [
             {:let, 0, ["total"], {:binop, 0, :+, _, _}},
             {:let, 0, ["xs"], {:list, 0, [_, _]}},
             {:let, 0, ["m"], {:map, 0, [_, {_, {:tuple, 0, [_, _]}}]}},
             {:let, 0, ["ys"], {:dot_call, 0, {:var, 0, "xs"}, "map", [_]}}
           ] = parse!(source, :braces)
  end

  test "lambdas keep their newlines inside call arguments" do
    braces = """
    let ys = map(xs, fn(x) {
      let y = x * 2
      return y
    })
    let zs = map(xs, fn(x) => x + 1)
    """

    do_end = """
    let ys = map(xs, fn(x) ->
      let y = x * 2
      return y
    end)
    let zs = map(xs, fn x -> x + 1 end)
    """

    assert [{:let, 0, _, {:call, 0, _, [_, {:fn, 0, ["x"], [_, _]}]}}, arrow] =
             parse!(braces, :braces)

    assert {:let, 0, _, {:call, 0, _, [_, {:fn, 0, ["x"], {:arrow, _}}]}} = arrow

    assert [_, {:let, 0, _, {:call, 0, _, [_, {:fn, 0, ["x"], [{:binop, 0, :+, _, _}]}]}}] =
             parse!(do_end, :do_end)
  end

  test "`{a:b}` is a map entry, and `:b` after an operator is a symbol" do
    assert [{:map, 0, [{{:var, 0, "a"}, {:var, 0, "b"}}]}] = parse!("{a:b}", :braces)
    assert [{:binop, 0, :==, _, {:sym, 0, "b"}}] = parse!("x == :b", :braces)
  end

  test "the do/end style parses `{ }` as a brace node and `%{ }` as a map" do
    assert [{:brace, 0, [{:sym, 0, "ok"}, {:var, 0, "x"}]}] = parse!("{:ok, x}", :do_end)
    assert [{:map, 0, [{{:lit, 0, "k"}, _}]}] = parse!(~s(%{"k" => 1}), :do_end)
  end

  test "`if` is an expression in the do/end style" do
    assert [{:let, 0, ["x"], {:if, 0, [_], [{:lit, 0, 2}]}}] =
             parse!("let x = if c do 1 else 2 end", :do_end)
  end

  test "do/end keywords are names in the braces style" do
    assert [{:let, 0, ["end"], _}] = parse!("let end = 10", :braces)
  end

  test "syntax errors name the line and the token" do
    assert {:error, %{line: 2, message: message}} =
             Syntax.parse("let x = 1\nxs |> map(f)", :braces)

    assert message =~ "|>"

    assert {:error, %{line: 1, message: message}} =
             Syntax.parse("xs.each do |x| print(x) end", :do_end)

    assert message =~ "do"
  end

  test "a syntax error prints a token's text without Erlang quoting" do
    {:error, %{message: message}} = Experiments.Syntax.parse("try\n  x\nrescue error\n  y\nend", :do_end)
    assert message == "syntax error before: error"
  end
end
