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

  A doc comment is a run of lines that each start with `///`, directly
  before a line that starts with `fn`, `actor` or `on`. `parse_documented/1`
  returns them; `parse/1` treats them as comments, as it does a `///` line
  anywhere else.
  """

  alias Glebe.Syntax.{Layout, Segments}

  @doc """
  Parses `source`.

  Returns `{:ok, body}`, where `body` is a list of statements, or
  `{:error, %{line: line, column: column, message: message}}` for the first
  syntax error.
  """
  def parse(source) when is_binary(source) do
    with {:ok, body, _docs} <- parse_documented(source), do: {:ok, body}
  end

  @doc """
  Parses `source` as `parse/1` does, and also returns its doc comments.

  Returns `{:ok, body, docs}`, where `docs` maps each documented
  definition to its text, without the slashes and one space after them,
  with lines joined by newlines. A definition is named by a key that
  holds no position, so moving code keeps it: `{:fn, name}` for a module
  function, `{:actor, name}`, `{:helper, actor, name}` and
  `{:handler, actor, name}`.
  """
  def parse_documented(source) when is_binary(source) do
    if String.valid?(source),
      do: parse_valid(source),
      else: error(invalid_position(source), "the source is not valid UTF-8")
  end

  @doc """
  Returns `source` without its plain comments. Each `//` comment that
  isn't a `///` doc comment is removed with the spaces before it. Lines
  keep their numbers, text before a comment keeps its columns, and text
  inside strings is kept, so `source` parses to the same statements.
  """
  def strip_comments(source) when is_binary(source) do
    source |> Segments.split() |> strip([]) |> Enum.reverse() |> IO.iodata_to_binary()
  end

  # Remove the spaces before a comment from the code segment before it. A
  # string there ends in a quote, so it has none to remove.
  defp strip([{:code, code}, {:comment, _} | rest], acc),
    do: strip(rest, [trim_line_end(code, byte_size(code)) | acc])

  defp strip([{:comment, _} | rest], acc), do: strip(rest, acc)
  defp strip([segment | rest], acc), do: strip(rest, [elem(segment, 1) | acc])
  defp strip([], acc), do: acc

  defp trim_line_end(code, n) when n > 0 do
    if :binary.at(code, n - 1) in ~c" \t\r",
      do: trim_line_end(code, n - 1),
      else: binary_part(code, 0, n)
  end

  defp trim_line_end(_code, 0), do: ""

  defp parse_valid(source) do
    {:ok, tokens, end_pos} = source |> String.to_charlist() |> :glebe_lexer.string()
    lines = MapSet.new([{:"$end", end_pos} | tokens], &elem(elem(&1, 1), 0))
    columns = character_columns(source, lines)
    tokens = Enum.map(tokens, &put_elem(&1, 1, columns.(elem(&1, 1))))
    end_pos = columns.(end_pos)

    case Enum.find(tokens, &(elem(&1, 0) in [:illegal, :unclosed, :extra_quote])) do
      {:illegal, pos, text} ->
        error(pos, "unexpected character #{text}")

      {:unclosed, pos} ->
        error(pos, ~S(this string starts with """ and is never closed))

      {:extra_quote, pos, text} ->
        error(
          triple_end(pos, text),
          ~S(this quote follows the """ that ends the string; to end the text with a quote, add it: """text""" + "\"")
        )

      nil ->
        {tokens, docs} = take_docs(tokens)

        # End with an explicit '$end' token, so an error at the end of the
        # source points just past its last character.
        case :glebe_parser.parse(Layout.run(tokens) ++ [{:"$end", end_pos}]) do
          {:ok, body} -> {:ok, body, name_docs(body, docs)}
          {:error, {pos, :glebe_parser, message}} -> error(pos, readable(message))
        end
    end
  end

  # Returns the position just after a triple-quoted string that starts at
  # `pos` and holds `text`. Positions count code points, as tokens' do.
  defp triple_end({line, column}, text) do
    lines = String.split(text, "\n")
    last = lines |> List.last() |> String.codepoints() |> length()

    case length(lines) do
      1 -> {line, column + 3 + last + 3}
      n -> {line + n - 1, 1 + last + 3}
    end
  end

  # Removes the doc tokens from `tokens`, and returns the rest with a map
  # from the position of each documented keyword to its doc text. A doc
  # line counts only as the first token on its line; the run of doc lines
  # must end on the line just before the keyword.
  defp take_docs(tokens) do
    {kept, docs, _run, _line_start?} =
      Enum.reduce(tokens, {[], %{}, [], true}, fn token, {kept, docs, run, line_start?} ->
        case token do
          {:doc, {line, _}, text} when line_start? ->
            run = if run != [] and elem(hd(run), 0) == line - 1, do: run, else: []
            {kept, docs, [{line, doc_line(text)} | run], true}

          {:doc, _, _} ->
            {kept, docs, [], false}

          {:nl, _} ->
            {[token | kept], docs, run, true}

          {kind, {line, _} = pos} when kind in [:fn, :actor, :on] and run != [] ->
            docs =
              if elem(hd(run), 0) == line - 1,
                do:
                  Map.put(docs, pos, run |> Enum.reverse() |> Enum.map_join("\n", &elem(&1, 1))),
                else: docs

            {[token | kept], docs, [], false}

          _ ->
            {[token | kept], docs, [], false}
        end
      end)

    {Enum.reverse(kept), docs}
  end

  defp doc_line("///" <> text) do
    text = String.trim_trailing(text)
    if String.starts_with?(text, " "), do: binary_part(text, 1, byte_size(text) - 1), else: text
  end

  # Returns the docs of the definitions in `body`, keyed by what they
  # document. A doc before anything else, such as a lambda, is dropped.
  defp name_docs(_body, docs) when docs == %{}, do: %{}

  defp name_docs(body, docs) do
    for node <- body, reduce: %{} do
      acc ->
        case node do
          {:fn_def, pos, name, _, _} ->
            put_doc(acc, docs, pos, {:fn, name})

          {:actor, pos, name, members} ->
            acc = put_doc(acc, docs, pos, {:actor, name})

            acc =
              Enum.reduce(
                members.functions,
                acc,
                &put_doc(&2, docs, elem(&1, 1), {:helper, name, elem(&1, 2)})
              )

            Enum.reduce(
              members.handlers,
              acc,
              &put_doc(&2, docs, elem(&1, 1), {:handler, name, elem(&1, 2)})
            )

          _ ->
            acc
        end
    end
  end

  defp put_doc(acc, docs, pos, key) do
    case Map.fetch(docs, pos) do
      {:ok, text} -> Map.put(acc, key, text)
      :error -> acc
    end
  end

  # Leex counts a column per UTF-8 byte, and moves a tab to the next tab
  # stop, which with a tab size of 1 is two columns on. Returns a function
  # that converts a leex position on one of `lines` to one that counts
  # characters. Only lines with a tab or a non-ASCII character need
  # converting, so we build a table for those alone. Lines inside a string
  # hold no positions, and skipping them keeps a long string cheap.
  defp character_columns(source, lines) do
    tables =
      for {text, line} <- Enum.with_index(String.split(source, "\n"), 1),
          line in lines,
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
