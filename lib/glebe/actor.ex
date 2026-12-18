defmodule Glebe.Actor do
  @moduledoc """
  Runs one Glebe actor in its own process.

  Each message is a turn. A turn that returns makes its heap and fields
  the actor's state. A turn that fails leaves the state as it was before
  the turn, and the message is consumed. Between turns the actor drops
  heap objects its fields no longer reach, when enough was allocated to
  make tracing worth it (see `Glebe.Heap.collect?/1`).

  Limits, in the map or keyword list `start/3` takes:

    * `:fuel` - the fuel budget of each turn. Default 1,000,000.
    * `:memory` - the most bytes the process may hold. Past it the actor
      ends, its caller gets `memory`, and later calls get `stopped`.
      Default 256 MB.
    * `:cpu` - the most reductions one turn may use; past it the turn
      fails with `cpu`. Default 1,000 per unit of fuel.
    * `:watchdog` - the most milliseconds one turn may run. Past it the
      actor ends, its caller gets `cpu`, and later calls get `stopped`.
      Default 30,000.

  This is the stage 2 entry point for Elixir. The host API replaces it.
  """

  use GenServer

  alias Glebe.{Code, Heap, Turn, Value, Watchdog}

  @defaults %{fuel: 1_000_000, memory: 256 * 1024 * 1024, cpu: nil, watchdog: 30_000}
  @cpu_per_fuel 1_000

  @doc """
  Starts an actor from the definition `name` in the loaded `module`, with
  its fields at their declared values. Runs no handler. Returns
  `{:ok, pid}`.
  """
  def start(%Code.Module{} = module, name, limits \\ %{}) do
    limits = Map.merge(@defaults, Map.new(limits))
    limits = %{limits | cpu: limits.cpu || limits.fuel * @cpu_per_fuel}

    max_heap = %{
      size: div(limits.memory, :erlang.system_info(:wordsize)),
      kill: true,
      error_logger: false,
      include_shared_binaries: true
    }

    GenServer.start(__MODULE__, {module.hash, name, limits}, spawn_opt: [max_heap_size: max_heap])
  end

  @doc """
  Sends `message`, a tuple whose first element is an atom or
  `Glebe.Value.Symbol` naming a handler, and waits up to `timeout`
  milliseconds for the reply.

  Returns `{:ok, value}` with the handler's result, or `{:error, error}`
  where `error` is a map with `"kind"` and `"message"`. Besides the errors
  a turn raises, the kinds are `no_handler` when no handler has that name
  and number of arguments, `type` when `message` isn't such a tuple, and
  `cpu`, `memory`, `stopped` or `timeout` when the actor ended or didn't
  answer in time.
  """
  def call(pid, message, timeout \\ :infinity) do
    GenServer.call(pid, {:call, message}, timeout)
  catch
    :exit, {reason, _} -> {:error, ended(reason)}
  end

  @doc "Returns the fuel the actor's last turn used."
  def last_fuel(pid), do: GenServer.call(pid, :last_fuel)

  @doc "Stops the actor."
  def stop(pid), do: GenServer.stop(pid)

  defp ended(:cpu), do: error("cpu", "the turn ran too long, so the actor was stopped")
  defp ended(:killed), do: error("memory", "the actor exceeded its memory limit")
  defp ended(:timeout), do: error("timeout", "the actor didn't answer in time")
  defp ended(reason) when reason in [:noproc, :normal, :shutdown], do: stopped()
  defp ended({:shutdown, _}), do: stopped()
  defp ended({:nodedown, _}), do: error("disconnected", "the actor's node can't be reached")
  defp ended(_reason), do: error("internal", "the actor failed")

  defp stopped, do: error("stopped", "the actor no longer exists")

  defp error(kind, message), do: %{"kind" => kind, "message" => message}

  # ---------------------------------------------------------------------
  # Process

  @impl true
  def init({hash, name, limits}) do
    definition = Map.fetch!(Code.fetch(hash).actors, name)
    empty = List.to_tuple(Enum.map(definition.fields, fn _ -> nil end))

    # Field initial values are constant expressions, so their entries
    # only build values. Run them to give this actor its own lists and
    # maps.
    init = fn ->
      definition.fields
      |> Enum.with_index()
      |> Enum.each(fn {entry, i} -> Turn.set_field(i, Code.call(hash, entry, [])) end)
    end

    {:ok, :ok, heap, fields, _} = Turn.run(Heap.new(), empty, limits.fuel, init)

    {:ok,
     %{
       hash: hash,
       name: name,
       definition: definition,
       limits: limits,
       heap: heap,
       fields: fields,
       last_fuel: 0,
       turns: 0,
       watched: Watchdog.new_cell()
     }}
  end

  @impl true
  def handle_call({:call, message}, _from, state) do
    case handler(message, state) do
      {:ok, index, args} ->
        {reply, state} = turn(index, args, state)
        {:reply, reply, state}

      {:error, error} ->
        {:reply, {:error, error}, state}
    end
  end

  def handle_call(:last_fuel, _from, state), do: {:reply, state.last_fuel, state}

  # Returns the entry index of the handler `message` names, and its
  # arguments.
  defp handler(message, state) when is_tuple(message) and tuple_size(message) > 0 do
    [tag | args] = Tuple.to_list(message)

    with {:ok, name} <- handler_name(tag) do
      index = Map.get(state.definition.handlers, name)
      arity = index && elem(Code.fetch(state.hash).entries, index).arity

      cond do
        index == nil ->
          {:error, error("no_handler", "#{state.name} has no handler #{name}")}

        arity != length(args) ->
          {:error,
           error(
             "no_handler",
             "#{state.name}'s handler #{name} takes #{arity} arguments, not #{length(args)}"
           )}

        true ->
          {:ok, index, args}
      end
    end
  end

  defp handler(_message, _state), do: not_a_message()

  defp handler_name(tag) when is_atom(tag) and tag not in [nil, true, false],
    do: {:ok, Atom.to_string(tag)}

  defp handler_name(%Value.Symbol{name: name}), do: {:ok, name}
  defp handler_name(_tag), do: not_a_message()

  defp not_a_message,
    do: {:error, error("type", "a message is a tuple whose first element is a symbol")}

  defp turn(index, args, state) do
    %{hash: hash, limits: limits} = state
    turns = state.turns + 1
    timer = Watchdog.watch(state.watched, turns, limits.watchdog)

    run = fn ->
      args = Enum.map(args, fn arg -> Turn.alloc(&Value.from_elixir(arg, &1)) end)
      value = Code.call(hash, index, args)
      Value.to_elixir(value, Turn.heap())
    end

    result =
      Turn.run(state.heap, state.fields, limits.fuel, run,
        cpu: limits.cpu,
        self: {:ref, self(), []}
      )

    Watchdog.release(state.watched, timer)
    state = %{state | turns: turns}

    case result do
      {:ok, value, heap, fields, fuel} ->
        heap = if Heap.collect?(heap), do: Heap.collect(heap, Tuple.to_list(fields)), else: heap
        {{:ok, value}, %{state | heap: heap, fields: fields, last_fuel: fuel}}

      {:error, error, fuel} ->
        {{:error, error}, %{state | last_fuel: fuel}}
    end
  end
end
