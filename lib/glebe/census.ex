defmodule Glebe.Census do
  @moduledoc """
  Counts the live actors in each actor's subtree, against a limit.

  A counter is an `:atomics` array of three elements: the count, the
  limit, which the subtree's control capability can change, and the
  number of actors it has refused. Each actor
  holds the counters of the subtrees it belongs to, from its own up to
  its root's. `enter/1` adds an actor to each before it starts,
  and the census process, one per node, removes it when the actor ends,
  however it ends, by monitoring it.

  The census process also owns the table of the definitions actors run
  (see `Glebe.Describe`), and removes an actor's entry when it ends.
  """

  use GenServer

  import Glebe.Error, only: [raise_error: 2]

  @doc false
  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Returns a new counter for a subtree of at most `limit` actors."
  def new_counter(limit) do
    counter = :atomics.new(3, signed: true)
    :atomics.put(counter, 2, limit)
    counter
  end

  @doc "Returns the limit of `counter`."
  def limit(counter), do: :atomics.get(counter, 2)

  @doc """
  Sets the limit of `counter` to `limit`. A limit below the count stops
  new actors from entering, and ends none.
  """
  def set_limit(counter, limit), do: :atomics.put(counter, 2, limit)

  @doc """
  Counts one more actor in each of `counters`. Raises `limits`, counting
  nothing, when that would put any counter past its limit.
  """
  def enter(counters) do
    Enum.reduce(counters, [], fn counter, done ->
      limit = limit(counter)

      if :atomics.add_get(counter, 1, 1) > limit do
        :atomics.sub(counter, 1, 1)
        :atomics.add(counter, 3, 1)
        Enum.each(done, &:atomics.sub(&1, 1, 1))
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
  def count(counter), do: :atomics.get(counter, 1)

  @doc "Returns the number of actors `counter` has refused for its limit."
  def refused(counter), do: :atomics.get(counter, 3)

  @impl true
  def init(nil) do
    Glebe.Describe.new_table()
    {:ok, %{}}
  end

  @impl true
  def handle_cast({:watch, pid, counters}, watched) do
    {:noreply, Map.put(watched, Process.monitor(pid), counters)}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, pid, _reason}, watched) do
    Glebe.Describe.forget(pid)
    {counters, watched} = Map.pop(watched, ref, [])
    Enum.each(counters, &:atomics.sub(&1, 1, 1))
    {:noreply, watched}
  end
end
