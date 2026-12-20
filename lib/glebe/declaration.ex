defmodule Glebe.Declaration do
  @moduledoc """
  Parses the declarations that document native code: a signature such
  as `"index_of(b, part, from?)"` paired with its doc.

  A signature gives a name and its parameters. A parameter that ends in
  `?` may be left out, and optional parameters come last, so the
  argument counts a declaration accepts follow from its signature.
  `Glebe.Builtins` declares built-in functions this way, and
  `Glebe.Native` the handlers of native actors.
  """

  @doc """
  Returns `{name, params, arities, doc}` for the declaration
  `{signature, doc}`, with `doc` trimmed at the end and each optional
  parameter's name still ending in `?`. Raises `ArgumentError` for a
  signature that isn't a name and parameters, for optional parameters
  that aren't all last, and for an empty doc.
  """
  def parse({signature, doc}) when is_binary(signature) and is_binary(doc) do
    case Regex.run(~r/\A([a-z_][a-z0-9_]*)\(([^()]*)\)\z/, signature) do
      [_, name, params] ->
        params = if params == "", do: [], else: String.split(params, ", ")
        {required, optional} = Enum.split_while(params, &(not String.ends_with?(&1, "?")))

        unless Enum.all?(optional, &String.ends_with?(&1, "?")),
          do: raise(ArgumentError, "#{signature}: optional parameters must come last")

        if String.trim(doc) == "", do: raise(ArgumentError, "#{signature} has no doc")
        arities = Enum.to_list(length(required)..length(params)//1)
        {name, params, arities, String.trim_trailing(doc)}

      nil ->
        raise ArgumentError, "#{inspect(signature)} isn't a signature such as f(a, b?)"
    end
  end

  def parse(other),
    do: raise(ArgumentError, "#{inspect(other)} isn't a {signature, doc} pair of strings")

  @doc """
  Returns the declarations parsed, in order, raising `ArgumentError` as
  `parse/1` does and for a name declared twice.
  """
  def parse_all(declarations) do
    parsed = Enum.map(declarations, &parse/1)
    names = Enum.map(parsed, &elem(&1, 0))

    if names != Enum.uniq(names),
      do: raise(ArgumentError, "a name is declared twice in #{inspect(names)}")

    parsed
  end

  @doc """
  Returns `text` with each line behind `prefix`, as comment lines.
  Empty lines get the prefix alone.
  """
  def comment(prefix, text) do
    text
    |> String.split("\n")
    |> Enum.map_join(fn
      "" -> prefix <> "\n"
      line -> prefix <> " " <> line <> "\n"
    end)
  end

  @doc """
  Returns `text` broken into lines of at most `width` characters, at
  spaces outside backquotes, so code such as `` `call(ref, (:get, k))` ``
  stays on one line. A word longer than `width` gets a line of its own.
  """
  def wrap(text, width) do
    ~r/`[^`]*`\S*|\S+/
    |> Regex.scan(text)
    |> List.flatten()
    |> Enum.reduce([], fn
      word, [] ->
        [word]

      word, [line | lines] ->
        if String.length(line) + 1 + String.length(word) <= width,
          do: [line <> " " <> word | lines],
          else: [word, line | lines]
    end)
    |> Enum.reverse()
    |> Enum.join("\n")
  end
end
