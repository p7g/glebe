defmodule Glebe.Value do
  @moduledoc """
  Converts values between Glebe and Elixir, as the host API's table of
  values describes.

  Both directions copy: a list or map becomes an ordinary immutable Elixir
  term on the way out, and fresh heap objects on the way in. A symbol
  becomes an existing atom of the same name when there is one, and a
  `Glebe.Symbol` otherwise, so converting never creates atoms. Functions
  and actor definitions become opaque `Glebe.Opaque` structs that Elixir
  can pass back but not run.
  """

  import Glebe.Error, only: [raise_error: 2]
  alias Glebe.Heap

  defmodule Symbol do
    @moduledoc "A symbol whose name is not an existing atom."
    defstruct [:name]
  end

  defmodule Opaque do
    @moduledoc "A function or actor definition, which Elixir can only pass back."
    defstruct [:value]
  end

  @doc """
  Returns `value` as an Elixir term, reading its lists and maps from
  `heap`. Raises `bad_value` for a list or map that contains itself,
  which an Elixir term can't represent.
  """
  def to_elixir(value, heap), do: out(value, heap, MapSet.new())

  defp out(value, _heap, _path)
       when is_nil(value) or is_boolean(value) or is_number(value) or is_binary(value),
       do: value

  defp out({:sym, name}, _heap, _path) do
    String.to_existing_atom(name)
  rescue
    ArgumentError -> %Symbol{name: name}
  end

  defp out({:tup, elements}, heap, path) do
    elements |> Tuple.to_list() |> Enum.map(&out(&1, heap, path)) |> List.to_tuple()
  end

  defp out({:range, from, to, true}, _heap, _path), do: from..to//1
  defp out({:range, from, to, false}, _heap, _path), do: from..(to - 1)//1

  defp out({:obj, id}, heap, path) do
    if MapSet.member?(path, id) do
      raise_error(:bad_value, "a list or map that contains itself can't leave the actor")
    end

    path = MapSet.put(path, id)

    case Heap.kind(heap, id) do
      :list ->
        Enum.map(Heap.list_items(heap, id), &out(&1, heap, path))

      :map ->
        Map.new(Heap.map_entries(heap, id), fn {k, v} ->
          {out(k, heap, path), out(v, heap, path)}
        end)
    end
  end

  defp out(value, _heap, _path), do: %Opaque{value: value}

  @doc """
  Returns the Glebe value for the Elixir `term`, with any lists and maps
  allocated in `heap`, as `{value, heap}`. Raises `bad_value` for a term
  with no Glebe equivalent, such as a pid or a binary that isn't UTF-8.
  """
  def from_elixir(term, heap) when is_integer(term) do
    if Glebe.Ops.int_fits?(term),
      do: {term, heap},
      else:
        raise_error(
          :bad_value,
          "an integer larger than #{Glebe.Ops.int_bits()} bits has no Glebe equivalent"
        )
  end

  def from_elixir(term, heap)
      when is_nil(term) or is_boolean(term) or is_number(term),
      do: {term, heap}

  def from_elixir(term, heap) when is_binary(term) do
    if String.valid?(term),
      do: {term, heap},
      else: raise_error(:bad_value, "a binary that isn't UTF-8 has no Glebe equivalent")
  end

  def from_elixir(term, heap) when is_atom(term), do: {{:sym, Atom.to_string(term)}, heap}
  def from_elixir(%Symbol{name: name}, heap), do: {{:sym, name}, heap}
  def from_elixir(%Opaque{value: value}, heap), do: {value, heap}

  def from_elixir(%Range{first: first, last: last, step: 1}, heap),
    do: {{:range, first, last, true}, heap}

  def from_elixir(term, heap) when is_tuple(term) do
    {items, heap} = all(Tuple.to_list(term), heap)
    {{:tup, List.to_tuple(items)}, heap}
  end

  def from_elixir(term, heap) when is_list(term) do
    {items, heap} = all(term, heap)
    Heap.new_list(heap, items)
  end

  def from_elixir(term, heap) when is_map(term) and not is_struct(term) do
    {pairs, heap} =
      Enum.map_reduce(term, heap, fn {k, v}, heap ->
        {k, heap} = from_elixir(k, heap)
        {v, heap} = from_elixir(v, heap)
        {{k, v}, heap}
      end)

    Heap.new_map(heap, pairs)
  end

  def from_elixir(term, _heap),
    do: raise_error(:bad_value, "#{inspect(term)} has no Glebe equivalent")

  defp all(terms, heap), do: Enum.map_reduce(terms, heap, &from_elixir/2)
end
