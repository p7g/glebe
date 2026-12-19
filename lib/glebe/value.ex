defmodule Glebe.Value do
  @moduledoc """
  Converts values between Glebe and Elixir, as the host API's table of
  values describes.

  Both directions copy: a list or map becomes an ordinary immutable Elixir
  term on the way out, and fresh heap objects on the way in. A symbol
  becomes an existing atom of the same name when there is one, and a
  `Glebe.Symbol` otherwise, so converting never creates atoms. A reference
  becomes a `Glebe.Ref`, and bytes a `Glebe.Bytes`. Functions and actor definitions become opaque
  `Glebe.Value.Opaque` structs that Elixir can't run. A native actor can
  pass one back; the host can't (see `Glebe.Runtime.call/4`).

  `pack/3` and `unpack/1` copy a value from one actor's heap to another's,
  for messages between actors.
  """

  import Glebe.Error, only: [raise_error: 2]
  alias Glebe.Heap

  defmodule Symbol do
    @moduledoc "A symbol whose name is not an existing atom."
    defstruct [:name]
  end

  defmodule Opaque do
    @moduledoc """
    A function or actor definition, which Elixir can only pass back.
    `:value` holds it packed, as `Glebe.Value.pack/3` packs it, so a
    function keeps the values it captured.
    """
    defstruct [:value]
  end

  # The most values a function's captures may hold to leave for Elixir.
  @opaque_max 1_000_000

  @doc """
  Returns `value` as an Elixir term. Raises `bad_value` for a list or map
  that contains itself, which an Elixir term can't represent.
  """
  def to_elixir(value), do: out(value, MapSet.new())

  defp out(value, _path)
       when is_nil(value) or is_boolean(value) or is_number(value) or is_binary(value),
       do: value

  defp out({:sym, name}, _path) do
    String.to_existing_atom(name)
  rescue
    ArgumentError -> %Symbol{name: name}
  end

  defp out({:tup, elements, _}, path) do
    elements |> Tuple.to_list() |> Enum.map(&out(&1, path)) |> List.to_tuple()
  end

  defp out({:range, from, to, true}, _path), do: from..to//1
  defp out({:range, from, to, false}, _path), do: from..(to - 1)//1

  defp out({:obj, id}, path) do
    if MapSet.member?(path, id) do
      raise_error(:bad_value, "a list or map that contains itself can't leave the actor")
    end

    path = MapSet.put(path, id)

    case Heap.kind(id) do
      :list ->
        Enum.map(Heap.list_items(id), &out(&1, path))

      :map ->
        Map.new(Heap.map_entries(id), fn {k, v} ->
          {out(k, path), out(v, path)}
        end)
    end
  end

  defp out({:ref, pid, gates}, _path), do: %Glebe.Ref{pid: pid, gates: gates}
  defp out({:bytes, data}, _path), do: %Glebe.Bytes{data: data}

  defp out(value, _path) do
    {packed, _count} = pack(value, @opaque_max)
    %Opaque{value: packed}
  end

  @doc """
  Returns the Elixir form of the actor definition at entry `index` among
  the actors of the module `hash`, for a native actor to reply with.
  """
  def definition(hash, index), do: %Opaque{value: {{:def, hash, index}, {}}}

  @doc """
  Returns the Glebe value for the Elixir `term`, allocating its lists and
  maps. Raises `bad_value` for a term with no Glebe equivalent, such as a
  pid or a binary that isn't UTF-8.
  """
  def from_elixir(term) when is_integer(term) do
    if Glebe.Ops.int_fits?(term),
      do: term,
      else:
        raise_error(
          :bad_value,
          "an integer larger than #{Glebe.Ops.int_bits()} bits has no Glebe equivalent"
        )
  end

  def from_elixir(term)
      when is_nil(term) or is_boolean(term) or is_number(term),
      do: term

  def from_elixir(term) when is_binary(term) do
    if String.valid?(term),
      do: term,
      else: raise_error(:bad_value, "a binary that isn't UTF-8 has no Glebe equivalent")
  end

  def from_elixir(term) when is_atom(term), do: {:sym, Atom.to_string(term)}
  def from_elixir(%Symbol{name: name}), do: {:sym, name}
  def from_elixir(%Opaque{value: packed}), do: unpack(packed)
  def from_elixir(%Glebe.Ref{pid: pid, gates: gates}), do: {:ref, pid, gates}
  def from_elixir(%Glebe.Bytes{data: data}) when is_binary(data), do: {:bytes, data}

  def from_elixir(%Range{first: first, last: last, step: 1}),
    do: {:range, first, last, true}

  def from_elixir(term) when is_tuple(term),
    do: Glebe.Ops.tuple(all(Tuple.to_list(term)))

  def from_elixir(term) when is_list(term), do: Heap.new_list(all(term))

  def from_elixir(term) when is_map(term) and not is_struct(term) do
    # Convert each key before its value, in the map's order, so objects
    # get the same ids on every run.
    pairs =
      Enum.map(term, fn {k, v} ->
        k = from_elixir(k)
        {k, from_elixir(v)}
      end)

    Heap.new_map(pairs)
  end

  def from_elixir(term),
    do: raise_error(:bad_value, "#{inspect(term)} has no Glebe equivalent")

  defp all(terms), do: Enum.map(terms, &from_elixir/1)

  # ---------------------------------------------------------------------
  # Messages between actors

  # Charge for the values walked in pieces of this many.
  @charge_every 1024

  # The process dictionary key of the number of values `pack/3` has walked.
  # A count kept in the walk's state would copy the state for each value.
  @count :glebe_pack_count

  @doc "Returns the default for the most values a message may hold."
  def max_message, do: 100_000

  @doc """
  Returns `value` packed for `unpack/1` to copy into another process's
  heap, as `{packed, count}`.

  `packed` is `{root, objects}`. `objects` is an Elixir tuple holding each
  list, map and box reachable from `value` once, as `{:list, items}`,
  `{:map, pairs}` in insertion order, or `{:box, value}`. In `root` and in
  `objects`, each `{:obj, id}` becomes `{:obj, i}`, with `i` the object's
  position in `objects`, so objects shared within the value, and cycles,
  stay shared.

  `count` is the number of values walked, counting a tuple's elements each
  time the tuple is walked and an object's contents once. Raises
  `bad_value` once it passes `max`. Calls `charge` with the count in
  pieces as the walk goes, so a walk stops when it throws.
  """
  def pack(value, max, charge \\ fn _count -> :ok end) do
    :erlang.put(@count, 0)

    state = %{
      charge: charge,
      max: max,
      ids: %{},
      next: 0,
      queue: [],
      objects: %{},
      # While a collection pass runs, collect the code hashes copied, so
      # the pass keeps code that moves to an actor after it reported.
      code: if(Glebe.Collector.recording?(), do: [], else: nil)
    }

    {root, state} = walk(value, state)
    state = contents(state)
    if state.code, do: Glebe.Collector.note(state.code)
    count = :erlang.erase(@count)
    charge.(rem(count, @charge_every))
    objects = List.to_tuple(for i <- 0..(state.next - 1)//1, do: Map.fetch!(state.objects, i))
    {{root, objects}, count}
  end

  defp walk({:obj, id}, state) do
    state = count(state)

    case state.ids do
      %{^id => i} ->
        {{:obj, i}, state}

      ids ->
        i = state.next
        state = %{state | ids: Map.put(ids, id, i), next: i + 1, queue: [{id, i} | state.queue]}
        {{:obj, i}, state}
    end
  end

  defp walk({:tup, elements, size}, state) do
    {items, state} = elements |> Tuple.to_list() |> Enum.map_reduce(count(state), &walk/2)
    {{:tup, List.to_tuple(items), size}, state}
  end

  defp walk({:fn, hash, index, captures}, state) do
    {captures, state} = walk(captures, state |> count() |> code(hash))
    {{:fn, hash, index, captures}, state}
  end

  defp walk({:def, hash, _} = value, state), do: {value, state |> count() |> code(hash)}

  defp walk(value, state) when is_binary(value), do: {own(value), count(state)}
  defp walk({:bytes, data}, state), do: {{:bytes, own(data)}, count(state)}

  defp walk(value, state), do: {value, count(state)}

  # Returns the string `s` as a binary that holds only its own bytes.
  defp own(s) do
    # A string cut from a larger one, by `String.split` or `JSON.decode`
    # say, is a view of the larger one's bytes. A process's memory limit
    # counts the whole of those bytes once for each view the process is
    # sent, so a message of 600 lines cut from one megabyte counted as 600
    # megabytes. Copy the view's bytes instead. A string is copied at most
    # once this way, since the copy is no longer a view.
    if :binary.referenced_byte_size(s) > byte_size(s), do: :binary.copy(s), else: s
  end

  defp code(%{code: nil} = state, _hash), do: state
  defp code(%{code: code} = state, hash), do: %{state | code: [hash | code]}

  # Walks the contents of the objects found but not yet walked, which can
  # find more.
  defp contents(%{queue: []} = state), do: state

  defp contents(%{queue: [{id, i} | queue]} = state) do
    state = %{state | queue: queue}

    {entry, state} =
      case Heap.kind(id) do
        :list ->
          {items, state} = Enum.map_reduce(Heap.list_items(id), state, &walk/2)
          {{:list, items}, state}

        :map ->
          {pairs, state} =
            Enum.map_reduce(Heap.map_entries(id), state, fn {k, v}, state ->
              {k, state} = walk(k, state)
              {v, state} = walk(v, state)
              {{k, v}, state}
            end)

          {{:map, pairs}, state}

        :box ->
          {value, state} = walk(Heap.box_get(id), state)
          {{:box, value}, state}
      end

    contents(%{state | objects: Map.put(state.objects, i, entry)})
  end

  defp count(state) do
    count = :erlang.get(@count) + 1
    :erlang.put(@count, count)

    if count > state.max do
      raise_error(:bad_value, "a message holds at most #{state.max} values")
    end

    if rem(count, @charge_every) == 0, do: state.charge.(@charge_every)
    state
  end

  @doc """
  Returns the error map `{"kind": kind, "message": message}` packed as
  `pack/3` would pack it.
  """
  def packed_error(kind, message),
    do: {{:obj, 0}, {{:map, [{"kind", Atom.to_string(kind)}, {"message", message}]}}}

  @doc """
  Returns the error `packed` holds as an Elixir term, as `to_elixir/2`
  converts it. An error that can't be converted becomes a `bad_value`
  error map.
  """
  def packed_to_elixir(packed) do
    case packed_to_elixir_result(packed) do
      {:ok, term} -> term
      {:error, error} -> error
    end
  end

  @doc """
  Returns `{:ok, term}` with the value `packed` holds as an Elixir term,
  as `to_elixir/1` converts it, or `{:error, error}` with a `bad_value`
  error map when it can't be converted.
  """
  def packed_to_elixir_result(packed) do
    # Unpack into objects that last only for the conversion, since the
    # calling process holds one heap (see `Glebe.Heap`).
    Heap.scratch(fn ->
      {:ok, to_elixir(unpack(packed))}
    end)
  catch
    {:glebe_error, kind, message} ->
      {:error, %{"kind" => Atom.to_string(kind), "message" => message}}
  end

  @doc """
  Returns the value `packed` holds, as `pack/3` made it, with a fresh
  object for each object it holds.
  """
  def unpack({root, {}}), do: root

  def unpack({root, objects}) do
    # Reserve an id for every object first, so that objects can refer to
    # each other and to themselves, then build each object once. Object i
    # gets the id `base + i`.
    base = Heap.reserve(tuple_size(objects))
    fill(Tuple.to_list(objects), base, base)
    relink(root, base)
  end

  defp fill([{:list, items} | rest], id, base) do
    Heap.fill_list(id, relink_all(items, base))
    fill(rest, id + 1, base)
  end

  defp fill([{:map, pairs} | rest], id, base) do
    pairs = for {k, v} <- pairs, do: {relink(k, base), relink(v, base)}
    Heap.fill_map(id, pairs)
    fill(rest, id + 1, base)
  end

  defp fill([{:box, value} | rest], id, base) do
    Heap.fill_box(id, relink(value, base))
    fill(rest, id + 1, base)
  end

  defp fill([], _id, _base), do: :ok

  defp relink_all([item | items], base), do: [relink(item, base) | relink_all(items, base)]
  defp relink_all([], _base), do: []

  defp relink({:obj, i}, base), do: {:obj, base + i}

  defp relink({:tup, elements, size}, base) do
    {:tup, List.to_tuple(relink_all(Tuple.to_list(elements), base)), size}
  end

  defp relink({:fn, hash, index, captures}, base), do: {:fn, hash, index, relink(captures, base)}
  defp relink(value, _base), do: value
end
