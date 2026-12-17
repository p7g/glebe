defmodule Glebe.TestHelpers do
  @moduledoc false

  # Returns `term` with every position `{line, column}` replaced by its
  # line, so tests can spell trees compactly. Tests of columns read
  # positions directly.
  def lines(%MapSet{} = set), do: set
  def lines(%module{} = struct), do: struct(module, lines(Map.from_struct(struct)))

  def lines(map) when is_map(map) do
    Map.new(map, fn
      {:pos, {line, _column}} -> {:pos, line}
      {k, v} -> {k, lines(v)}
    end)
  end

  def lines(list) when is_list(list), do: Enum.map(list, &lines/1)

  def lines(tuple) when is_tuple(tuple) do
    case Tuple.to_list(tuple) do
      [tag, {line, column} | rest]
      when (is_atom(tag) or is_binary(tag)) and is_integer(line) and is_integer(column) ->
        List.to_tuple([tag, line | Enum.map(rest, &lines/1)])

      items ->
        items |> Enum.map(&lines/1) |> List.to_tuple()
    end
  end

  def lines(other), do: other
end

ExUnit.start()
