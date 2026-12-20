defmodule Glebe.Runtimes do
  @moduledoc """
  A native actor that starts isolated runtimes for guest code.

      {:ok, runtimes} = Glebe.Runtimes.start(rt, limits: [fuel: 50_000_000, seconds: 600])

  The guest docs of the library module, `docs("glebe/runtimes")`, say
  what a runtime holds and how its limits work; `Glebe.Runtime` says
  when each limit is checked. The runtime references are
  `Glebe.Runtimes.Child` actors.

  Errors that no guest code in the runtime receives go to the starting
  runtime's `on_error`.
  """

  use Glebe.Native,
    path: "glebe/runtimes",
    doc: """
    Starts isolated runtimes, each with its own registry and limits.
    Guest code reaches it, and the runtime references it returns (the
    native actor Runtime), through the functions of the library module
    glebe/runtimes.
    """,
    handlers: [
      {"start(sources, limits)", "Starts a runtime; see `Runtimes.start`."},
      {"within(limits)", "Returns a reference with lower limits; see `Runtimes.within`."}
    ]

  alias Glebe.Native

  @keys %{"fuel" => :fuel, "memory" => :memory, "actors" => :actors, "seconds" => :seconds}

  @default_ceiling %{
    fuel: 100_000_000,
    memory: 1024 * 1024 * 1024,
    actors: 1_000,
    seconds: 3_600
  }

  @doc """
  Starts the actor in the runtime `rt`. Returns what
  `Glebe.Native.start/3` returns. Takes the option `:limits`, the most
  each runtime it starts may have: a keyword list or map with any of
  `:fuel`, `:memory`, `:actors` and `:seconds`, each a positive integer,
  or nil for no limit. Keys left out keep their defaults: 100,000,000
  fuel, 1 GB of memory, 1,000 actors and 3,600 seconds.
  """
  def start(rt, opts \\ []) do
    ceiling = Map.merge(@default_ceiling, Map.new(Keyword.get(opts, :limits, [])))
    errors = Glebe.Runtime.native_config(rt).errors
    Native.start(rt, __MODULE__, runtime: rt, ceiling: ceiling, errors: errors)
  end

  @impl Native
  def init(opts) do
    {:ok,
     %{
       runtime: Keyword.fetch!(opts, :runtime),
       ceiling: Keyword.fetch!(opts, :ceiling),
       errors: Keyword.fetch!(opts, :errors)
     }}
  end

  @impl Native
  def references(_state), do: nil

  @impl Native
  def handle_message({:start, sources, limits}, from, state) do
    ceiling = ceiling(from, state)

    with :ok <- sources!(sources),
         {:ok, chosen} <- limits(limits, ceiling, ceiling) do
      opts = [
        sources: sources,
        limits: chosen,
        ceiling: ceiling,
        errors: state.errors
      ]

      # Load in a process of its own, so a long load doesn't hold up
      # other starts.
      rt = state.runtime

      spawn(fn ->
        try do
          case Native.start(rt, __MODULE__.Child, opts) do
            {:ok, ref} -> Native.reply(from, ref)
            {:error, error} -> Native.reply_error(from, error)
          end
        catch
          :exit, _ -> Native.reply_error(from, stopped("the starting runtime has ended"))
        end
      end)

      {:noreply, state}
    else
      {:error, error} -> {:error, error, state}
    end
  end

  def handle_message({:within, limits}, from, state) do
    ceiling = ceiling(from, state)

    case limits(limits, ceiling, ceiling) do
      {:ok, lower} -> {:reply, Native.facet_ref(lower), state}
      {:error, error} -> {:error, error, state}
    end
  end

  def handle_message(_message, _from, state) do
    {:error,
     %{
       "kind" => "no_handler",
       "message" => "runtimes take (:start, sources, limits) and (:within, limits)"
     }, state}
  end

  defp ceiling(from, state), do: Native.facet(from) || state.ceiling

  @doc false
  # Returns `{:ok, limits}` with `given`, a guest map of limits, laid over
  # `base`, each at most `ceiling`'s, or `{:error, error}`.
  def limits(given, base, ceiling) when is_map(given) do
    Enum.reduce_while(given, {:ok, base}, fn {key, value}, {:ok, acc} ->
      case limit(key, value, ceiling) do
        {:ok, atom, n} -> {:cont, {:ok, Map.put(acc, atom, n)}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  def limits(nil, base, _ceiling), do: {:ok, base}

  def limits(_given, _base, _ceiling),
    do: {:error, type("limits are a map with \"fuel\", \"memory\", \"actors\" and \"seconds\"")}

  defp limit(key, value, ceiling) do
    atom = Map.get(@keys, key)
    most = atom && Map.fetch!(ceiling, atom)

    cond do
      atom == nil ->
        {:error,
         type("limits take \"fuel\", \"memory\", \"actors\" and \"seconds\", not #{inspect(key)}")}

      value == nil and most == nil ->
        {:ok, atom, nil}

      value == nil ->
        {:error, over("#{key} can't be unlimited: its limit is #{most}")}

      not valid?(atom, value) ->
        {:error, type("the #{key} limit must be a positive number, not #{inspect(value)}")}

      most != nil and value > most ->
        {:error, over("the #{key} limit can't exceed #{most}")}

      true ->
        {:ok, atom, value}
    end
  end

  defp valid?(:seconds, value), do: is_number(value) and value > 0
  defp valid?(_key, value), do: is_integer(value) and value > 0

  defp sources!(sources) when is_map(sources) do
    if Enum.all?(sources, fn {k, v} -> is_binary(k) and is_binary(v) end),
      do: :ok,
      else: {:error, type("sources are a map from module path to source text, both strings")}
  end

  defp sources!(_sources),
    do: {:error, type("sources are a map from module path to source text")}

  defp type(message), do: %{"kind" => "type", "message" => message}
  defp over(message), do: %{"kind" => "limits", "message" => message}
  defp stopped(message), do: %{"kind" => "stopped", "message" => message}

  defmodule Child do
    @moduledoc """
    A native actor that holds one runtime started by `Glebe.Runtimes`:
    the runtime reference guest code gets from `(:start, ...)`.
    """

    use Glebe.Native,
      path: "glebe/runtimes",
      name: "Runtime",
      doc: """
      Holds an isolated runtime that `start` returned. Guest code
      reaches it through the functions of the library module
      glebe/runtimes.
      """,
      handlers: [
        {"spawn(name)", "Starts an actor in the runtime; see `Runtimes.spawn`."},
        {"usage()", "Returns what the runtime has used; see `Runtimes.usage`."},
        {"limits(limits)", "Changes the runtime's limits; see `Runtimes.limits`."},
        {"watch(target, msg)", "Sends a message when the runtime ends; see `Runtimes.watch`."},
        {"registry()", "Returns the runtime's registry; see `Runtimes.registry`."},
        {"code()", "Returns a code loader of the runtime; see `Runtimes.code`."},
        {"wait()", "Waits for the runtime to end; see `Runtimes.wait`."},
        {"stop()", "Ends the runtime; see `Runtimes.stop`."}
      ]

    alias Glebe.{Actor, Code, Native, Runtime, Runtimes}

    @impl Native
    def init(opts) do
      limits = Keyword.fetch!(opts, :limits)
      errors = Keyword.fetch!(opts, :errors)

      {:ok, rt} =
        Runtime.start(
          owner: self(),
          budget: budget(limits),
          # Give the starting runtime's `on_error` the errors no guest code
          # in this one receives.
          on_error: &send(errors, {:glebe_event, Map.delete(&1, :dropped)})
        )

      case Code.load(rt, Keyword.fetch!(opts, :sources)) do
        {:ok, _versions} ->
          {:ok,
           %{
             runtime: rt,
             monitor: Process.monitor(rt),
             limits: limits,
             ceiling: Keyword.fetch!(opts, :ceiling),
             max: Runtime.limits(rt).message,
             registry: nil,
             code: nil,
             watchers: [],
             waiting: [],
             ended: nil,
             usage: nil
           }}

        {:error, %{"kind" => _} = error} ->
          Runtime.stop(rt)
          {:error, error}

        {:error, issues} ->
          Runtime.stop(rt)
          {:error, Glebe.Registry.eval_error(issues)}
      end
    end

    # Each watcher holds a reference and a message.
    @impl Native
    def references(state), do: state.watchers

    @impl Native
    def handle_message(message, from, %{ended: ended} = state)
        when ended != nil and elem(message, 0) in [:spawn, :limits, :registry, :code] do
      _ = from
      {:error, ended_error(), state}
    end

    def handle_message({:spawn, name}, _from, state) when is_binary(name) do
      case Runtime.spawn_root(state.runtime, name) do
        {:ok, ref, control} -> {:reply, {ref, control}, state}
        {:error, error} -> {:error, error, state}
      end
    catch
      :exit, _ -> {:error, ended_error(), state}
    end

    def handle_message({:usage}, _from, state) do
      usage =
        if state.ended do
          state.usage
        else
          try do
            Runtime.usage(state.runtime)
          catch
            :exit, _ -> state.usage
          end
        end

      {:reply, shown(usage, state), state}
    end

    def handle_message({:limits, limits}, _from, state) do
      case Runtimes.limits(limits, state.limits, state.ceiling) do
        {:ok, chosen} ->
          try do
            :ok = Runtime.set_budget(state.runtime, budget(chosen))
            {:reply, nil, %{state | limits: chosen}}
          catch
            :exit, _ -> {:error, ended_error(), state}
          end

        {:error, error} ->
          {:error, error, state}
      end
    end

    def handle_message({:watch, %Glebe.Ref{} = target, msg}, _from, state)
        when is_tuple(msg) and tuple_size(msg) > 0 do
      if state.ended do
        notify(state, {target, msg})
        {:reply, nil, state}
      else
        {:reply, nil, %{state | watchers: [{target, msg} | state.watchers]}}
      end
    end

    def handle_message({:watch, _, _}, _from, state),
      do: {:error, type("(:watch, target, msg) takes a reference and a message"), state}

    def handle_message({:registry}, _from, %{registry: nil} = state) do
      case Glebe.Registry.start(state.runtime) do
        {:ok, ref} -> {:reply, ref, %{state | registry: ref}}
        {:error, error} -> {:error, error, state}
      end
    catch
      :exit, _ -> {:error, ended_error(), state}
    end

    def handle_message({:registry}, _from, state), do: {:reply, state.registry, state}

    def handle_message({:code}, _from, %{code: nil} = state) do
      case Glebe.CodeLoader.start(state.runtime) do
        {:ok, ref} -> {:reply, ref, %{state | code: ref}}
        {:error, error} -> {:error, error, state}
      end
    catch
      :exit, _ -> {:error, ended_error(), state}
    end

    def handle_message({:code}, _from, state), do: {:reply, state.code, state}

    def handle_message({:wait}, _from, %{ended: ended} = state) when ended != nil,
      do: {:reply, ended, state}

    def handle_message({:wait}, from, state),
      do: {:noreply, %{state | waiting: [from | state.waiting]}}

    def handle_message({:stop}, _from, %{ended: nil} = state) do
      try do
        Runtime.stop(state.runtime)
      catch
        :exit, _ -> :ok
      end

      # The runtime told this actor it ended before it stopped, so the
      # message is in the queue now.
      receive do
        {:glebe_runtime_ended, rt, reason, usage} when rt == state.runtime ->
          {:reply, nil, ended(state, reason, usage)}
      after
        0 -> {:reply, nil, ended(state, :normal, state.usage)}
      end
    end

    def handle_message({:stop}, _from, state), do: {:reply, nil, state}

    def handle_message(_message, _from, state) do
      {:error,
       %{
         "kind" => "no_handler",
         "message" =>
           "a runtime takes (:spawn, name), (:usage,), (:limits, limits), " <>
             "(:watch, target, msg), (:registry,), (:code,), (:wait,) and (:stop,)"
       }, state}
    end

    @impl Native
    def handle_info({:glebe_runtime_ended, rt, reason, usage}, %{runtime: rt} = state),
      do: {:noreply, ended(state, reason, usage)}

    def handle_info({:DOWN, monitor, :process, _, reason}, %{monitor: monitor} = state) do
      # A runtime that crashed sent no usage.
      if state.ended, do: {:noreply, state}, else: {:noreply, ended(state, reason, nil)}
    end

    def handle_info(_message, state), do: {:noreply, state}

    # Returns `state` for a runtime that ended with `reason`, having told
    # every watcher.
    defp ended(%{ended: nil} = state, reason, usage) do
      state = %{state | ended: reason(reason, state.limits), usage: usage || state.usage}
      Enum.each(Enum.reverse(state.watchers), &notify(state, &1))
      Enum.each(state.waiting, &Native.reply(&1, state.ended))
      %{state | watchers: [], waiting: []}
    end

    defp ended(state, _reason, _usage), do: state

    defp notify(state, {target, msg}) do
      msg = Tuple.insert_at(msg, tuple_size(msg), state.ended)
      # The message was checked when it came in, so this fails only on a
      # value too large to send, which goes unreported.
      _ = Actor.send_message(target, msg, from: target.pid, max: state.max)
      :ok
    end

    defp reason({:shutdown, {:budget, key}}, limits) do
      message =
        case key do
          :fuel -> "the runtime used more than its #{limits.fuel} fuel"
          :memory -> "the runtime's actors held more than #{limits.memory} bytes"
          :time -> "the runtime ran longer than its #{limits.seconds} seconds"
        end

      %{"kind" => Atom.to_string(key), "message" => message}
    end

    defp reason(reason, _limits) when reason in [:normal, :shutdown],
      do: %{"kind" => "stopped", "message" => "the runtime was stopped"}

    defp reason(reason, _limits),
      do: %{
        "kind" => "internal",
        "message" => "the runtime failed: #{inspect(reason, limit: 20, printable_limit: 200)}"
      }

    # Returns the guest map `(:usage,)` returns.
    defp shown(usage, state) do
      usage = usage || %{fuel: nil, turns: nil, actors: 0, memory: 0, time: nil}

      %{
        "fuel" => usage.fuel,
        "turns" => usage.turns,
        "actors" => if(state.ended, do: 0, else: usage.actors),
        "memory" => if(state.ended, do: 0, else: usage.memory),
        "seconds" => usage.time && usage.time / 1000,
        "limits" => Map.new(state.limits, fn {k, v} -> {Atom.to_string(k), v} end),
        "ended" => state.ended
      }
    end

    defp budget(limits) do
      %{
        fuel: limits.fuel,
        memory: limits.memory,
        actors: limits.actors,
        time: limits.seconds && max(round(limits.seconds * 1000), 1)
      }
    end

    defp ended_error, do: %{"kind" => "stopped", "message" => "the runtime has ended"}

    defp type(message), do: %{"kind" => "type", "message" => message}
  end
end
