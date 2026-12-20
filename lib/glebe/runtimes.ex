defmodule Glebe.Runtimes do
  @moduledoc """
  A native actor that starts isolated runtimes for guest code.

      {:ok, runtimes} = Glebe.Runtimes.start(rt, limits: [fuel: 50_000_000, seconds: 600])

  Guest code sends it these messages, or calls the functions of the
  library module `glebe/runtimes`, which send them:

    * `(:start, sources, limits)` - starts a runtime of its own, loads
      `sources`, a map from module path to source text, into its empty
      registry, and returns a reference to it (see below). `limits` is a
      map with any of `"fuel"`, `"memory"`, `"actors"` and `"seconds"`
      (see Limits). Raises `eval` for code that doesn't check, with the
      problems in its `"issues"` list, and `limits` for a limit above
      this reference's.
    * `(:within, limits)` - returns a reference to the same actor that
      starts runtimes with at most `limits`, a map as `:start` takes.
      Raises `limits` for a limit above this reference's own.

  ## What a runtime holds

  A runtime starts with no references: no clock, store, network or
  registry. Its code reaches the world only through the references its
  holder passes to its actors, and it can't widen them, since a
  reference carries its narrowing and revocation across runtimes as
  anywhere else. The built-in functions it has are the pure ones every
  module has: strings, lists, maps, numbers, bytes, JSON and the actor
  primitives. Its `eval` and upgrades read its own registry, so nothing
  it loads changes the registry of the runtime that started it.

  ## Limits

  The limits bound all the runtime's actors together, and the runtime
  that started it enforces them. Going over the fuel, memory or seconds
  ends the runtime: every actor in it ends at once, and its holder
  learns why from `(:usage,)` and `(:watch, target, msg)`. A `spawn`
  past the actors limit raises `limits` in the spawner, and the runtime
  goes on.

    * `"fuel"` - the fuel all its turns may use together.
    * `"memory"` - the bytes all its actors may hold together.
    * `"actors"` - the most live actors at once.
    * `"seconds"` - how long it may run, from its start.

  Each is a positive number, or nil for no limit where this reference
  has none. A limit left out takes this reference's. See
  `Glebe.Runtime` for when each is checked.

  ## The runtime reference

  `(:start, ...)` returns a reference to an actor in the starting
  runtime that holds the new one. It takes:

    * `(:spawn, name)` - starts the definition `name`, a module path, a
      dot and an actor name, and returns `(ref, control)` as `spawn`
      does. Runs no handler. Raises `not_found` when no module defines
      `name`.
    * `(:usage,)` - returns a map of what the runtime has used:
      `"fuel"`, `"turns"`, `"actors"` (live now), `"memory"` (bytes held
      now), `"seconds"`, its `"limits"`, and `"ended"`, nil while it runs
      and then the error that ended it.
    * `(:limits, limits)` - changes its limits, key by key, up to those
      of the reference that started it. A fuel, memory or seconds limit
      below what it has used ends it; an actors limit below its live
      actors only refuses new ones.
    * `(:watch, target, msg)` - sends `msg` with the error that ended the
      runtime appended to the reference `target`, once it ends, as if
      `target` had sent it to itself. Sends at once when it has already
      ended. Returns nil.
    * `(:registry,)` - returns a reference to the runtime's registry, as
      `Glebe.Registry` gives one, to look up and load its code.
    * `(:code,)` - returns a reference to a code loader of the runtime,
      as `Glebe.CodeLoader` gives one, which loads code against its
      registry without moving any name.
    * `(:wait,)` - returns once the runtime has ended, with the error
      that ended it; at once when it already has. The caller's deadline
      bounds the wait.
    * `(:stop,)` - ends the runtime and every actor in it. Returns nil.

  The error that ends a runtime has the kind of the limit it went over,
  `"fuel"`, `"memory"` or `"time"`, or `"stopped"` when its
  holder stopped it. Calls waiting on its actors fail with `stopped`.

  The runtime ends when the runtime that started it ends. The reference
  goes on answering `(:usage,)` after its runtime ends, until then or
  until the host stops it.

  Errors that no guest code in the runtime receives go to the starting
  runtime's `on_error`.
  """

  @behaviour Glebe.Native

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
  def describe do
    %{
      "name" => "Runtimes",
      "doc" =>
        "Starts isolated runtimes, each with its own registry and limits. " <>
          "The module glebe/runtimes wraps these messages.",
      "handlers" => [
        %{
          "name" => "start",
          "params" => ["sources", "limits"],
          "doc" =>
            "Starts a runtime with `sources` loaded and returns a reference to it. " <>
              "`limits` has any of \"fuel\", \"memory\", \"actors\" and \"seconds\"."
        },
        %{
          "name" => "within",
          "params" => ["limits"],
          "doc" => "Returns a reference that starts runtimes with at most `limits`."
        }
      ]
    }
  end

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
    A native actor that holds one runtime started by `Glebe.Runtimes`,
    and answers the messages its moduledoc lists for the runtime
    reference.
    """

    @behaviour Glebe.Native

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
    def describe do
      %{
        "name" => "Runtime",
        "doc" =>
          "An isolated runtime with its own registry and limits. " <>
            "The module glebe/runtimes wraps these messages.",
        "handlers" => [
          %{
            "name" => "spawn",
            "params" => ["name"],
            "doc" => "Starts the definition `name` in the runtime and returns (ref, control)."
          },
          %{
            "name" => "usage",
            "params" => [],
            "doc" =>
              "Returns the fuel, turns, actors, memory and seconds the runtime has used, " <>
                "its limits, and the error that ended it, or nil."
          },
          %{
            "name" => "limits",
            "params" => ["limits"],
            "doc" => "Changes the runtime's limits, up to those it was started under."
          },
          %{
            "name" => "watch",
            "params" => ["target", "msg"],
            "doc" =>
              "Sends `msg`, with the error that ended the runtime appended, to `target` " <>
                "once the runtime ends."
          },
          %{
            "name" => "registry",
            "params" => [],
            "doc" => "Returns a reference to the runtime's registry."
          },
          %{
            "name" => "code",
            "params" => [],
            "doc" => "Returns a reference to a code loader of the runtime."
          },
          %{
            "name" => "wait",
            "params" => [],
            "doc" => "Returns the error that ended the runtime, once it has ended."
          },
          %{"name" => "stop", "params" => [], "doc" => "Ends the runtime and every actor in it."}
        ]
      }
    end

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
