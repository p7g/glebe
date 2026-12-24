defmodule Experiments.Style.Records do
  @moduledoc """
  Translates the records that version D describes to Glebe, which has
  none, so its answers can be checked and run.

  `record Job { id, state = "waiting" }` becomes a function `Job(id)`
  that returns a map, and `job.state` becomes `job["state"]`. A record
  therefore takes a field its declaration lacks, which the described
  language refuses.
  """

  alias Glebe.Syntax
  alias Glebe.Syntax.Segments

  @doc "Returns `source` with its records translated."
  def translate(source) do
    source |> Syntax.strip_comments() |> declarations() |> fields()
  end

  defp declarations(source) do
    case Regex.run(~r/^record\s+(\w+)\s*\{/m, source, return: :index) do
      nil ->
        source

      [{at, len}, {name_at, name_len}] ->
        name = binary_part(source, name_at, name_len)
        rest = binary_part(source, at + len, byte_size(source) - at - len)
        {body, rest} = split_body(rest)
        binary_part(source, 0, at) <> constructor(name, body) <> declarations(rest)
    end
  end

  defp constructor(name, body) do
    fields =
      for field <- body, field = String.trim(field), field != "" do
        case String.split(field, ~r/\s*=\s*/, parts: 2) do
          [name, default] -> {name, default}
          [name] -> {name, nil}
        end
      end

    params = for {field, nil} <- fields, do: field
    pairs = Enum.map_join(fields, ", ", fn {f, default} -> ~s("#{f}": #{default || f}) end)
    "fn #{name}(#{Enum.join(params, ", ")}) {\n  return {#{pairs}}\n}"
  end

  # Splits the text after a declaration's opening brace into its fields,
  # which commas or line breaks separate, and the text after its closing
  # brace.
  defp split_body(text, depth \\ 0, field \\ "", fields \\ []) do
    case text do
      "}" <> rest when depth == 0 ->
        {Enum.reverse([field | fields]), rest}

      "///" <> rest ->
        [_, rest] = String.split(rest, "\n", parts: 2)
        split_body(rest, depth, field, fields)

      "\"" <> rest ->
        [string] = Regex.run(~r/^([^"\\]|\\.)*"/, rest, capture: :first)
        rest = String.replace_prefix(rest, string, "")
        split_body(rest, depth, field <> "\"" <> string, fields)

      <<c, rest::binary>> when c in ~c",\n" and depth == 0 ->
        split_body(rest, depth, "", [field | fields])

      <<c, rest::binary>> when c in ~c"{[(" ->
        split_body(rest, depth + 1, <<field::binary, c>>, fields)

      <<c, rest::binary>> when c in ~c"}])" ->
        split_body(rest, depth - 1, <<field::binary, c>>, fields)

      <<c, rest::binary>> ->
        split_body(rest, depth, <<field::binary, c>>, fields)
    end
  end

  # `this.name` is a field of the actor and `Name.name` a module's, so
  # match those first and keep them.
  @access ~r/(?:\bthis|\b[A-Z]\w*)\.\w+|(?<=[\w\])])\.([a-z_]\w*)/

  defp fields(source) do
    source
    |> Segments.split()
    |> Enum.map_join(fn
      {:code, code} ->
        Regex.replace(@access, code, fn
          kept, "" -> kept
          _, field -> ~s(["#{field}"])
        end)

      segment ->
        elem(segment, 1)
    end)
  end
end
