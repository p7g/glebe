defmodule Glebe.Watchdog do
  @moduledoc """
  Ends actors whose turn runs too long.

  An actor calls `watch/3` when a turn starts and `release/2` when it
  ends. If the turn is still running when its time is up, the watchdog
  sends the actor an exit signal with reason `:cpu`, which ends it.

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

  @impl true
  def init(nil), do: {:ok, nil}

  @impl true
  def handle_info({:timeout, _timer, {pid, cell, turn}}, state) do
    if :atomics.get(cell, 1) == turn, do: Process.exit(pid, :cpu)
    {:noreply, state}
  end
end
