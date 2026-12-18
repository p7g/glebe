defmodule Glebe.Census do
  @moduledoc """
  Counts the live actors in each subtree that has a limit on them.

  A counter is an `:atomics` array of one element, paired with its limit.
  Each actor holds the counters of the subtrees it belongs to, from its
  own up to its root's. `enter/1` adds an actor to each before it starts,
  and the census process, one per node, removes it when the actor ends,
  however it ends, by monitoring it.
  """

  use GenServer

  import Glebe.Error, only: [raise_error: 2]

  @doc false
  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Returns a new counter for a subtree of at most `limit` actors."
  def new_counter(limit), do: {:atomics.new(1, signed: true), limit}

  @doc """
  Counts one more actor in each of `counters`. Raises `limits`, counting
  nothing, when that would put any counter past its limit.
  """
  def enter(counters) do
    Enum.reduce(counters, [], fn {ref, limit} = counter, done ->
      if :atomics.add_get(ref, 1, 1) > limit do
        :atomics.sub(ref, 1, 1)
        Enum.each(done, fn {ref, _} -> :atomics.sub(ref, 1, 1) end)
        raise_error(:limits, "the actor tree already holds its limit of #{limit} live actors")
      end

      [counter | done]
    end)

    :ok
  end

  @doc """
  Counts one fewer actor in each of `counters` once `pid` ends. Call it
  right after `enter/1` and starting `pid`.
  """
  def watch(pid, counters), do: GenServer.cast(__MODULE__, {:watch, pid, counters})

  @doc "Returns the number of live actors `counter` counts."
  def count({ref, _limit}), do: :atomics.get(ref, 1)

  @impl true
  def init(nil), do: {:ok, %{}}

  @impl true
  def handle_cast({:watch, pid, counters}, watched) do
    {:noreply, Map.put(watched, Process.monitor(pid), counters)}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, watched) do
    {counters, watched} = Map.pop(watched, ref, [])
    Enum.each(counters, fn {ref, _} -> :atomics.sub(ref, 1, 1) end)
    {:noreply, watched}
  end
end
