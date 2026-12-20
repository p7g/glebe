defmodule Glebe.Actor do
  @moduledoc """
  Runs Glebe actors, one per process, and carries messages between them.

  Each message is a turn. A turn that returns makes its heap and fields
  the actor's state. A turn that fails leaves the state as it was before
  the turn, and the message is consumed. Between turns the actor drops
  heap objects its fields no longer reach, when enough was allocated to
  make tracing worth it (see `Glebe.Heap.collect?/1`).

  `Glebe.Runtime` is the entry point for Elixir. The functions here are
  what it, the built-ins and the tests use.

  Limits, in the map or keyword list `start/4` takes:

    * `:fuel` - the fuel budget of each turn. Default 1,000,000.
    * `:memory` - the most bytes the process may hold. Past it the actor
      ends, its caller gets `memory`, and later calls get `stopped`.
      Default 256 MB.
    * `:cpu` - the most reductions one turn may use; past it the turn
      fails with `cpu`. Default 1,000 per unit of fuel.
    * `:watchdog` - the most milliseconds one turn may run, not counting
      time spent waiting in `call`. Past it the actor ends, its caller
      gets `cpu`, and later calls get `stopped`. Default 30,000.
    * `:actors` - the most live actors the tree this actor roots may
      hold, itself included. Past it `spawn` raises `limits`. Default
      10,000.
    * `:message` - the most values a message the actor sends, a reply or
      an error it raises may hold (see `Glebe.Value.pack/4`). Past it the
      value raises `bad_value`. Default 100,000.

  An actor spawned by another gets its owner's limits, unless `spawn`
  lowers them, and ends when its owner ends. Its owner also gets its
  control capability: a reference whose messages the runtime handles
  instead of the actor's handlers. `(:stop,)` ends the actor, and
  `(:limits, map)` changes its limits, each at most its owner's when it
  was spawned.

  `monitor(ref, msg)` runs `msg` in the monitoring actor when the actor
  `ref` names ends. A handler that takes one more argument than `msg` has
  gets an error map as the last one, with the `"kind"` and `"message"`
  `down_error/1` gives for why the actor ended (see `monitor/2` in
  `Glebe.Builtins.Actors`).

  An error that no guest code receives becomes an event, a map with:

    * `:error` - the error, a map with `"kind"` and `"message"`.
    * `:actor`, `:definition` and `:version` - a `Glebe.Ref` to the actor
      that reports the error, the name of its definition, and the
      version hash of its module.
    * `:message` - the message the actor was handling, as an Elixir
      term. For `:on_error_failed` it is the sender's `on_error`, without
      the error appended.
    * `:reason` - why no guest code received it: `:no_on_error` for a
      send or monitor message with no `on_error`, `:sender_ended` when
      the sender to give it to has ended, or `:on_error_failed` when the
      sender's handler for `on_error` raised or doesn't exist. Native
      actors add `:native_crash` (see `Glebe.Native`).

  With the option `errors: pid`, the actor sends each event to `pid` as
  `{:glebe_event, event}`, and actors it spawns inherit the option.
  Without it, events are logged.

  With the option `turns:`, the actor reports each turn it runs once the
  turn ends, and actors it spawns inherit the option. Its value is a pid,
  which gets `{:glebe_turn, report}`, or a function of one argument,
  which the actor calls with `report` in its own process before it takes
  the next message. An exception the function raises is logged. A report
  is a map with:

    * `:actor`, `:definition` and `:version` - a `Glebe.Ref` to the
      actor, the name of its definition, and the version hash of its
      module, as in an event.
    * `:handler` - the name of the handler the turn ran, or nil for a
      migration.
    * `:fuel` - the fuel the turn used.
    * `:time` - the turn's wall time in microseconds, including time
      spent waiting for the calls it made.
    * `:result` - `:ok`, or `{:error, kind}` with the error's kind.

  A message the actor has no handler for runs no turn, so it isn't
  reported. Control messages run no turn either, except `(:upgrade,
  params)`, which reports its migration.
  """

  require Logger
  import Glebe.Error, only: [raise_error: 2]
  alias Glebe.{Census, Code, Cost, Heap, Turn, Value, Watchdog}

  # Messages between processes. `msg` and `on_error` are packed by
  # `Glebe.Value.pack/4`, and `reply_to` is an alias that is also a
  # monitor of the callee, so a late reply is dropped once the caller
  # stops waiting.
  #
  #   {:glebe_call, reply_to, msg, deadline, gates}  caller -> callee
  #   {:glebe_send, from, msg, on_error, gates}       sender -> target
  #   {:glebe_failed, on_error, error}                target -> sender
  #   {:glebe_reply, reply_to, result}                callee -> caller
  #   {:glebe_probe, initiator, id, path, sent_at}    waiting -> its callee
  #   {:glebe_host_info, reply_to, key}               Elixir -> actor
  #   {:glebe_host_stop}                              Elixir -> actor
  #
  # Elixir sends calls and sends as actors do. A deadline is the
  # milliseconds left, or :infinity, because monotonic time is per node. Probes are deadlock detection's (see
  # `Glebe.Builtins.Actors.call/3`); an actor that isn't waiting drops
  # them.
  #
  # `gates` is a list of tokens, or `{:revoker, token}` for a revoker. A
  # token is a revocation token, `{:control, token}` for a control
  # capability, whose token the actor's context records as `control`,
  # `{:only, names}` for a reference narrowed to the handlers `names`, or
  # `{:facet, facet}` for a native actor's facet.

  @defaults %{
    fuel: 1_000_000,
    memory: 256 * 1024 * 1024,
    cpu: nil,
    watchdog: 30_000,
    actors: 10_000,
    message: 100_000
  }
  @cpu_per_fuel 1_000

  # Process dictionary keys of the running actor, read by the built-ins
  # in `Glebe.Builtins.Actors`.
  @context :glebe_context
  @exit :glebe_exit
  @deadline :glebe_deadline
  @revoked :glebe_revoked
  @monitors :glebe_monitors
  # What the running turn received, for a collection pass: the fields and
  # monitors it started with, each packed message it unpacked, and the
  # modules eval registered.
  @inputs :glebe_turn_inputs
  @turn_code :glebe_turn_code
  @migrating :glebe_migrating

  @doc "Returns the default limits, as a map."
  def defaults, do: @defaults

  @doc """
  Starts an actor from the definition `name` in the loaded `module`, with
  its fields at their declared values. Runs no handler. Returns
  `{:ok, pid}`.

  Options:

    * `:errors` - where unhandled errors go (see above).
    * `:turns` - where reports of turns go (see above). Default: none.
    * `:owner` - a pid. The actor ends when it ends. Default: none.
    * `:runtime` - the pid of the runtime whose registry `eval` and
      upgrades read. The actor's children inherit it. Default: none, so
      `eval` code can import only the standard library.
    * `:control` - the token of the actor's control capability, a
      reference made by `make_ref/0`. Default: a new one, so only a
      reference the actor hands out can reach it.
    * `:counters` - more `Glebe.Census` counters that count the actor
      and every actor in its tree, such as its runtime's. Default: none.
    * `:members` - an ETS table that gets a `{pid}` row for the actor
      and every actor in its tree as each starts. Default: none.
  """
  def start(%Code.Module{} = module, name, limits \\ %{}, opts \\ []) do
    limits = Map.merge(@defaults, Map.new(limits))
    limits = %{limits | cpu: limits.cpu || cpu_for(limits.fuel)}
    {actors, limits} = Map.pop!(limits, :actors)

    context = %{
      name: name,
      limits: limits,
      counters: [Census.new_counter(actors) | Keyword.get(opts, :counters, [])],
      errors: Keyword.get(opts, :errors),
      turns: Keyword.get(opts, :turns),
      control: Keyword.get_lazy(opts, :control, &make_ref/0),
      ceiling: nil,
      runtime: Keyword.get(opts, :runtime),
      members: Keyword.get(opts, :members)
    }

    {:ok, spawn_actor(module.hash, context, Keyword.get(opts, :owner))}
  end

  @doc false
  # Records the revocation of `token`. Messages through a reference gated
  # by it fail with `revoked` from then on.
  def revoke(token), do: :erlang.put(@revoked, MapSet.put(:erlang.get(@revoked), token))

  @doc false
  # Starts the calling process's set of revoked tokens, empty.
  def start_revocations, do: :erlang.put(@revoked, MapSet.new())

  @doc false
  # Returns the calling process's set of revoked tokens.
  def revoked, do: :erlang.get(@revoked)

  @doc false
  # Returns the set of tokens revoked in the local process `pid`, without
  # involving it, or nil when it has ended.
  def revoked(pid) do
    case :erlang.process_info(pid, {:dictionary, @revoked}) do
      {{:dictionary, @revoked}, :undefined} -> MapSet.new()
      {{:dictionary, @revoked}, revoked} -> revoked
      :undefined -> nil
    end
  end

  @doc false
  # Records a monitor the running turn created, which is kept if the turn
  # returns and removed if it fails.
  def add_monitor(ref, packed),
    do: :erlang.put(@monitors, [{ref, packed} | :erlang.get(@monitors)])

  @doc false
  # Returns the default reduction ceiling for a turn with `fuel`.
  def cpu_for(fuel), do: fuel * @cpu_per_fuel

  @doc false
  # Returns the limits in `context` that `spawn` and a control capability
  # can change, as a map with `:fuel`, `:cpu`, `:memory` and `:actors`.
  def limits(context) do
    %{
      fuel: context.limits.fuel,
      cpu: context.limits.cpu,
      memory: context.limits.memory,
      actors: Census.limit(hd(context.counters))
    }
  end

  @doc false
  # Returns `{:ok, limits}` with `limits`, a map as `limits/1` returns,
  # changed by `pairs`, a list of `{key, n}` with each key "fuel", "memory"
  # or "actors". Returns `{:error, {kind, message}}` when a pair isn't
  # valid, or when a value is above `ceiling`, a map of the same form, or
  # nil for no ceiling.
  def change_limits(limits, pairs, ceiling) do
    Enum.reduce_while(pairs, {:ok, limits}, fn {key, n}, {:ok, limits} ->
      case change_limit(limits, key, n, ceiling) do
        {:ok, limits} -> {:cont, {:ok, limits}}
        error -> {:halt, error}
      end
    end)
  end

  defp change_limit(limits, key, n, ceiling) do
    atom = Map.get(%{"fuel" => :fuel, "memory" => :memory, "actors" => :actors}, key)

    cond do
      atom == nil ->
        {:error, {:type, "limits take \"fuel\", \"memory\" and \"actors\", not #{inspect(key)}"}}

      not (is_integer(n) and n > 0) ->
        {:error, {:type, "the #{key} limit must be a positive integer, not #{inspect(n)}"}}

      ceiling != nil and n > Map.fetch!(ceiling, atom) ->
        {:error,
         {:limits,
          "a child's #{key} limit can't exceed its owner's, #{Map.fetch!(ceiling, atom)}"}}

      atom == :fuel ->
        # A turn with more fuel needs a higher reduction ceiling, but never
        # one above the owner's.
        cpu = cpu_for(n)
        cpu = if ceiling, do: min(cpu, ceiling.cpu), else: cpu
        {:ok, %{limits | fuel: n, cpu: cpu}}

      true ->
        {:ok, Map.put(limits, atom, n)}
    end
  end

  @doc false
  # Starts an actor from the definition `context.name` in the module
  # `hash`, owned by `owner` when it isn't nil, and returns its pid.
  # Raises `limits` when a subtree in `context.counters` is full.
  def spawn_actor(hash, context, owner) do
    # A pass may already have asked every actor, so record the version.
    Glebe.Collector.note([hash])
    Census.enter(context.counters)
    pid = start_process(hash, context, owner)
    member(Map.get(context, :members), pid)
    Glebe.Describe.record(pid, {hash, context.name})
    Census.watch(pid, context.counters)
    pid
  end

  # Records `pid` in the runtime's table of actors. The table ends with
  # its runtime, which ends the actor too, so skip a table that is gone.
  defp member(nil, _pid), do: :ok

  defp member(members, pid) do
    :ets.insert(members, {pid})
  rescue
    ArgumentError -> :ok
  end

  defp start_process(hash, context, owner) do
    max_heap = max_heap(context.limits.memory)
    :proc_lib.spawn_opt(__MODULE__, :init, [hash, context, owner], max_heap_size: max_heap)
  end

  defp max_heap(memory) do
    %{
      size: div(memory, :erlang.system_info(:wordsize)),
      kill: true,
      error_logger: false,
      include_shared_binaries: true
    }
  end

  @doc """
  Sends `message`, a tuple whose first element is an atom or
  `Glebe.Value.Symbol` naming a handler, to `target`, a pid or a
  `Glebe.Ref`, and waits up to `timeout` milliseconds for the reply.

  Returns `{:ok, value}` with the handler's result, or `{:error, error}`
  where `error` is a map with `"kind"` and `"message"`. Besides the errors
  a turn raises, the kinds are `no_handler` when no handler has that name
  and number of arguments, `type` when `message` isn't such a tuple,
  `bad_value` when it holds a term with no Glebe equivalent or more than
  `max` values, `revoked` when the reference was revoked, and `cpu`,
  `memory`, `stopped` or `timeout` when the actor ended or didn't answer
  in time. The handler's calls inherit `timeout` as their deadline.
  """
  def call(target, message, timeout \\ :infinity, max \\ @defaults.message) do
    {pid, gates} = target(target)

    with {:ok, packed} <- pack_message(message, max) do
      case request(pid, {:glebe_call, :reply_to, packed, timeout, gates}, timeout) do
        {:down, reason} -> {:error, error_map(down_error(reason))}
        {:ok, packed} -> Value.packed_to_elixir_result(packed)
        # Fuel charged by a native actor: no turn here pays it.
        {:ok, packed, _fuel} -> Value.packed_to_elixir_result(packed)
        # A timeout error, made by `request/3`.
        {:error, %{}} = error -> error
        {:error, packed} -> {:error, Value.packed_to_elixir(packed)}
      end
    end
  end

  @doc """
  Sends `message` to `target` as `call/4` does, and returns without
  waiting. Returns `:ok`, or `{:error, error}` when `message` or
  `on_error` isn't a message.

  Options:

    * `:on_error` - the message `from` gets back, with the error
      appended, if the handler fails. Default nil: the error goes where
      unhandled errors go (see above).
    * `:from` - the pid that gets `on_error` back. Default: the calling
      process.
    * `:max` - the most values the message may hold. Default 100,000.
  """
  def send_message(target, message, opts \\ []) do
    {pid, gates} = target(target)
    max = Keyword.get(opts, :max, @defaults.message)

    with {:ok, packed} <- pack_message(message, max),
         {:ok, on_error} <- pack_on_error(Keyword.get(opts, :on_error), max) do
      send(pid, {:glebe_send, Keyword.get(opts, :from, self()), packed, on_error, gates})
      :ok
    end
  end

  defp pack_on_error(nil, _max), do: {:ok, nil}
  defp pack_on_error(on_error, max), do: pack_message(on_error, max)

  defp target(%Glebe.Ref{pid: pid, gates: gates}), do: {pid, gates}
  defp target(pid) when is_pid(pid), do: {pid, []}

  # Returns `{:ok, packed}` with `message` from Elixir packed as an
  # actor's message, or `{:error, error}`.
  defp pack_message(message, max) do
    with :ok <- check_message(message) do
      Heap.scratch(fn ->
        {value, heap} = Value.from_elixir(message, Heap.new())
        {packed, _count} = Value.pack(value, heap, max)
        {:ok, packed}
      end)
    end
  catch
    {:glebe_error, kind, msg} -> {:error, error_map({kind, msg})}
  end

  defp check_message(message) when is_tuple(message) and tuple_size(message) > 0 do
    case elem(message, 0) do
      tag when is_atom(tag) and tag not in [nil, true, false] -> :ok
      %Value.Symbol{} -> :ok
      _ -> not_a_message()
    end
  end

  defp check_message(_message), do: not_a_message()

  defp not_a_message,
    do: {:error, error_map({:type, "a message is a tuple whose first element is a symbol"})}

  @doc "Returns the fuel the actor's last turn used."
  def last_fuel(pid), do: info(pid, :last_fuel)

  @doc "Returns the actor's heap, for tests and debugging."
  def heap(pid), do: info(pid, :heap)

  @doc false
  # Returns the actor's limits as `limits/1` returns them, for tests.
  def current_limits(pid), do: info(pid, :limits)

  defp info(pid, key) do
    case request(pid, {:glebe_host_info, :reply_to, key}, :infinity) do
      {:down, reason} -> exit({reason, {__MODULE__, :info, [pid, key]}})
      value -> value
    end
  end

  @doc """
  Ends the actor as `exit()` would after its turn, and returns once it has
  ended. Calls and sends waiting in its queue get `stopped`.
  """
  def stop(pid) do
    ref = Process.monitor(pid)
    send(pid, {:glebe_host_stop})

    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    end
  end

  # Sends `message` with `:reply_to` replaced by an alias, and returns the
  # reply, `{:down, reason}`, or a timeout error.
  defp request(pid, message, timeout) do
    reply_to = :erlang.monitor(:process, pid, alias: :reply_demonitor)
    send(pid, put_elem(message, 1, reply_to))

    receive do
      {:glebe_reply, ^reply_to, result} ->
        result

      {:DOWN, ^reply_to, :process, _, reason} ->
        {:down, reason}
    after
      timeout ->
        :erlang.demonitor(reply_to, [:flush])
        :erlang.unalias(reply_to)

        # Take a reply that arrived as the time ran out.
        receive do
          {:glebe_reply, ^reply_to, result} -> result
        after
          0 -> {:error, error_map(down_error(:timeout))}
        end
    end
  end

  @doc """
  Returns the error kind and message for an actor that ended with
  `reason`, as `{kind, message}`.
  """
  def down_error(:cpu), do: {:cpu, "the turn ran too long, so the actor was stopped"}
  def down_error(:killed), do: {:memory, "the actor exceeded its memory limit"}
  def down_error(:timeout), do: {:timeout, "the actor didn't answer in time"}
  def down_error(reason) when reason in [:noproc, :normal, :shutdown], do: stopped()
  def down_error({:shutdown, _}), do: stopped()
  def down_error(:noconnection), do: {:disconnected, "the actor's node can't be reached"}
  def down_error({:nodedown, _}), do: {:disconnected, "the actor's node can't be reached"}
  def down_error(_reason), do: {:internal, "the actor failed"}

  defp stopped, do: {:stopped, "the actor no longer exists"}

  defp error_map({kind, message}), do: %{"kind" => Atom.to_string(kind), "message" => message}

  @doc false
  # Returns the running actor's context: its definition name and version,
  # limits, and where unhandled errors go.
  def context, do: :erlang.get(@context)

  @doc false
  # Returns the pid of the running actor's runtime, or nil.
  def runtime do
    case :erlang.get(@context) do
      %{runtime: runtime} -> runtime
      _ -> nil
    end
  end

  @doc false
  # Makes the running actor end after the current turn, if the turn
  # returns.
  def request_exit, do: :erlang.put(@exit, true)

  @doc false
  # Returns the monotonic time in milliseconds by which the running turn's
  # caller stops waiting, or :infinity.
  def deadline do
    case :erlang.get(@deadline) do
      :undefined -> :infinity
      deadline -> deadline
    end
  end

  @doc false
  # Reports `error`, packed, that no `on_error` takes, raised while the
  # running actor handled `message`, packed or nil. `reason` is one of the
  # reasons in the moduledoc.
  def unhandled(context, error, message, reason) do
    # Build the event here rather than in the receiver, so any process can
    # take events and the receiver never sees packed values.
    event = %{
      error: Value.packed_to_elixir(error),
      # A native actor's reply may come from another process, so its
      # context names its pid.
      actor: %Glebe.Ref{pid: Map.get(context, :pid, self()), gates: []},
      definition: context.name,
      version: context.version,
      message: message && Value.packed_to_elixir(message),
      reason: reason
    }

    if context.errors, do: send(context.errors, {:glebe_event, event}), else: log_event(event)
    :ok
  end

  @doc """
  Logs `event`, an error event (see above), as a warning. Returns `:ok`.
  """
  def log_event(%{error: error, actor: actor, definition: definition, reason: reason} = event) do
    Logger.warning(
      "Glebe: #{definition} #{inspect(actor.pid)} had an unhandled error (#{reason}): " <>
        "#{inspect(error)} while handling #{inspect(event.message)}"
    )
  end

  @doc false
  # Sends `on_error` with `error` appended back to `from`, or reports the
  # error when `on_error` is nil or `from` has ended. `message` is the
  # message that failed.
  def bounce(from, on_error, error, message, context) do
    cond do
      on_error == nil ->
        unhandled(context, error, message, :no_on_error)

      node(from) == node() and not Process.alive?(from) ->
        unhandled(context, error, message, :sender_ended)

      true ->
        send(from, {:glebe_failed, on_error, error})
    end

    :ok
  end

  # ---------------------------------------------------------------------
  # Process

  @doc false
  def init(hash, context, owner) do
    context = Map.put(context, :version, hash)
    :erlang.put(@context, context)
    start_revocations()
    owner_ref = owner && Process.monitor(owner)
    definition = Map.fetch!(Code.fetch(hash).actors, context.name)
    empty = List.to_tuple(Enum.map(definition.fields, fn _ -> nil end))

    # Field initial values are constant expressions, so their entries
    # only build values. Run them to give this actor its own lists and
    # maps.
    init = fn ->
      definition.fields
      |> Enum.with_index()
      |> Enum.each(fn {entry, i} -> Turn.set_field(i, Code.call(hash, entry, [])) end)
    end

    {:ok, :ok, heap, fields, _} = Turn.run(Heap.new(), empty, context.limits.fuel, init)

    loop(%{
      hash: hash,
      context: context,
      definition: definition,
      owner: owner_ref,
      heap: heap,
      fields: fields,
      last_fuel: 0,
      turns: 0,
      exiting: false,
      monitors: %{},
      watched: Watchdog.new_cell()
    })
  end

  defp loop(state) do
    receive do
      {:glebe_call, reply_to, msg, deadline, gates} ->
        {result, state} =
          case dispatch(state, msg, gates) do
            {:ok, index} -> turn(state, tag(msg), call_run(state, index, msg), :packed, deadline)
            :control -> control(state, msg)
            :revoked -> {{:ok, {nil, {}}}, state}
            {:error, error} -> {{:error, packed(error)}, state}
          end

        send(reply_to, {:glebe_reply, reply_to, result})
        next(state)

      {:glebe_send, from, msg, on_error, gates} ->
        state =
          case dispatch(state, msg, gates) do
            {:ok, index} ->
              case turn(state, tag(msg), send_run(state, index, msg), :packed, :infinity) do
                {{:ok, _}, state} -> state
                {{:error, error}, state} -> bounced(state, from, on_error, error, msg)
              end

            :control ->
              case control(state, msg) do
                {{:ok, _}, state} -> state
                {{:error, error}, state} -> bounced(state, from, on_error, error, msg)
              end

            :revoked ->
              state

            {:error, error} ->
              bounced(state, from, on_error, packed(error), msg)
          end

        next(state)

      {:glebe_failed, on_error, error} ->
        {name, arity} = packed_tag(on_error)

        state =
          case handler(state, {name, arity + 1}) do
            {:ok, index} ->
              case turn(
                     state,
                     name,
                     failed_run(state, index, on_error, error),
                     :packed,
                     :infinity
                   ) do
                {{:ok, _}, state} -> state
                {{:error, error}, state} -> unhandled_in(state, error, on_error, :on_error_failed)
              end

            {:error, _} ->
              # Report the error `on_error` was meant to carry.
              unhandled_in(state, error, on_error, :on_error_failed)
          end

        next(state)

      {:glebe_host_info, reply_to, key} ->
        value =
          case key do
            :limits -> limits(state.context)
            _ -> Map.fetch!(state, key)
          end

        send(reply_to, {:glebe_reply, reply_to, value})
        loop(state)

      {:glebe_code_report, pass} ->
        # Between turns, no frame holds a value, and every message sent
        # before the pass started was handled first, since this loop takes
        # messages in order. Later ones were recorded as they were packed.
        # Skip a pass the last turn answered.
        if :erlang.get(:glebe_answered) != pass,
          do: Glebe.Collector.answer(pass, code_hashes(state))

        loop(state)

      {:glebe_host_stop} ->
        finish(state)

      {:DOWN, ref, :process, _, _} when ref == state.owner ->
        finish(state)

      {:DOWN, ref, :process, _, reason} when is_map_key(state.monitors, ref) ->
        {msg, monitors} = Map.pop!(state.monitors, ref)
        state = %{state | monitors: monitors}

        # Run `msg` as a send from this actor with no on_error, with the
        # reason the actor ended appended when the handler takes one more
        # argument than `msg` has.
        {name, arity} = packed_tag(msg)

        state =
          case monitor_handler(state, name, arity) do
            {:ok, index, with_reason} ->
              run =
                if with_reason,
                  do: failed_run(state, index, msg, packed(down_error(reason))),
                  else: send_run(state, index, msg)

              case turn(state, name, run, :packed, :infinity) do
                {{:ok, _}, state} -> state
                {{:error, error}, state} -> unhandled_in(state, error, msg, :no_on_error)
              end

            {:error, error} ->
              unhandled_in(state, packed(error), msg, :no_on_error)
          end

        next(state)

      _other ->
        loop(state)
    end
  end

  # Returns the hashes of the code the actor refers to: its version, the
  # functions and definitions its fields reach, and those in the messages
  # its monitors will send.
  defp code_hashes(state) do
    acc = Heap.code_hashes(Tuple.to_list(state.fields), MapSet.new([state.hash]))
    Glebe.Collector.hashes(state.monitors, acc)
  end

  @doc false
  # Answers a running collection pass from inside a turn, when this is an
  # actor that hasn't answered it yet.
  def answer_in_turn do
    with %{version: version} <- :erlang.get(@context),
         pass when pass != nil <- Glebe.Collector.unanswered() do
      Glebe.Collector.answer(pass, turn_code_hashes(version))
    else
      _ -> :ok
    end
  end

  # Returns the hashes of the code the running turn could hold. Its frames
  # can't be read, but every value in them came from the turn's inputs,
  # from an object (an overwritten value is in the undo log), or from
  # code those reach, so walk all of them.
  defp turn_code_hashes(version) do
    acc = Heap.all_code_hashes(MapSet.new([version | :erlang.get(@turn_code)]))
    acc = Glebe.Collector.hashes(Turn.field_values(), acc)
    acc = Glebe.Collector.hashes(:erlang.get(@monitors), acc)
    Glebe.Collector.hashes(:erlang.get(@inputs), acc)
  end

  @doc false
  # Records `packed`, a message or reply the running turn received, for a
  # collection pass. Does nothing outside an actor's turn.
  def turn_input(packed) do
    case :erlang.get(@inputs) do
      inputs when is_list(inputs) -> :erlang.put(@inputs, [packed | inputs])
      _ -> :ok
    end
  end

  @doc false
  # Records `hash`, a module eval registered in the running turn.
  def turn_code(hash) do
    case :erlang.get(@turn_code) do
      code when is_list(code) -> :erlang.put(@turn_code, [hash | code])
      _ -> :ok
    end
  end

  defp next(%{exiting: true} = state), do: finish(state)
  defp next(state), do: loop(state)

  # Handles `msg`, which came through the actor's control capability, and
  # returns `{{:ok, packed} | {:error, packed}, state}` as `turn/4` does.
  # Except for an upgrade, no turn runs and no fuel is spent; the sender
  # paid for the message.
  defp control(state, msg) do
    if packed_tag(msg) == {"upgrade", 1},
      do: upgrade(state, msg),
      else: other_control(state, msg)
  end

  defp other_control(state, msg) do
    case Value.packed_to_elixir(msg) do
      {:stop} ->
        {{:ok, {nil, {}}}, %{state | exiting: true}}

      {:limits, pairs} when is_map(pairs) ->
        case set_limits(state, Map.to_list(pairs)) do
          {:ok, state} -> {{:ok, {nil, {}}}, state}
          {:error, error} -> {{:error, packed(error)}, state}
        end

      _ ->
        {{:error,
          packed(
            {:no_handler,
             "a control capability takes (:stop,), (:limits, map) and (:upgrade, params)"}
          )}, state}
    end
  end

  # Upgrades the actor to the registered version of its definition name,
  # as the control message `msg`, `(:upgrade, params)`, asks. Returns
  # what `control/2` returns. On failure the actor keeps its version and
  # fields, and the error has kind `upgrade_failed`.
  defp upgrade(state, msg) do
    with {:ok, hash, definition} <- upgrade_target(state) do
      if hash == state.hash do
        {{:ok, {nil, {}}}, state}
      else
        case turn(state, nil, migrate_run(state, hash, definition, msg), :elixir, :infinity) do
          {{:ok, nil}, state} ->
            context = %{state.context | version: hash}
            :erlang.put(@context, context)
            # `describe` reads the running version from this record.
            Glebe.Describe.record(self(), {hash, context.name})
            {{:ok, {nil, {}}}, %{state | hash: hash, definition: definition, context: context}}

          {{:error, %{"kind" => "upgrade_failed", "message" => message}}, state} ->
            {{:error, packed({:upgrade_failed, message})}, state}

          {{:error, %{"kind" => kind, "message" => message}}, state} ->
            {{:error, packed({:upgrade_failed, "the migration raised #{kind}: #{message}"})},
             state}
        end
      end
    else
      {:error, message} -> {{:error, packed({:upgrade_failed, message})}, state}
    end
  end

  # Returns `{:ok, hash, definition}` for the registered version of the
  # running actor's definition name, or `{:error, message}`.
  defp upgrade_target(state) do
    name = state.context.name
    path = Code.fetch(state.hash).path

    with {:runtime, runtime} when runtime != nil <- {:runtime, state.context.runtime},
         {:ok, hash} <- registered(runtime, path),
         {:ok, definition} <- Map.fetch(Code.fetch(hash).actors, name) do
      new = definition.version
      old = state.definition.version

      if new < old,
        do:
          {:error, "#{path}.#{name} has schema version #{new} in the registry, lower than #{old}"},
        else: {:ok, hash, definition}
    else
      {:runtime, nil} -> {:error, "the actor has no runtime, so no registry to upgrade from"}
      :error -> {:error, "the registered module #{path} no longer defines #{name}"}
      {:error, message} -> {:error, message}
    end
  end

  defp registered(runtime, path) do
    case Map.fetch(Glebe.Runtime.registry(runtime), path) do
      {:ok, hash} -> {:ok, hash}
      :error -> {:error, "no module #{path} is registered"}
    end
  catch
    :exit, _ -> {:error, "the actor's runtime has ended"}
  end

  # Returns the turn that migrates the actor's fields to `definition`, the
  # actor of the same name in the module `hash`, and sets them. The turn
  # returns nil.
  defp migrate_run(state, hash, definition, msg) do
    fn ->
      # The new code isn't the actor's yet. Record it, so a collection pass
      # during the turn keeps it.
      turn_code(hash)
      [params] = args(msg)
      old = state.definition

      fields =
        Turn.alloc(&Heap.new_map(&1, Enum.zip(old.field_names, Tuple.to_list(state.fields))))

      # Run the chain one schema version at a time. A step with no
      # migration passes the map on unchanged.
      {fields, last_migrated?} =
        Enum.reduce(old.version..(definition.version - 1)//1, {fields, false}, fn from,
                                                                                  {fields, _} ->
          case Map.fetch(definition.migrations, from) do
            {:ok, entry} -> {migrate_step(hash, entry, from, fields, params), true}
            :error -> {fields, false}
          end
        end)

      Turn.put_fields(match_fields(hash, definition, fields, last_migrated?))
      nil
    end
  end

  # Runs the migration at `entry`, which starts from schema version `from`,
  # with the effect built-ins refused. Returns the map it returned.
  defp migrate_step(hash, entry, from, fields, params) do
    result =
      try do
        :erlang.put(@migrating, true)
        Code.call(hash, entry, [fields, params])
      after
        :erlang.erase(@migrating)
      end

    case result do
      {:obj, id} = map ->
        if Heap.kind(Turn.heap(), id) == :map,
          do: map,
          else:
            raise_error(
              :upgrade_failed,
              "the migration from version #{from} returned a list, not a map"
            )

      other ->
        raise_error(
          :upgrade_failed,
          "the migration from version #{from} returned #{Glebe.Ops.show(other, Turn.heap(), limit: 60)}, not a map"
        )
    end
  end

  # Returns the new fields, as a tuple in `definition`'s order, from the
  # guest map `fields`. A field the map lacks gets its initial value. A
  # key that names no field fails the upgrade when the last step was a
  # migration, whose author wrote against the declared fields, and is
  # dropped otherwise.
  defp match_fields(hash, definition, {:obj, id}, last_migrated?) do
    entries = Heap.map_entries(Turn.heap(), id)
    names = MapSet.new(definition.field_names)

    if last_migrated? do
      case Enum.find(entries, fn {key, _} -> not MapSet.member?(names, key) end) do
        nil ->
          :ok

        {key, _} ->
          shown = Glebe.Ops.show(key, Turn.heap(), limit: 60)

          raise_error(
            :upgrade_failed,
            "the migration returned the key #{shown}, which names no field"
          )
      end
    end

    values = Map.new(entries)

    Enum.zip(definition.field_names, definition.fields)
    |> Enum.map(fn {name, entry} ->
      case Map.fetch(values, name) do
        {:ok, value} -> value
        :error -> Code.call(hash, entry, [])
      end
    end)
    |> List.to_tuple()
  end

  @doc false
  # Returns true while a migration runs in this process, when the effect
  # built-ins must raise.
  def migrating?, do: :erlang.get(@migrating) == true

  # Changes the actor's limits by `pairs`, up to its ceiling, and returns
  # `{:ok, state}` or `{:error, {kind, message}}`.
  defp set_limits(state, pairs) do
    context = state.context
    old = limits(context)

    with {:ok, new} <- change_limits(old, pairs, context.ceiling) do
      if new.memory != old.memory, do: Process.flag(:max_heap_size, max_heap(new.memory))
      if new.actors != old.actors, do: Census.set_limit(hd(context.counters), new.actors)
      limits = %{context.limits | fuel: new.fuel, cpu: new.cpu, memory: new.memory}
      context = %{context | limits: limits}
      :erlang.put(@context, context)
      {:ok, %{state | context: context}}
    end
  end

  defp bounced(state, from, on_error, error, msg) do
    bounce(from, on_error, error, msg, state.context)
    state
  end

  defp unhandled_in(state, error, msg, reason) do
    unhandled(state.context, error, msg, reason)
    state
  end

  # Answers what is left in the queue as if the actor had already ended,
  # then ends it.
  defp finish(state) do
    stopped = packed(stopped())

    receive do
      {:glebe_call, reply_to, _msg, _deadline, _gates} ->
        send(reply_to, {:glebe_reply, reply_to, {:error, stopped}})
        finish(state)

      {:glebe_send, from, msg, on_error, _gates} ->
        bounce(from, on_error, stopped, msg, state.context)
        finish(state)

      {:glebe_failed, on_error, error} ->
        unhandled(state.context, error, on_error, :sender_ended)
        finish(state)
    after
      0 -> exit(:normal)
    end
  end

  defp packed({kind, message}), do: Value.packed_error(kind, message)

  # Returns the handler name and the number of arguments of a packed
  # message, which its sender checked is a tuple starting with a symbol.
  defp tag(msg), do: elem(packed_tag(msg), 0)

  defp packed_tag({{:tup, elements, _}, _objects}) do
    {:sym, name} = elem(elements, 0)
    {name, tuple_size(elements) - 1}
  end

  # Returns what to do with a message that came through a reference with
  # `gates`: `{:ok, index}` to run the handler `index`, `:control` to
  # handle it as a control message, `:revoked` when the message revoked a
  # token, or `{:error, {kind, message}}`.
  defp dispatch(_state, msg, {:revoker, token}) do
    case packed_tag(msg) do
      {"revoke", 0} ->
        revoke(token)
        :revoked

      _ ->
        {:error, {:no_handler, "a revoker takes only the message (:revoke,)"}}
    end
  end

  defp dispatch(state, msg, gates) do
    revoked = :erlang.get(@revoked)

    cond do
      Enum.any?(gates, &MapSet.member?(revoked, &1)) ->
        {:error, {:revoked, "this reference was revoked"}}

      List.keymember?(gates, :control, 0) ->
        # Only this actor's spawn minted its control token, so a control
        # gate with another token can't reach it.
        {:control, token} = List.keyfind(gates, :control, 0)

        if token == state.context.control,
          do: :control,
          else: {:error, {:revoked, "this reference was revoked"}}

      true ->
        {name, _arity} = tag = packed_tag(msg)

        case Glebe.Ref.unreached(gates, name) do
          nil -> handler(state, tag)
          message -> {:error, {:no_handler, message}}
        end
    end
  end

  # Returns `{:ok, index}` with the entry index of the handler `name` that
  # takes `arity` arguments, or `{:error, {kind, message}}`.
  defp handler(state, {name, arity}) do
    actor = state.context.name

    case Map.fetch(state.definition.handlers, name) do
      :error ->
        {:error, {:no_handler, "#{actor} (version #{short(state.hash)}) has no handler #{name}"}}

      {:ok, index} ->
        case elem(Code.fetch(state.hash).entries, index).arity do
          ^arity ->
            {:ok, index}

          expected ->
            {:error,
             {:no_handler,
              "#{actor}'s handler #{name} (version #{short(state.hash)}) takes #{expected} arguments, not #{arity}"}}
        end
    end
  end

  # Returns `{:ok, index, with_reason}` for the handler a monitor's
  # message `name` with `arity` arguments runs: one that takes one more
  # argument, for the reason the actor ended, or one that takes `arity`.
  # Otherwise returns `{:error, {kind, message}}`.
  defp monitor_handler(state, name, arity) do
    case handler(state, {name, arity + 1}) do
      {:ok, index} ->
        {:ok, index, true}

      {:error, _} ->
        with {:ok, index} <- handler(state, {name, arity}), do: {:ok, index, false}
    end
  end

  # Returns the first eight hex digits of the version `hash`.
  defp short(hash), do: hash |> binary_part(0, 4) |> Base.encode16(case: :lower)

  # The functions a turn runs for each kind of message.

  defp call_run(state, index, msg) do
    fn ->
      value = Code.call(state.hash, index, args(msg))
      max = state.context.limits.message
      {packed, _count} = Value.pack(value, Turn.heap(), max, &Cost.charge("message", &1))
      packed
    end
  end

  defp send_run(state, index, msg) do
    fn ->
      Code.call(state.hash, index, args(msg))
      nil
    end
  end

  defp failed_run(state, index, on_error, error) do
    fn ->
      error = Turn.alloc(&Value.unpack(error, &1))
      Code.call(state.hash, index, args(on_error) ++ [error])
      nil
    end
  end

  # Unpacks a message into the turn's heap and returns its arguments.
  defp args(msg) do
    turn_input(msg)
    {:tup, elements, _} = Turn.alloc(&Value.unpack(msg, &1))
    [_tag | args] = Tuple.to_list(elements)
    args
  end

  # Runs `run` as a turn of the handler named `handler`, or of a
  # migration when it is nil, and returns `{{:ok, value} | {:error,
  # error}, state}`. `errors` is the form of the error, as
  # `Glebe.Turn.run/5` takes it, and `deadline` the milliseconds the
  # caller waits.
  defp turn(state, handler, run, errors, deadline) do
    limits = state.context.limits
    turns = state.turns + 1
    Watchdog.start_turn(state.watched, turns, limits.watchdog)
    :erlang.put(@exit, false)
    :erlang.put(@monitors, [])
    :erlang.put(@inputs, [state.fields, state.monitors])
    :erlang.put(@turn_code, [])

    :erlang.put(
      @deadline,
      if(deadline == :infinity, do: :infinity, else: now() + deadline)
    )

    started = state.context.turns && System.monotonic_time(:microsecond)

    result =
      Turn.run(state.heap, state.fields, limits.fuel, run,
        cpu: limits.cpu,
        self: {:ref, self(), []},
        errors: if(errors == :packed, do: {:packed, limits.message}, else: errors)
      )

    if started, do: report(state, handler, result, started)

    Watchdog.end_turn()
    :erlang.erase(@inputs)
    :erlang.erase(@turn_code)
    :erlang.erase(@deadline)
    exiting = :erlang.erase(@exit)
    added = :erlang.erase(@monitors)
    state = %{state | turns: turns}

    case result do
      {:ok, value, heap, fields, fuel} ->
        monitors = Enum.into(added, state.monitors)

        state = %{
          state
          | fields: fields,
            last_fuel: fuel,
            exiting: exiting,
            monitors: monitors
        }

        heap = if Heap.collect?(heap), do: Heap.collect(heap, Tuple.to_list(fields)), else: heap
        {{:ok, value}, %{state | heap: heap}}

      {:error, error, fuel} ->
        Enum.each(added, fn {ref, _} -> Process.demonitor(ref, [:flush]) end)
        {{:error, error}, %{state | last_fuel: fuel}}
    end
  end

  # Gives the context's `turns` target the report of a turn that ran
  # `handler`, started at `started` and ended with `result`.
  defp report(state, handler, result, started) do
    report = %{
      actor: %Glebe.Ref{pid: self(), gates: []},
      definition: state.context.name,
      version: state.hash,
      handler: handler,
      fuel: elem(result, tuple_size(result) - 1),
      time: System.monotonic_time(:microsecond) - started,
      result: outcome(result)
    }

    case state.context.turns do
      pid when is_pid(pid) ->
        send(pid, {:glebe_turn, report})

      fun ->
        try do
          fun.(report)
        rescue
          exception ->
            Logger.warning("Glebe: the turns function raised: " <> Exception.message(exception))
        end
    end
  end

  defp outcome({:ok, _, _, _, _}), do: :ok
  defp outcome({:error, %{"kind" => kind}, _}), do: {:error, kind}

  # Read the kind from a packed error without unpacking it. An error is
  # always a map with a "kind" string (see `Glebe.Compile`).
  defp outcome({:error, {{:obj, i}, objects}, _}) do
    {:map, pairs} = elem(objects, i)
    {"kind", kind} = List.keyfind(pairs, "kind", 0)
    {:error, kind}
  end

  defp now, do: System.monotonic_time(:millisecond)
end
