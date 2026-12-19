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
  """

  use GenServer

  require Logger
  alias Glebe.{Actor, Ref}

  @backlog 10_000

  @limit_keys [:fuel, :memory, :cpu, :watchdog, :actors, :message]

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

  Raises `ArgumentError` for a limit that isn't one of these keys with a
  positive integer value, and for an `:on_error` or `:turns` of the
  wrong kind.
  """
  def start_link(opts \\ []) do
    limits = limits!(Keyword.get(opts, :limits, []))
    on_error = Keyword.get(opts, :on_error, &Actor.log_event/1)
    turns = Keyword.get(opts, :turns)

    unless is_function(on_error, 1) do
      raise ArgumentError, "on_error must be a function of one argument, not #{inspect(on_error)}"
    end

    unless turns == nil or is_pid(turns) or is_function(turns, 1) do
      raise ArgumentError,
            "turns must be a pid or a function of one argument, not #{inspect(turns)}"
    end

    config = %{
      limits: Map.merge(Actor.defaults(), limits),
      on_error: on_error,
      turns: turns,
      # Let tests fill the backlog with a few events.
      backlog: Keyword.get(opts, :backlog, @backlog)
    }

    case Keyword.fetch(opts, :name) do
      {:ok, name} -> GenServer.start_link(__MODULE__, config, name: name)
      :error -> GenServer.start_link(__MODULE__, config)
    end
  end

  @doc """
  Stops the runtime `rt`, and with it every actor in it. Returns `:ok`
  once the runtime has stopped. Its actors end as their owners end, so
  some may still be ending when it returns.
  """
  def stop(rt), do: GenServer.stop(rt)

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

    {:ok, Map.merge(config, %{registry: %{}, errors: errors, loader: loader})}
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

        {:ok, pid} =
          Actor.start(module, actor, limits,
            errors: state.errors,
            turns: state.turns,
            owner: self(),
            control: control,
            runtime: self()
          )

        {:reply, {:ok, %Ref{pid: pid, gates: []}, %Ref{pid: pid, gates: [{:control, control}]}},
         state}

      {:error, message} ->
        {:reply, {:error, %{"kind" => "not_found", "message" => message}}, state}
    end
  end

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
