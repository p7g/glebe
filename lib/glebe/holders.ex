defmodule Glebe.Holders do
  @moduledoc """
  Tracks which actors hold references to an actor, so that the actor ends
  once none does. Runs in the actor's own process, with its state in the
  process dictionary.

  Each actor keeps two tables:

    * `held`: for each actor whose reference it received, the number of
      copies received since it last released them.
    * `holders`: for each actor holding its reference, a signed count of
      copies, and a monitor on that holder.

  Before a value leaves for a receiver, the sender sends
  `{:glebe_hold, receiver, 1}` to the actor each reference in it names
  (`hold/2`). The receiver counts those actors in `held` when the value
  arrives (`received/1`). After a collection, the actor sends
  `{:glebe_release, self, n}` for each actor in `held` that its fields no
  longer reach (`release/1`). A holder's count that returns to 0, or a
  holder that ends, removes the holder; when no holders are left, the
  actor ends.

  A message the actor sent itself counts as a copy held by `:self` until
  the actor has handled it, so an actor that keeps sending itself messages
  keeps running.

  References to the actor itself don't count. Elixir is the holder `:host`,
  which never releases. References that come in from Elixir aren't
  counted, since Elixir got them from an actor and so holds them forever.
  """

  @held :glebe_held
  @holders :glebe_holders

  @doc """
  Starts the tables of the running actor, with `holder`, a pid or `:host`,
  holding one copy of its reference.
  """
  def init(holder) do
    :erlang.put(@held, %{})
    :erlang.put(@holders, %{})
    change(holder, 1)
    :ok
  end

  @doc """
  Sends a hold for `receiver`, a pid or `:host`, to each actor in `pids`,
  before a value with references to them leaves for `receiver`.
  """
  def hold(receiver, pids) do
    me = self()

    for pid <- pids, pid != receiver do
      # Change our own table directly. It doesn't need the message order
      # that holds to other actors rely on, since our own release can only
      # come later.
      if pid == me, do: change(receiver, 1), else: send(pid, {:glebe_hold, receiver, 1})
    end

    :ok
  end

  @doc "Counts a copy of each reference in `pids` that arrived in a value."
  def received(pids) do
    me = self()

    held =
      Enum.reduce(pids, :erlang.get(@held), fn
        ^me, held -> held
        pid, held -> Map.update(held, pid, 1, &(&1 + 1))
      end)

    :erlang.put(@held, held)
    :ok
  end

  @doc "Returns whether the actor holds copies it may release."
  def holding?, do: map_size(:erlang.get(@held)) > 0

  @doc """
  Releases every actor in `held` that isn't a key of `reached`, the map of
  pids a collection returned.
  """
  def release(reached) do
    {kept, dropped} = :erlang.get(@held) |> Map.split_with(fn {pid, _} -> is_map_key(reached, pid) end)
    for {pid, n} <- dropped, do: send(pid, {:glebe_release, self(), n})
    :erlang.put(@held, kept)
    :ok
  end

  @doc """
  Adds `n`, which may be negative, to the count of `holder`. Returns
  whether any holder is left.
  """
  def change(holder, n) do
    holders = :erlang.get(@holders)

    holders =
      case Map.fetch(holders, holder) do
        :error ->
          Map.put(holders, holder, {n, is_pid(holder) && Process.monitor(holder)})

        {:ok, {count, monitor}} when count + n == 0 ->
          if monitor, do: Process.demonitor(monitor, [:flush])
          Map.delete(holders, holder)

        {:ok, {count, monitor}} ->
          Map.put(holders, holder, {count + n, monitor})
      end

    :erlang.put(@holders, holders)
    map_size(holders) > 0
  end

  @doc """
  Handles the down signal of `monitor` for `pid`. Returns `:other` when it
  isn't a holder's, or whether any holder is left.
  """
  def down(pid, monitor) do
    holders = :erlang.get(@holders)

    case holders do
      %{^pid => {_, ^monitor}} ->
        holders = Map.delete(holders, pid)
        :erlang.put(@holders, holders)
        map_size(holders) > 0

      _ ->
        :other
    end
  end

  @doc "Counts a message the running actor sent itself, as held by `:self`."
  def sent_self do
    change(:self, 1)
    :ok
  end

  @doc """
  Stops counting a message the actor sent itself, once handled. Returns
  whether any holder is left.
  """
  def handled_self, do: change(:self, -1)

  @doc "Returns the held table, for tests."
  def held, do: :erlang.get(@held)

  @doc "Returns the holders table, for tests."
  def holders, do: :erlang.get(@holders)
end
