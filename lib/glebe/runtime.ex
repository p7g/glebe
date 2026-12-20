defmodule Glebe.Runtime do
  @moduledoc """
  Runs Glebe code for an Elixir host.

  A runtime holds a registry, which maps each loaded module's path to one
  version (see `Glebe.Code.load/3`), the default limits of its root
  actors, and the root actors themselves. It owns every root actor,
  so stopping the runtime ends every actor in it. Runtimes on one node
  share nothing: an actor in one can reach an actor in another only
  through a reference the host passes between them.

      {:ok, rt} = Glebe.Runtime.start_link(limits: [fuel: 100_000])
      {:ok, _versions} = Glebe.Code.load(rt, %{"app" => source})
      {:ok, app, app_control} = Glebe.Runtime.spawn_root(rt, "app.App")
      {:ok, nil} = Glebe.Runtime.call(rt, app, {:initialize, "ready"})

  Messages and replies cross between Elixir and Glebe as
  `Glebe.Value` converts them. References arrive in Elixir as
  `Glebe.Ref` structs.

  ## Errors

  The runtime passes each error that no guest code receives to its
  `on_error` function, as an event: the map `Glebe.Actor` describes, with
  one more key, `:dropped`, the number of events dropped just before
  this one (see below). Actors send events to a dispatcher process that
  calls `on_error` with one event at a time, in the order they arrived,
  so an actor never waits for the hook. An exception in `on_error` is
  logged, and the dispatcher goes on with the next event.

  When more than 10,000 events wait for a slow `on_error`, the
  dispatcher drops the oldest until 10,000 wait, and counts them in the
  next event it delivers.

  ## Budgets

  A runtime started with the option `:budget` meters every actor in it
  together. It ends when it uses more fuel, memory or time than its
  budget allows, and refuses actors past its budget:

    * `:fuel` - the fuel all turns may use together. Checked after each
      turn, so the runtime can go over by what the turns running at
      that moment use.
    * `:memory` - the bytes all actors may hold together, counting the
      large binaries each refers to. Checked every 50 milliseconds.
      Each actor's own `:memory` limit stays in force between checks.
    * `:actors` - the most live actors at once. A `spawn` past it raises
      `limits` in the spawner, and the runtime goes on. A budget lowered
      below the live count ends no actor.
    * `:time` - the milliseconds the runtime may run, from its start.

  Each is a positive integer, or nil for no limit. The default limits
  of root actors are lowered to fit the budget: a turn's fuel to at most
  the budget's fuel, an actor's memory to at most the budget's memory.

  A runtime that goes over its fuel, memory or time stops with the
  reason `{:shutdown, {:budget, key}}`, with `key` the limit it passed. Start
  it with `start/1` rather than `start_link/1`, or trap exits, since
  that reason ends a linked process. `usage/1` reads what the runtime
  has used so far, and `set_budget/2` changes the budget.

  ## Ending

  A runtime ends every guest actor in it when it stops, however it
  stops: by `stop/1`, by going over its budget, or because its `:owner`
  ended. Each actor ends at once, even in the middle of a turn, and
  calls waiting on it fail with `stopped`. Native actors in the runtime
  end as they see it end.

  When it has an `:owner`, the runtime sends it
  `{:glebe_runtime_ended, pid, reason, usage}` just before it ends, with
  `pid` the runtime, `reason` its exit reason and `usage` what
  `usage/1` would have returned.
  """

  use GenServer

  import Bitwise, only: [<<<: 2]
  require Logger
  alias Glebe.{Actor, Census, Ref}

  @backlog 10_000

  @limit_keys [:fuel, :memory, :cpu, :watchdog, :actors, :message]
  @budget_keys [:fuel, :memory, :actors, :time]

  # How often a runtime with a memory budget checks it.
  @sample_ms 50

  # The census limit of a runtime with no actors budget. Every root
  # actor's tree counts against the runtime's census counter, which
  # refuses spawns past the budget.
  @unlimited 1 <<< 60

  @doc """
  Starts a runtime linked to the calling process, and returns
  `{:ok, pid}`.

  Options:

    * `:name` - a name to register the runtime under.
    * `:limits` - the default limits of each root actor, a keyword list
      or map with any of `:fuel`, `:memory`, `:cpu`, `:watchdog`,
      `:actors` and `:message`, each a positive integer. See
      `Glebe.Actor` for what each one limits. Keys left out take the
      library's defaults.
    * `:on_error` - a function of one argument that receives each error
      event (see Errors). It runs in the dispatcher process. Default:
      `Glebe.Actor.log_event/1`, which logs a warning.
    * `:turns` - a pid or a function of one argument that receives a
      report of each turn every actor in the runtime runs: the actor,
      its handler, the fuel used and the time taken. See `Glebe.Actor`
      for the report and for where the function runs. Default: none.
    * `:budget` - limits on all the runtime's actors together, a keyword
      list or map with any of `:fuel`, `:memory`, `:actors` and `:time`
      (see Budgets). With a budget, even an empty one, `usage/1` counts
      fuel and turns. Default: none.
    * `:owner` - a pid. The runtime stops when it ends, and tells it when
      the runtime ends (see Ending). Default: none.

  Raises `ArgumentError` for a limit that isn't one of these keys with a
  positive integer value, for a budget that isn't one of its keys with
  a positive integer or nil, and for an `:on_error`, `:turns` or
  `:owner` of the wrong kind.
  """
  def start_link(opts \\ []), do: start_server(opts, &GenServer.start_link/3)

  @doc """
  Starts a runtime as `start_link/1` does, without linking it to the
  calling process.
  """
  def start(opts \\ []), do: start_server(opts, &GenServer.start/3)

  defp start_server(opts, start) do
    budget = budget!(Keyword.get(opts, :budget))
    limits = fit(Map.merge(Actor.defaults(), limits!(Keyword.get(opts, :limits, []))), budget)
    on_error = Keyword.get(opts, :on_error, &Actor.log_event/1)
    turns = Keyword.get(opts, :turns)
    owner = Keyword.get(opts, :owner)

    unless owner == nil or is_pid(owner) do
      raise ArgumentError, "owner must be a pid, not #{inspect(owner)}"
    end

    unless is_function(on_error, 1) do
      raise ArgumentError, "on_error must be a function of one argument, not #{inspect(on_error)}"
    end

    unless turns == nil or is_pid(turns) or is_function(turns, 1) do
      raise ArgumentError,
            "turns must be a pid or a function of one argument, not #{inspect(turns)}"
    end

    config = %{
      limits: limits,
      on_error: on_error,
      turns: turns,
      budget: budget,
      owner: owner,
      # Let tests fill the backlog with a few events.
      backlog: Keyword.get(opts, :backlog, @backlog)
    }

    start.(__MODULE__, config, Keyword.take(opts, [:name]))
  end

  @doc """
  Stops the runtime `rt`, and with it every actor in it (see Ending).
  Returns `:ok` once the runtime has stopped and every guest actor in it
  has been told to end.
  """
  def stop(rt), do: GenServer.stop(rt)

  @doc """
  Returns what the runtime `rt` has used, as a map:

    * `:fuel` and `:turns` - the fuel its turns used and the number of
      turns, or nil for a runtime started without a budget.
    * `:actors` - its live guest actors.
    * `:memory` - the bytes its guest actors hold.
    * `:time` - the milliseconds since it started.
    * `:budget` - its budget, a map with every budget key, or nil.
  """
  def usage(rt), do: GenServer.call(rt, :usage)

  @doc """
  Changes the budget of the runtime `rt`, started with one, key by key:
  `budget` takes the keys `:budget` in `start_link/1` takes, and keys
  left out keep their values. The time limit still counts from the
  runtime's start. A fuel, memory or time budget below what the
  runtime has used ends it.
  Returns `:ok`, or `{:error, :no_budget}` for a runtime started
  without a budget. Raises `ArgumentError` for an invalid budget.
  """
  def set_budget(rt, budget), do: GenServer.call(rt, {:set_budget, budget!(budget)})

  @doc """
  Starts a root actor from the definition `name`, written as the path of
  a loaded module, a dot, and the actor's name: `"app.App"`, or
  `"lib/tasks.TaskList"`. Runs no handler.

  Returns `{:ok, ref, control}`, with `ref` a reference to the actor and
  `control` its control capability (see `Glebe.Actor`), or
  `{:error, error}` with a `not_found` error map when no loaded module
  defines `name`.

  Takes the option `:limits`, as `start_link/1` takes it, to replace the
  runtime's default limits for this actor and its tree. A limit here can
  be higher than the default. Raises `ArgumentError` for an invalid
  limit.
  """
  def spawn_root(rt, name, opts \\ []) do
    limits = limits!(Keyword.get(opts, :limits, []))
    GenServer.call(rt, {:spawn_root, name, limits})
  end

  @doc """
  Sends `message` to `ref` and waits for the reply, with the semantics of
  a guest `call`. `message` is a tuple whose first element is an atom
  naming a handler, as in `{:initialize, store, clock}`.

  Returns `{:ok, value}` with the handler's result, or `{:error, error}`
  with an error map; `Glebe.Actor.call/4` lists the kinds. Takes the
  option `:timeout`, in milliseconds or `:infinity`, which the handler's
  own calls inherit as their deadline. Default 5,000.

  A function or definition in a reply arrives as `Glebe.Value.Opaque`,
  for display only: `message` can't hold one, and gets a `bad_value`
  error. The code it names may be collected once no actor refers to it
  (see `Glebe.Collector`). Keep a function in an actor to use it later.
  """
  def call(rt, %Ref{} = ref, message, opts \\ []) do
    _ = rt

    with :ok <- from_host(message),
         do: Actor.call(ref, message, Keyword.get(opts, :timeout, 5_000))
  end

  @doc """
  Sends `message` to `ref` without waiting, with the semantics of a guest
  `send` whose `on_error` is nil: an error the handler raises goes where
  the runtime's unhandled errors go. Returns `:ok`, or `{:error, error}`
  when `message` can't be sent, including a `bad_value` error when it
  holds a `Glebe.Value.Opaque`, as for `call/4`.
  """
  def send(rt, %Ref{} = ref, message) do
    _ = rt
    with :ok <- from_host(message), do: Actor.send_message(ref, message)
  end

  # Returns :ok, or a `bad_value` error when `term` holds a function or
  # definition. The host can't be searched for the code it refers to, so
  # it can't hand code back in.
  defp from_host(term) do
    if opaque?(term),
      do:
        {:error,
         %{
           "kind" => "bad_value",
           "message" => "a function or actor definition can't be passed in from Elixir"
         }},
      else: :ok
  end

  defp opaque?(%Glebe.Value.Opaque{}), do: true
  defp opaque?(term) when is_tuple(term), do: term |> Tuple.to_list() |> Enum.any?(&opaque?/1)
  defp opaque?([head | tail]), do: opaque?(head) or opaque?(tail)

  defp opaque?(%{} = term) when not is_struct(term),
    do: Enum.any?(term, fn {k, v} -> opaque?(k) or opaque?(v) end)

  defp opaque?(_term), do: false

  @doc false
  # Moves the registry's names to `versions`, a map from path to the hash
  # of a stored module. Only `Glebe.Code` calls it, from inside
  # `serialize/2`.
  def register(rt, versions), do: GenServer.call(rt, {:register, versions})

  @doc false
  # Runs `fun` in the runtime's loader process, after every load that
  # asked before it, and returns its result or raises what it raised.
  # Loads run one at a time, so each compiles against the registry the
  # last one left, and the registry stays consistent. They run outside
  # the runtime's own process, so a long load doesn't hold up its calls.
  def serialize(rt, fun) do
    loader = GenServer.call(rt, :loader)
    monitor = Process.monitor(loader)
    send(loader, {:glebe_load, self(), monitor, fun})

    receive do
      {^monitor, result} ->
        Process.demonitor(monitor, [:flush])

        case result do
          {:ok, value} -> value
          {:raise, kind, reason, stack} -> :erlang.raise(kind, reason, stack)
        end

      {:DOWN, ^monitor, :process, _, reason} ->
        exit({reason, {__MODULE__, :serialize, [rt, fun]}})
    end
  end

  @doc false
  # Returns the registry, a map from path to version hash.
  def registry(rt), do: GenServer.call(rt, :registry)

  @doc """
  Upgrades the actor whose control capability is `control` to the version
  of its definition registered in `rt`, running its migrations with the
  guest map built from `params`. The upgrade waits in the actor's mailbox
  behind earlier messages. Returns `{:ok, nil}`, or `{:error, error}`
  with kind `upgrade_failed` when the actor keeps its version and fields.
  Takes the options `call/4` takes.
  """
  def upgrade(rt, %Ref{} = control, params, opts \\ []),
    do: call(rt, control, {:upgrade, params}, opts)

  @doc false
  # Returns what a native actor in `rt` needs: the runtime's pid, its
  # error dispatcher, and the message limit.
  def native_config(rt), do: GenServer.call(rt, :native_config)

  @doc false
  # Returns the runtime's default limits, for tests.
  def limits(rt), do: GenServer.call(rt, :limits)

  defp budget!(nil), do: nil

  defp budget!(budget) do
    Map.new(budget, fn
      {key, n} when key in @budget_keys and (n == nil or (is_integer(n) and n > 0)) ->
        {key, n}

      {key, n} ->
        raise ArgumentError,
              "a budget takes one of #{inspect(@budget_keys)} and a positive integer or nil, " <>
                "not #{inspect(key)} with #{inspect(n)}"
    end)
  end

  # Returns the default `limits` of root actors lowered to fit `budget`.
  defp fit(limits, nil), do: limits

  defp fit(limits, budget) do
    fuel = min(limits.fuel, budget[:fuel] || limits.fuel)
    cpu = if fuel < limits.fuel, do: Actor.cpu_for(fuel), else: limits.cpu
    memory = min(limits.memory, budget[:memory] || limits.memory)
    %{limits | fuel: fuel, cpu: cpu, memory: memory}
  end

  defp limits!(limits) do
    Map.new(limits, fn
      {key, n} when key in @limit_keys and is_integer(n) and n > 0 ->
        {key, n}

      {key, n} ->
        raise ArgumentError,
              "a limit takes one of #{inspect(@limit_keys)} and a positive integer, " <>
                "not #{inspect(key)} with #{inspect(n)}"
    end)
  end

  # ---------------------------------------------------------------------
  # Server

  @impl true
  def init(config) do
    runtime = self()
    {on_error, config} = Map.pop!(config, :on_error)
    {backlog, config} = Map.pop!(config, :backlog)

    # Link the dispatcher, so a crash of either ends both, and have it
    # monitor the runtime, since a normal exit doesn't end a linked
    # process.
    errors =
      spawn_link(fn ->
        ref = Process.monitor(runtime)
        dispatch(on_error, backlog, ref, 0)
      end)

    loader =
      spawn_link(fn ->
        ref = Process.monitor(runtime)
        load_loop(ref)
      end)

    {owner, config} = Map.pop!(config, :owner)
    {budget, config} = Map.pop!(config, :budget)

    state =
      Map.merge(config, %{
        registry: %{},
        errors: errors,
        loader: loader,
        # Every guest actor in the runtime, so that stopping it can end
        # them all at once. Rows of ended actors stay until a check of
        # the budget drops them.
        members: :ets.new(:glebe_members, [:set, :public, write_concurrency: true]),
        census: Census.new_counter((budget && budget[:actors]) || @unlimited),
        owner: owner && {owner, Process.monitor(owner)},
        started: now(),
        budget: nil,
        meter: nil,
        timer: nil,
        sampling: false
      })

    state = if budget, do: metered(state, budget), else: state
    {:ok, state}
  end

  # Returns `state` with a budget and a meter of fuel and turns. Each
  # actor adds its turns to the meter, an `:atomics` array of the fuel
  # used, the turns run and the fuel limit (0 for none), in its own
  # process, so metering costs the runtime no messages.
  defp metered(state, budget) do
    meter = :atomics.new(3, signed: false)
    runtime = self()
    host = state.turns

    turns = fn report ->
      fuel = :atomics.add_get(meter, 1, report.fuel)
      :atomics.add(meter, 2, 1)
      limit = :atomics.get(meter, 3)
      if limit > 0 and fuel > limit, do: send(runtime, {:glebe_budget, :fuel})
      forward_turn(host, report)
    end

    state = %{state | meter: meter, turns: turns, budget: Map.new(@budget_keys, &{&1, nil})}
    apply_budget(state, budget)
  end

  defp forward_turn(nil, _report), do: :ok
  defp forward_turn(pid, report) when is_pid(pid), do: send(pid, {:glebe_turn, report})
  defp forward_turn(fun, report), do: fun.(report)

  # Returns `state` with its budget changed by `changes`, its timer and
  # checks set to match.
  defp apply_budget(state, changes) do
    budget = Map.merge(state.budget, changes)
    :atomics.put(state.meter, 3, budget.fuel || 0)
    Census.set_limit(state.census, budget.actors || @unlimited)
    if state.timer, do: Process.cancel_timer(state.timer)

    timer =
      budget.time &&
        Process.send_after(self(), {:glebe_budget, :time}, max(budget.time - elapsed(state), 0))

    state = %{state | budget: budget, timer: timer}
    sampling = budget.memory != nil
    if sampling and not state.sampling, do: send(self(), :glebe_sample)
    %{state | sampling: sampling}
  end

  @impl true
  def handle_call({:register, versions}, _from, state) do
    # Pin the new versions to this runtime, and unpin the ones they
    # replace, so a version no actor runs can be collected.
    Enum.each(versions, fn {path, hash} ->
      case state.registry[path] do
        ^hash ->
          :ok

        old ->
          Glebe.Collector.pin(hash, self())
          if old, do: Glebe.Collector.unpin(old, self())
      end
    end)

    {:reply, :ok, %{state | registry: Map.merge(state.registry, versions)}}
  end

  def handle_call(:registry, _from, state), do: {:reply, state.registry, state}
  def handle_call(:loader, _from, state), do: {:reply, state.loader, state}

  def handle_call(:limits, _from, state), do: {:reply, state.limits, state}

  def handle_call(:usage, _from, state), do: {:reply, usage_of(state), state}

  def handle_call({:set_budget, _changes}, _from, %{budget: nil} = state),
    do: {:reply, {:error, :no_budget}, state}

  def handle_call({:set_budget, changes}, _from, state) do
    state = apply_budget(state, changes)

    case over(state) do
      nil -> {:reply, :ok, state}
      key -> {:stop, {:shutdown, {:budget, key}}, :ok, state}
    end
  end

  def handle_call(:native_config, _from, state) do
    {:reply, %{runtime: self(), errors: state.errors, message: state.limits.message}, state}
  end

  def handle_call({:spawn_root, name, limits}, _from, state) do
    case definition(state.registry, name) do
      {:ok, module, actor} ->
        # Replace the defaults key by key. Unless the host set a CPU limit,
        # `Glebe.Actor.start/4` derives one from the fuel limit.
        limits = Map.merge(state.limits, limits)
        control = make_ref()

        try do
          {:ok, pid} =
            Actor.start(module, actor, limits,
              errors: state.errors,
              turns: state.turns,
              owner: self(),
              control: control,
              runtime: self(),
              counters: [state.census],
              members: state.members
            )

          {:reply, {:ok, %Ref{pid: pid, gates: []}, %Ref{pid: pid, gates: [{:control, control}]}},
           state}
        catch
          {:glebe_error, kind, message} ->
            {:reply, {:error, %{"kind" => Atom.to_string(kind), "message" => message}}, state}
        end

      {:error, message} ->
        {:reply, {:error, %{"kind" => "not_found", "message" => message}}, state}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, %{owner: {_, ref}} = state),
    do: {:stop, :shutdown, state}

  def handle_info({:glebe_budget, :fuel}, state) do
    if over(state) == :fuel,
      do: {:stop, {:shutdown, {:budget, :fuel}}, state},
      else: {:noreply, state}
  end

  def handle_info({:glebe_budget, :time}, state) do
    if state.budget.time && elapsed(state) >= state.budget.time,
      do: {:stop, {:shutdown, {:budget, :time}}, state},
      else: {:noreply, state}
  end

  def handle_info(:glebe_sample, %{sampling: false} = state), do: {:noreply, state}

  def handle_info(:glebe_sample, state) do
    case over(state) do
      nil ->
        Process.send_after(self(), :glebe_sample, @sample_ms)
        {:noreply, state}

      key ->
        {:stop, {:shutdown, {:budget, key}}, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(reason, state) do
    usage = usage_of(state)
    end_members(state.members)

    case state.owner do
      {pid, _} -> send(pid, {:glebe_runtime_ended, self(), reason, usage})
      nil -> :ok
    end
  end

  # Ends every guest actor in `members` at once. Callers waiting on one
  # get `stopped` (see `Glebe.Actor.down_error/1`).
  defp end_members(members) do
    :ets.foldl(
      fn {pid}, :ok ->
        Process.exit(pid, {:shutdown, :runtime_ended})
        :ok
      end,
      :ok,
      members
    )
  end

  # Returns the first budget key the runtime has gone over, or nil.
  defp over(%{budget: nil}), do: nil

  defp over(%{budget: budget} = state) do
    cond do
      budget.fuel && :atomics.get(state.meter, 1) > budget.fuel -> :fuel
      budget.time && elapsed(state) >= budget.time -> :time
      budget.memory && memory(state.members) > budget.memory -> :memory
      true -> nil
    end
  end

  defp usage_of(state) do
    %{
      fuel: state.meter && :atomics.get(state.meter, 1),
      turns: state.meter && :atomics.get(state.meter, 2),
      actors: Census.count(state.census),
      memory: memory(state.members),
      time: elapsed(state),
      budget: state.budget
    }
  end

  # Returns the bytes the live actors in `members` hold, and drops the
  # rows of those that have ended. Count the large binaries each refers
  # to, as each actor's own memory limit does, so a shared binary counts
  # once per actor that holds it.
  defp memory(members) do
    :ets.foldl(
      fn {pid} = row, total ->
        case Process.info(pid, [:memory, :binary]) do
          [memory: bytes, binary: binaries] ->
            total + bytes + Enum.sum_by(binaries, &elem(&1, 1))

          nil ->
            :ets.delete_object(members, row)
            total
        end
      end,
      0,
      members
    )
  end

  defp elapsed(state), do: now() - state.started

  defp now, do: System.monotonic_time(:millisecond)

  # Calls `on_error` with each event in order, dropping the oldest while
  # more than `backlog` wait. `dropped` counts events dropped since the
  # last one delivered. Delivers the events that arrived before the
  # runtime ended, then returns.
  defp dispatch(on_error, backlog, ref, dropped) do
    receive do
      {:glebe_event, event} ->
        {:message_queue_len, waiting} = Process.info(self(), :message_queue_len)

        if waiting > backlog do
          dispatch(on_error, backlog, ref, dropped + 1)
        else
          deliver(on_error, Map.put(event, :dropped, dropped))
          dispatch(on_error, backlog, ref, 0)
        end

      {:DOWN, ^ref, :process, _, _} ->
        :ok
    end
  end

  defp deliver(on_error, event) do
    on_error.(event)
  catch
    kind, reason ->
      Logger.error(
        "Glebe: on_error failed on an event, so it was lost:\n" <>
          Exception.format(kind, reason, __STACKTRACE__)
      )
  end

  # Runs each load sent to the loader, one at a time, until the runtime
  # ends. The loader is linked to the runtime, so a crash of either ends
  # both, and monitors it, since a normal exit doesn't end a linked
  # process.
  defp load_loop(runtime) do
    receive do
      {:glebe_load, from, ref, fun} ->
        result =
          try do
            {:ok, fun.()}
          catch
            kind, reason -> {:raise, kind, reason, __STACKTRACE__}
          end

        send(from, {ref, result})
        load_loop(runtime)

      {:DOWN, ^runtime, :process, _, _} ->
        :ok
    end
  end

  # Returns `{:ok, module, actor}` for the definition `name`, or
  # `{:error, message}`.
  defp definition(registry, name) when is_binary(name) do
    with [_, path, actor] <- Regex.run(~r/^(.+)\.([^.]+)$/, name),
         {:ok, hash} <- Map.fetch(registry, path),
         module = Glebe.Code.fetch(hash),
         true <- Map.has_key?(module.actors, actor) do
      {:ok, module, actor}
    else
      nil -> {:error, "#{inspect(name)} isn't a module path, a dot and an actor name"}
      :error -> {:error, "no module is loaded at the path in #{inspect(name)}"}
      false -> {:error, "no actor #{inspect(name)} is loaded"}
    end
  end

  defp definition(_modules, name),
    do: {:error, "a definition's name is a string, not #{inspect(name)}"}
end
