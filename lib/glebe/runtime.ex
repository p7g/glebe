defmodule Glebe.Runtime do
  @moduledoc """
  Runs Glebe code for an Elixir host.

  A runtime holds the code loaded into it, the default limits of its
  root actors, and the root actors themselves. It owns every root actor,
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
  """

  use GenServer

  alias Glebe.{Actor, Ref}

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
    * `:errors` - a pid that receives the errors no guest code receives,
      as `{:glebe_unhandled, actor_pid, definition, error}`. Default:
      they are logged.

  Raises `ArgumentError` for a limit that isn't one of these keys with a
  positive integer value.
  """
  def start_link(opts \\ []) do
    limits = limits!(Keyword.get(opts, :limits, []))
    config = %{limits: Map.merge(Actor.defaults(), limits), errors: Keyword.get(opts, :errors)}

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
  """
  def call(rt, %Ref{} = ref, message, opts \\ []) do
    _ = rt
    Actor.call(ref, message, Keyword.get(opts, :timeout, 5_000))
  end

  @doc """
  Sends `message` to `ref` without waiting, with the semantics of a guest
  `send` whose `on_error` is nil: an error the handler raises goes where
  the runtime's unhandled errors go. Returns `:ok`, or `{:error, error}`
  when `message` can't be sent.
  """
  def send(rt, %Ref{} = ref, message) do
    _ = rt
    Actor.send_message(ref, message)
  end

  @doc false
  # Records `modules`, a map from path to `Glebe.Code.Module`, as loaded
  # into `rt`. Used by `Glebe.Code.load/2`.
  def loaded(rt, modules), do: GenServer.call(rt, {:loaded, modules})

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
  def init(config), do: {:ok, Map.put(config, :modules, %{})}

  @impl true
  def handle_call({:loaded, modules}, _from, state) do
    {:reply, :ok, %{state | modules: Map.merge(state.modules, modules)}}
  end

  def handle_call(:limits, _from, state), do: {:reply, state.limits, state}

  def handle_call({:spawn_root, name, limits}, _from, state) do
    case definition(state.modules, name) do
      {:ok, module, actor} ->
        # Replace the defaults key by key. Unless the host set a CPU limit,
        # `Glebe.Actor.start/4` derives one from the fuel limit.
        limits = Map.merge(state.limits, limits)
        control = make_ref()

        {:ok, pid} =
          Actor.start(module, actor, limits, errors: state.errors, owner: self(), control: control)

        {:reply, {:ok, %Ref{pid: pid, gates: []}, %Ref{pid: pid, gates: [{:control, control}]}},
         state}

      {:error, message} ->
        {:reply, {:error, %{"kind" => "not_found", "message" => message}}, state}
    end
  end

  # Returns `{:ok, module, actor}` for the definition `name`, or
  # `{:error, message}`.
  defp definition(modules, name) when is_binary(name) do
    with [_, path, actor] <- Regex.run(~r/^(.+)\.([^.]+)$/, name),
         {:ok, module} <- Map.fetch(modules, path),
         true <- Map.has_key?(module.actors, actor) do
      {:ok, module, actor}
    else
      nil -> {:error, "#{inspect(name)} isn't a module path, a dot and an actor name"}
      :error -> {:error, "no module is loaded at the path in #{inspect(name)}"}
      false -> {:error, "no actor #{inspect(name)} is loaded"}
    end
  end

  defp definition(_modules, name), do: {:error, "a definition's name is a string, not #{inspect(name)}"}
end
