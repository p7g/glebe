defmodule Glebe.Version do
  @moduledoc """
  Computes the version hash that identifies a module's code.
  """

  @doc """
  Returns the SHA-256 hash of the parsed module `body` and the hashes of
  the modules it imports, given as `{path, hash}` pairs.

  Positions don't count, so a change to comments, blank lines or spacing
  keeps the hash. Any other change to the code, or to a module it imports,
  changes it.
  """
  def hash(body, imported) do
    term = {strip_positions(body), Enum.sort(imported)}
    :crypto.hash(:sha256, :erlang.term_to_binary(term, [:deterministic]))
  end

  # Every node is a tuple of its kind and its position, then its contents.
  # Other tuples, such as an `if` clause's `{cond, body}`, only group nodes.
  defp strip_positions(tuple) when is_tuple(tuple) do
    case Tuple.to_list(tuple) do
      [kind, {line, column} | rest]
      when is_atom(kind) and is_integer(line) and is_integer(column) ->
        List.to_tuple([kind, nil | Enum.map(rest, &strip_positions/1)])

      items ->
        items |> Enum.map(&strip_positions/1) |> List.to_tuple()
    end
  end

  defp strip_positions(list) when is_list(list), do: Enum.map(list, &strip_positions/1)

  defp strip_positions(map) when is_map(map),
    do: Map.new(map, fn {k, v} -> {k, strip_positions(v)} end)

  defp strip_positions(other), do: other
end
