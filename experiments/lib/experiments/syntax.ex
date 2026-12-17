defmodule Experiments.Syntax do
  @moduledoc """
  Parses source text in either block style into one shared syntax tree.

  Every node is a tuple whose first element is its kind and whose second is
  its line. Bodies are lists of nodes. Names are strings.

  Statements:

      {:let, line, names, expr}
      {:assign, line, op, target, expr}       op is :=, :"+=", :"-=", :"*=" or :"/="
      {:multi_assign, line, names, expr}      a, b = expr
      {:if, line, [{cond, body}], else_body}  else_body is nil when absent
      {:while, line, cond, body}
      {:for, line, names, iterable, body}
      {:return, line, expr_or_nil}
      {:break, line}
      {:continue, line}
      {:raise, line, expr}
      {:try, line, body, catch_var, catch_body, finally_body}
      {:fn_def, line, name, params, body}
      {:actor, line, name, params, body}
      {:on, line, name, params, body}
      {:import, line, path, alias_or_nil}

  Expressions:

      {:lit, line, value}                     integers, floats, strings, booleans, nil
      {:sym, line, name}
      {:var, line, name}
      {:ivar, line, name}                     @name (do/end only)
      {:tuple, line, exprs}
      {:list, line, exprs}
      {:map, line, [{key, value}]}
      {:brace, line, items}                   do/end style only: `{ }`, a map or a
                                              tuple depending on the variant; each
                                              item is an expr or a {key, value} pair
      {:range, line, from, to, inclusive?}
      {:binop, line, op, left, right}         op is the operator as written, so
                                              :"&&" and :and are both kept
      {:unop, line, op, expr}
      {:call, line, callee, args}
      {:dot_call, line, receiver, name, args} `x.f(args)`: a method or a module's
                                              function, decided by later passes
      {:dot, line, receiver, name}            `x.f` without arguments
      {:index, line, expr, index}
      {:msg, line, name, args}                `:inc(5)`
      {:fn, line, params, body}               body is a list, or {:arrow, expr} for
                                              the braces style's `fn(x) => expr`

  `if` is a statement in the braces style and an expression in the do/end
  style; both parse to the same node.
  """

  alias Experiments.Syntax.Layout

  @parsers %{braces: :experiments_braces_parser, do_end: :experiments_do_end_parser}

  @doc """
  Parses `source` written in `style` (`:braces` or `:do_end`).

  Returns `{:ok, body}` or `{:error, %{line: line, message: message}}`. A
  syntax error's message names the token the parser stopped at.
  """
  def parse(source, style) when is_map_key(@parsers, style) do
    {:ok, tokens, _end_line} = source |> String.to_charlist() |> :experiments_lexer.string()

    case tokens |> Layout.run(style) |> @parsers[style].parse() do
      {:ok, body} ->
        {:ok, body}

      {:error, {line, module, message}} ->
        {:error, %{line: line, message: readable(module.format_error(message))}}
    end
  end

  # yecc prints a token's binary value as Erlang source, such as
  # <<"error">>. Print the text alone.
  defp readable(message) do
    message
    |> to_string()
    |> String.replace(~r/<<"((?:[^"\\]|\\.)*)">>/, "\\1")
  end

  @doc """
  Returns the numbers of the lines in `source` that hold only whitespace.
  """
  def blank_lines(source) do
    source
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.filter(fn {line, _} -> String.trim(line) == "" end)
    |> Enum.map(&elem(&1, 1))
  end
end
