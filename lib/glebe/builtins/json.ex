defmodule Glebe.Builtins.JSON do
  @moduledoc """
  Runs `JSON.encode` and `JSON.decode` inside a turn.

  `encode` writes nil, booleans, numbers, strings, lists and maps with
  string keys, and raises `type` for any other value, including a tuple,
  since `decode` couldn't give it back. A map's keys keep their order.
  It charges for each piece of text as it writes it.

  `decode` charges for the whole text first. It returns objects as maps
  whose keys keep the text's order, and raises `json` for text that isn't
  one JSON value with optional whitespace around it. A number that has no
  Glebe equivalent, such as an integer past the integer limit, raises
  `bad_value`.
  """

  import Glebe.Error, only: [raise_error: 2]
  alias Glebe.{Cost, Heap, Ops, Turn}

  @doc "Returns the JSON text for `value`."
  def encode(value) do
    value |> write(MapSet.new()) |> IO.iodata_to_binary()
  end

  @doc "Returns the value the JSON text `text` stands for."
  def decode(text) when is_binary(text) do
    Cost.charge("JSON.decode", byte_size(text))

    {tree, rest} =
      try do
        {tree, :ok, rest} = :json.decode(text, :ok, decoders())
        {tree, rest}
      catch
        :error, reason
        when reason == :unexpected_end or elem(reason, 0) in [:invalid_byte, :unexpected_sequence] ->
          raise_error(:json, message(reason))
      end

    unless blank?(rest), do: raise_error(:json, "the text continues after its JSON value")

    Turn.alloc(build(tree))
  end

  def decode(other),
    do:
      raise_error(
        :type,
        "JSON.decode takes a string, not #{Ops.show(other, limit: 200)}"
      )

  # ---------------------------------------------------------------------
  # Encoding

  defp write(nil, _path), do: piece("null")
  defp write(true, _path), do: piece("true")
  defp write(false, _path), do: piece("false")
  defp write(n, _path) when is_integer(n), do: piece(Integer.to_string(n))
  defp write(f, _path) when is_float(f), do: piece(:erlang.float_to_binary(f, [:short]))

  defp write(s, _path) when is_binary(s) do
    # Escaping can lengthen a string, by at most six times for control
    # characters. Charge for the bytes going in, which bounds the work.
    Cost.charge("JSON.encode", byte_size(s) + 2)
    :json.encode_binary(s)
  end

  defp write({:obj, id} = v, path) do
    if MapSet.member?(path, id),
      do: raise_error(:type, "JSON.encode can't write a list or map that contains itself")

    path = MapSet.put(path, id)

    case Heap.kind(id) do
      :list ->
        items = Heap.list_items(id)
        Cost.charge("JSON.encode", length(items) + 2)
        ["[", items |> Enum.map(&write(&1, path)) |> Enum.intersperse(","), "]"]

      :map ->
        entries = Heap.map_entries(id)
        Cost.charge("JSON.encode", 2 * length(entries) + 2)

        pairs =
          Enum.map(entries, fn
            {key, value} when is_binary(key) ->
              [write(key, path), ":", write(value, path)]

            {key, _value} ->
              refuse("a map key " <> Ops.show(key, limit: 200))
          end)

        ["{", Enum.intersperse(pairs, ","), "}"]

      _ ->
        refuse(Ops.show(v, limit: 200))
    end
  end

  defp write(v, _path), do: refuse(Ops.show(v, limit: 200))

  defp piece(text) do
    Cost.charge("JSON.encode", byte_size(text))
    text
  end

  defp refuse(what),
    do:
      raise_error(
        :type,
        "JSON.encode writes nil, booleans, numbers, strings, lists and maps with string keys, not #{what}"
      )

  # ---------------------------------------------------------------------
  # Decoding

  # Keep each object's members in the text's order, so that encoding the
  # value again writes them in that order.
  defp decoders do
    %{
      null: nil,
      object_push: fn key, value, acc -> [{key, value} | acc] end,
      object_finish: fn acc, old -> {{:json_object, :lists.reverse(acc)}, old} end
    }
  end

  defp blank?(<<c, rest::binary>>) when c in [?\s, ?\t, ?\n, ?\r], do: blank?(rest)
  defp blank?(rest), do: rest == ""

  defp message({:invalid_byte, byte}), do: "the text has an unexpected byte #{byte}"
  defp message(:unexpected_end), do: "the text ends before its JSON value does"
  # `:json` raises `:unexpected_sequence` for an escape it can't read and
  # for number text such as "1e400", which no float can hold. An escape
  # starts with a backslash; a number never does.
  defp message({:unexpected_sequence, "\\" <> _}),
    do: "the text has a string escape that isn't valid"

  defp message({:unexpected_sequence, _}), do: "a number in the text is too large"

  defp build({:json_object, pairs}),
    do: Heap.new_map(Enum.map(pairs, fn {k, v} -> {k, build(v)} end))

  defp build(items) when is_list(items), do: Heap.new_list(Enum.map(items, &build/1))
  defp build(term), do: Glebe.Value.from_elixir(term)
end
