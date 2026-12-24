defmodule Experiments.Harness.Answer do
  @moduledoc """
  Reads the files out of a model's answer.
  """

  # A line that names a file: a markdown heading, a bold line or a bare
  # line, holding only the file name, optionally in backticks. A heading
  # or bold line may leave out the extension.
  @name_line ~r/^\s*(?:\#{1,6}\s*|\*\*)?`?([A-Za-z0-9_\/]+)\.(?:src|glebe)`?(?:\*\*)?:?\s*$/
  @bare_name_line ~r/^\s*(?:\#{1,6}\s*`?([a-z0-9_]+)`?|\*\*`?([a-z0-9_]+)`?\*\*)\s*$/

  @doc """
  Returns the files in `text`.

  A file is a line naming `name.src` or `name.glebe` (or a heading naming `name`) followed
  by a fenced code block. The
  result is a map with:

    * `:files` - a list of `%{module, source, fence}`, where `fence` is the
      info string after the opening backticks, such as `"ruby"`, or `""`.
    * `:stray_blocks` - how many code blocks no file name preceded.
  """
  def parse(text) do
    lines = String.split(text, "\n")
    walk(lines, nil, %{files: [], stray_blocks: 0})
  end

  defp walk([], _name, acc), do: %{acc | files: Enum.reverse(acc.files)}

  defp walk([line | rest], name, acc) do
    cond do
      fence = opening_fence(line) ->
        {body, rest} = take_block(rest, fence.ticks, [])

        acc =
          if name,
            do: %{acc | files: [%{module: name, source: body, fence: fence.info} | acc.files]},
            else: %{acc | stray_blocks: acc.stray_blocks + 1}

        walk(rest, nil, acc)

      match = Regex.run(@name_line, line) ->
        walk(rest, Enum.at(match, 1), acc)

      match = Regex.run(@bare_name_line, line) ->
        walk(rest, match |> tl() |> Enum.find(&(&1 != "")), acc)

      String.trim(line) == "" ->
        walk(rest, name, acc)

      true ->
        walk(rest, nil, acc)
    end
  end

  defp opening_fence(line) do
    case Regex.run(~r/^\s*(`{3,})\s*([^`\s]*)\s*$/, line) do
      [_, ticks, info] -> %{ticks: ticks, info: info}
      nil -> nil
    end
  end

  defp take_block([], _ticks, acc), do: {Enum.join(Enum.reverse(acc), "\n") <> "\n", []}

  defp take_block([line | rest], ticks, acc) do
    if String.trim(line) == ticks,
      do: {Enum.join(Enum.reverse(acc), "\n") <> "\n", rest},
      else: take_block(rest, ticks, [line | acc])
  end
end
