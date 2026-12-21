defmodule Glebe.Value do
  @moduledoc """
  Converts values between Glebe and Elixir, as the host API's table of
  values describes.

  Both directions copy: a list or map becomes an ordinary immutable Elixir
  term on the way out, and fresh heap objects on the way in.

  | Glebe        | Elixir                                          |
  | ------------ | ----------------------------------------------- |
  | nil, booleans, integers, floats | the same                     |
  | string       | a UTF-8 binary                                  |
  | bytes        | `%Glebe.Bytes{data: binary}`                    |
  | symbol `:a`  | the atom `:a` if it exists, else `%Glebe.Value.Symbol{}` |
  | tuple        | tuple                                           |
  | list         | list                                            |
  | map          | map                                             |
  | range        | `Range` with step 1                             |
  | reference    | `%Glebe.Ref{}`                                  |
  | secret       | `%Glebe.Secret{}`, which holds no value          |
  | function, actor definition | `%Glebe.Value.Opaque{}`           |

  Converting never creates atoms. Elixir can't run an opaque function or
  definition. A native actor can pass one back; the host can't (see
  `Glebe.Runtime.call/4`). A binary that isn't UTF-8 converts only inside
  `Glebe.Bytes`.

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

  defp out({:sym, _, name}, _path) do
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
  defp out({:secret, secret}, _path), do: secret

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

  def from_elixir(term) when is_atom(term), do: Glebe.Ops.symbol(Atom.to_string(term))
  def from_elixir(%Symbol{name: name}), do: Glebe.Ops.symbol(name)
  def from_elixir(%Opaque{value: packed}), do: unpack(packed)
  def from_elixir(%Glebe.Ref{pid: pid, gates: gates}), do: {:ref, pid, gates}
  def from_elixir(%Glebe.Bytes{data: data}) when is_binary(data), do: {:bytes, data}
  def from_elixir(%Glebe.Secret{} = secret), do: {:secret, secret}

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

  @doc "Returns the default for the most values a message may hold."
  def max_message, do: 100_000

  @doc """
  Returns `value` packed for `unpack/1` to copy into another process's
  heap, as `{packed, count}`.

  `packed` is `{root, objects}`. `objects` is an Elixir tuple holding each
  list, map and box reachable from `value` once, as `{:list, items}`,
  `{:map, pairs}` in insertion order, or `{:box, value}`. A list that
  holds only numbers, symbols, booleans and nil is `{:items, tuple}` or
  `{:tree, root, count}` (see `Glebe.Heap.Tree`) instead, its elements as
  `Glebe.Heap` keeps them. In `root` and in
  `objects`, each `{:obj, id}` becomes `{:obj, i}`, with `i` the object's
  position in `objects`, so objects shared within the value, and cycles,
  stay shared. A string or bytes value that is a view of a larger binary
  is packed as a copy of its own bytes.

  `count` is the number of values walked, counting a tuple's elements each
  time the tuple is walked and an object's contents once. Raises
  `bad_value` once it passes `max`. Calls `charge` with the count in
  pieces of 1024 as the walk goes, and with the rest at the end, so a walk
  stops when it throws.
  """
  def pack(value, max, charge \\ fn _count -> :ok end) do
    state = %{
      charge: charge,
      max: max,
      count: 0,
      ids: %{},
      next: 0,
      queue: [],
      # While a collection pass runs, collect the code hashes copied, so
      # the pass keeps code that moves to an actor after it reported.
      code: if(Glebe.Collector.recording?(), do: [], else: nil)
    }

    {root, state} = walk(value, count(state, 1))
    {objects, state} = contents(state, [])
    if state.code, do: Glebe.Collector.note(state.code)
    charge.(rem(state.count, @charge_every))
    {{root, List.to_tuple(objects)}, state.count}
  end

  # Returns `value` packed. The caller has already counted `value` itself,
  # so a list, tuple or map counts its elements in one step rather than one
  # at a time.
  defp walk({:obj, id}, state) do
    case state.ids do
      %{^id => i} ->
        {{:obj, i}, state}

      ids ->
        i = state.next
        state = %{state | ids: Map.put(ids, id, i), next: i + 1, queue: [id | state.queue]}
        {{:obj, i}, state}
    end
  end

  defp walk({:tup, elements, size}, state) do
    state = count(state, tuple_size(elements))
    {items, state} = walk_all(Tuple.to_list(elements), state)
    {{:tup, List.to_tuple(items), size}, state}
  end

  defp walk({:fn, hash, index, captures}, state) do
    {captures, state} = walk(captures, state |> count(1) |> code(hash))
    {{:fn, hash, index, captures}, state}
  end

  defp walk({:def, hash, _} = value, state), do: {value, code(state, hash)}
  defp walk(value, state) when is_binary(value), do: {own(value), state}
  defp walk({:bytes, data}, state), do: {{:bytes, own(data)}, state}
  defp walk(value, state), do: {value, state}

  defp walk_all([value | values], state) do
    {value, state} = walk(value, state)
    {values, state} = walk_all(values, state)
    {[value | values], state}
  end

  defp walk_all([], state), do: {[], state}

  # Returns the binary `s`, of a string or bytes, as a binary that holds
  # only its own bytes.
  defp own(s) do
    # A string cut from a larger one, by `String.split` or `JSON.decode`
    # say, is a view of the larger one's bytes. A process's memory limit
    # counts the whole of those bytes once for each view the process is
    # sent, so a message of 600 lines cut from one megabyte counted as 600
    # megabytes. Copy the view's bytes instead. A string is copied at most
    # once this way, since the copy is no longer a view.
    #
    # Views an actor keeps in its own fields stay views. The process that
    # made them counts the larger binary once, however many views it
    # holds, so the limit sees memory that is really held. Copying a view
    # as a field takes it would need a check on every write to a field,
    # list or map, and a walk of each value stored.
    if :binary.referenced_byte_size(s) > byte_size(s), do: :binary.copy(s), else: s
  end

  defp code(%{code: nil} = state, _hash), do: state
  defp code(%{code: code} = state, hash), do: %{state | code: [hash | code]}

  # Walks the contents of the objects found but not yet walked, which can
  # find more, and returns every object's entry in order of position.
  defp contents(%{queue: []} = state, entries), do: {:lists.reverse(entries), state}

  defp contents(%{queue: queue} = state, entries) do
    # Every object in `queue` has a lower position than any object found
    # while walking them, so walking them oldest first keeps `entries` in
    # order of position.
    {entries, state} =
      List.foldr(queue, {entries, %{state | queue: []}}, fn id, {entries, state} ->
        {entry, state} = object(id, state)
        {[entry | entries], state}
      end)

    contents(state, entries)
  end

  defp object(id, state) do
    case Heap.kind(id) do
      :list ->
        # A list of numbers, symbols, booleans and nil goes as the heap
        # keeps it. Turning it into an Elixir list here and back into a
        # tuple or a tree in `unpack/1` would build the same elements
        # twice more. It counts and charges as its elements one by one
        # would.
        case Heap.list_stored(id) do
          {stored, n} ->
            {stored, count(state, n)}

          nil ->
            items = Heap.list_items(id)
            {items, state} = walk_all(items, count(state, length(items)))
            {{:list, items}, state}
        end

      :map ->
        pairs = Heap.map_entries(id)
        {pairs, state} = walk_pairs(pairs, count(state, 2 * length(pairs)))
        {{:map, pairs}, state}

      :box ->
        {value, state} = walk(Heap.box_get(id), count(state, 1))
        {{:box, value}, state}
    end
  end

  defp walk_pairs([{k, v} | pairs], state) do
    {k, state} = walk(k, state)
    {v, state} = walk(v, state)
    {pairs, state} = walk_pairs(pairs, state)
    {[{k, v} | pairs], state}
  end

  defp walk_pairs([], state), do: {[], state}

  # Adds `n` to the count of values walked.
  defp count(%{count: old, max: max} = state, n) do
    count = old + n

    # Charge for each piece of 1024 that this step completes, up to `max`,
    # before refusing a count past `max`, as counting one value at a time
    # would. Charge the pieces one by one, because a price rounds up once
    # per charge: one charge for several pieces would cost less fuel.
    pieces = div(min(count, max), @charge_every) - div(old, @charge_every)
    if pieces > 0, do: Enum.each(1..pieces, fn _ -> state.charge.(@charge_every) end)

    if count > max do
      raise_error(:bad_value, "a message holds at most #{max} values")
    end

    %{state | count: count}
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

  defp fill([stored | rest], id, base) when elem(stored, 0) in [:items, :tree] do
    Heap.fill_stored(id, stored)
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
