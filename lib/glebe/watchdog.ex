defmodule Glebe.Watchdog do
  @moduledoc """
  Ends actors whose turn runs too long.

  An actor calls `start_turn/3` when a turn starts and `end_turn/0` when
  it ends. If the turn is still running when its time is up, the watchdog
  sends the actor an exit signal with reason `:cpu`, which ends it. Time
  between `pause/0` and `resume/0`, which a turn spends waiting for
  another actor, doesn't count.

  Watching costs a BIF timer and two atomic writes per turn. A timer
  that fires just as its turn ends finds the turn over and does nothing.
  The actor can still be ended in the moment between the watchdog seeing
  the turn running and the turn ending, which only happens to a turn that
  ran for the whole limit.
  """

  use GenServer

  @doc false
  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  Returns a new cell for an actor to record its running turn in. Each
  actor needs its own.
  """
  def new_cell, do: :atomics.new(1, signed: false)

  @doc """
  Starts watching turn number `turn`, which must be at least 1, of the
  calling process for `ms` milliseconds. Returns a timer for `release/2`.
  """
  def watch(cell, turn, ms) do
    :atomics.put(cell, 1, turn)
    :erlang.start_timer(ms, __MODULE__, {self(), cell, turn})
  end

  @doc "Stops watching the turn `timer` was started for."
  def release(cell, timer) do
    :atomics.put(cell, 1, 0)
    :erlang.cancel_timer(timer, async: true, info: false)
    :ok
  end

  # The calling process's watched turn: `{cell, turn, ms_left, started,
  # timer}`, with `started` and `timer` nil while paused.
  @watch :glebe_watch

  @doc """
  Starts watching turn number `turn`, which must be at least 1, of the
  calling process for `ms` milliseconds, with `cell` from `new_cell/0`.
  """
  def start_turn(cell, turn, ms) do
    Process.put(@watch, {cell, turn, ms, now(), watch(cell, turn, ms)})
    :ok
  end

  @doc "Stops watching the calling process's turn."
  def end_turn do
    case Process.delete(@watch) do
      {cell, _turn, _left, _started, timer} when timer != nil -> release(cell, timer)
      _ -> :ok
    end
  end

  @doc """
  Stops counting time for the calling process's turn until `resume/0`.
  Does nothing when no turn is watched.
  """
  def pause do
    case Process.get(@watch) do
      {cell, turn, left, started, timer} when timer != nil ->
        release(cell, timer)
        Process.put(@watch, {cell, turn, left - (now() - started), nil, nil})
        :ok

      _ ->
        :ok
    end
  end

  @doc "Counts time again for the turn `pause/0` paused, with the time it had left."
  def resume do
    case Process.get(@watch) do
      {cell, turn, left, nil, nil} ->
        Process.put(@watch, {cell, turn, left, now(), watch(cell, turn, max(left, 0))})
        :ok

      _ ->
        :ok
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  @impl true
  def init(nil), do: {:ok, nil}

  @impl true
  def handle_info({:timeout, _timer, {pid, cell, turn}}, state) do
    if :atomics.get(cell, 1) == turn, do: Process.exit(pid, :cpu)
    {:noreply, state}
  end
end
