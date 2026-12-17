defmodule Glebe.Syntax do
  @moduledoc """
  Parses Glebe source text into a syntax tree.

  Every node is a tuple whose first element is its kind and whose second
  is its position, `{line, column}`. Lines and columns count from 1, and a
  column is one character. Bodies are lists of nodes. Names and strings are
  binaries.

  Statements:

      {:let, pos, names, expr}                `let a, b = t` has two names
      {:assign, pos, op, target, expr}        op is :=, :"+=", :"-=", :"*=" or :"/=";
                                              target is a :var, :field or :index node
      {:if, pos, [{cond, body}], else_body}   else_body is nil when absent
      {:while, pos, cond, body}
      {:for, pos, names, iterable, body}
      {:return, pos, expr_or_nil}
      {:break, pos}
      {:continue, pos}
      {:raise, pos, expr}
      {:try, pos, body, catch_var, catch_body, finally_body}
                                              catch_var, catch_body and
                                              finally_body may each be nil
      {:fn_def, pos, name, params, body}
      {:actor, pos, name, members}            members is a map, below
      {:import, pos, path, alias_or_nil}

  An actor's members, each list in source order:

      %{fields: [{:field, pos, name, expr}],
        versions: [{:version, pos, n}],
        migrations: [{:migrate, pos, from, [old, params], body}],
        functions: [{:fn_def, pos, name, params, body}],
        handlers: [{:on, pos, name, params, body}]}

  Expressions:

      {:lit, pos, value}                      integers, floats, strings, booleans, nil
      {:sym, pos, name}
      {:var, pos, name}
      {:this, pos}
      {:field, pos, name}                     `this.name`
      {:qualified, pos, module, name}         `List.push`, `Tasks.TaskList`
      {:tuple, pos, exprs}
      {:list, pos, exprs}
      {:map, pos, [{key, value}]}
      {:range, pos, from, to, inclusive?}
      {:binop, pos, op, left, right}
      {:unop, pos, op, expr}                  op is :- or :!
      {:call, pos, callee, args}
      {:index, pos, expr, index}
      {:fn, pos, params, body}                `fn(x) => e` has the body [{:return, pos, e}]
  """

  alias Glebe.Syntax.Layout

  @doc """
  Parses `source`.

  Returns `{:ok, body}`, where `body` is a list of statements, or
  `{:error, %{line: line, column: column, message: message}}` for the first
  syntax error.
  """
  def parse(source) when is_binary(source) do
    if String.valid?(source),
      do: parse_valid(source),
      else: error(invalid_position(source), "the source is not valid UTF-8")
  end

  defp parse_valid(source) do
    {:ok, tokens, end_pos} = source |> String.to_charlist() |> :glebe_lexer.string()
    columns = character_columns(source)
    tokens = Enum.map(tokens, &put_elem(&1, 1, columns.(elem(&1, 1))))
    end_pos = columns.(end_pos)

    case Enum.find(tokens, &match?({:illegal, _, _}, &1)) do
      {:illegal, pos, text} ->
        error(pos, "unexpected character #{text}")

      nil ->
        # End with an explicit '$end' token, so an error at the end of the
        # source points just past its last character.
        case :glebe_parser.parse(Layout.run(tokens) ++ [{:"$end", end_pos}]) do
          {:ok, body} -> {:ok, body}
          {:error, {pos, :glebe_parser, message}} -> error(pos, readable(message))
        end
    end
  end

  # Leex counts a column per UTF-8 byte, and moves a tab to the next tab
  # stop, which with a tab size of 1 is two columns on. Returns a function
  # that converts a leex position to one that counts characters. Only lines
  # with a tab or a non-ASCII character need converting, so we build a table
  # for those alone.
  defp character_columns(source) do
    tables =
      for {text, line} <- Enum.with_index(String.split(source, "\n"), 1),
          not ascii_without_tabs?(text),
          into: %{},
          do: {line, column_table(text)}

    fn {line, column} = pos ->
      case tables do
        %{^line => table} -> {line, Map.get(table, column, column)}
        _ -> pos
      end
    end
  end

  defp ascii_without_tabs?(text), do: text =~ ~r/\A[\x00-\x08\x0A-\x7F]*\z/

  # Maps each leex column on a line to the character column there.
  defp column_table(text) do
    {table, leex_column, column} =
      text
      |> String.to_charlist()
      |> Enum.reduce({%{}, 1, 1}, fn char, {table, leex_column, column} ->
        width = if char == ?\t, do: 2, else: byte_size(<<char::utf8>>)
        {Map.put(table, leex_column, column), leex_column + width, column + 1}
      end)

    Map.put(table, leex_column, column)
  end

  # Returns the position of the first byte that isn't valid UTF-8.
  defp invalid_position(source) do
    valid = source |> String.chunk(:valid) |> Enum.take_while(&String.valid?/1) |> Enum.join()
    lines = String.split(valid, "\n")
    {length(lines), String.length(List.last(lines)) + 1}
  end

  defp error({line, column}, message),
    do: {:error, %{line: line, column: column, message: message}}

  # yecc names the token a syntax error stopped at, and prints a binary
  # value as Erlang source, such as <<"error">>. Print the text alone.
  defp readable(message) do
    message
    |> :glebe_parser.format_error()
    |> to_string()
    |> String.replace(~r/<<"((?:[^"\\]|\\.)*)">>/, "\\1")
    |> case do
      "syntax error before: " -> "unexpected end of source"
      text -> text
    end
  end
end
