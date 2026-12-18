defmodule Glebe.Actor do
  @moduledoc """
  Runs Glebe actors, one per process, and carries messages between them.

  Each message is a turn. A turn that returns makes its heap and fields
  the actor's state. A turn that fails leaves the state as it was before
  the turn, and the message is consumed. Between turns the actor drops
  heap objects its fields no longer reach, when enough was allocated to
  make tracing worth it (see `Glebe.Heap.collect?/1`).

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

  An actor spawned by another gets its owner's limits, unless `spawn`
  lowers them, and ends when its owner ends.

  Errors that no `on_error` takes, such as those of a `send` whose
  `on_error` is nil, are logged. With the option `errors: pid`, they are
  sent to `pid` as `{:glebe_unhandled, actor_pid, actor_name, error}`
  instead, where `error` is a map with `"kind"` and `"message"`. Actors
  spawned by the actor inherit the option.

  This is the stage 3 entry point for Elixir. The host API replaces it.
  """

  require Logger
  alias Glebe.{Census, Code, Cost, Heap, Holders, Turn, Value, Watchdog}

  # Messages between processes. `msg` and `on_error` are packed by
  # `Glebe.Value.pack/3`, and `reply_to` is an alias that is also a
  # monitor of the callee, so a late reply is dropped once the caller
  # stops waiting.
  #
  #   {:glebe_call, from, reply_to, msg, deadline, gates}  caller -> callee
  #   {:glebe_send, from, msg, on_error, gates}       sender -> target
  #   {:glebe_failed, from, on_error, error}          target -> sender
  #   {:glebe_reply, reply_to, result}                callee -> caller
  #   {:glebe_probe, initiator, id, path, sent_at}    waiting -> its callee
  #   {:glebe_hold, holder, n}                        any -> target
  #   {:glebe_release, holder, n}                     holder -> target
  #   {:glebe_host_call, reply_to, term, deadline}    Elixir -> actor
  #   {:glebe_host_info, reply_to, key}               Elixir -> actor
  #   {:glebe_host_stop}                              Elixir -> actor
  #
  # A deadline is the milliseconds left, or :infinity, because monotonic
  # time is per node. Probes are deadlock detection's (see
  # `Glebe.Builtins.Actors.call/3`); an actor that isn't waiting drops
  # them. Holds and releases are `Glebe.Holders`'.

  @defaults %{
    fuel: 1_000_000,
    memory: 256 * 1024 * 1024,
    cpu: nil,
    watchdog: 30_000,
    actors: 10_000
  }
  @cpu_per_fuel 1_000

  # Process dictionary keys of the running actor, read by the built-ins
  # in `Glebe.Builtins.Actors`.
  @context :glebe_context
  @exit :glebe_exit
  @deadline :glebe_deadline
  @revoked :glebe_revoked
  @monitors :glebe_monitors

  # An actor that holds references and has handled a message since its
  # last collection collects after this many idle milliseconds, so that
  # it releases the references its fields dropped.
  @idle_collect 50

  @doc """
  Starts an actor from the definition `name` in the loaded `module`, with
  its fields at their declared values, and with no owner. Runs no
  handler. Returns `{:ok, pid}`. Takes the option `:errors` (see above).
  """
  def start(%Code.Module{} = module, name, limits \\ %{}, opts \\ []) do
    limits = Map.merge(@defaults, Map.new(limits))
    limits = %{limits | cpu: limits.cpu || cpu_for(limits.fuel)}
    {actors, limits} = Map.pop!(limits, :actors)

    context = %{
      name: name,
      limits: limits,
      counters: [Census.new_counter(actors)],
      errors: Keyword.get(opts, :errors)
    }

    {:ok, spawn_actor(module.hash, context, nil)}
  end

  @doc false
  # Records the revocation of `token`. Messages through a reference gated
  # by it fail with `revoked` from then on.
  def revoke(token), do: :erlang.put(@revoked, MapSet.put(:erlang.get(@revoked), token))

  @doc false
  # Records a monitor the running turn created, which is kept if the turn
  # returns and removed if it fails.
  def add_monitor(ref, packed), do: :erlang.put(@monitors, [{ref, packed} | :erlang.get(@monitors)])

  @doc false
  # Returns the default reduction ceiling for a turn with `fuel`.
  def cpu_for(fuel), do: fuel * @cpu_per_fuel

  @doc false
  # Starts an actor from the definition `context.name` in the module
  # `hash`, owned by `owner` when it isn't nil, and returns its pid.
  # Raises `limits` when a subtree in `context.counters` is full.
  def spawn_actor(hash, context, owner) do
    Census.enter(context.counters)
    pid = start_process(hash, context, owner)
    Census.watch(pid, context.counters)
    pid
  end

  defp start_process(hash, context, owner) do
    max_heap = %{
      size: div(context.limits.memory, :erlang.system_info(:wordsize)),
      kill: true,
      error_logger: false,
      include_shared_binaries: true
    }

    :proc_lib.spawn_opt(__MODULE__, :init, [hash, context, owner], max_heap_size: max_heap)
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
  answer in time. The handler's calls inherit `timeout` as their
  deadline.
  """
  def call(pid, message, timeout \\ :infinity) do
    case request(pid, {:glebe_host_call, :reply_to, message, timeout}, timeout) do
      {:down, reason} -> {:error, error_map(down_error(reason))}
      result -> result
    end
  end

  @doc "Returns the fuel the actor's last turn used."
  def last_fuel(pid), do: info(pid, :last_fuel)

  @doc "Returns the actor's heap, for tests and debugging."
  def heap(pid), do: info(pid, :heap)

  @doc false
  # Returns the actor's `held` table (see `Glebe.Holders`), for tests.
  def held(pid), do: info(pid, :held)

  @doc false
  # Returns the actor's holders table (see `Glebe.Holders`), for tests.
  def holders(pid), do: info(pid, :holders)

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
  # Returns the running actor's context: its definition name, limits and
  # where unhandled errors go.
  def context, do: :erlang.get(@context)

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
  # Reports `error`, packed, that no `on_error` takes.
  def unhandled(%{name: name, errors: errors}, packed) do
    error = Value.packed_to_elixir(packed)

    if errors do
      send(errors, {:glebe_unhandled, self(), name, error})
    else
      Logger.warning("Glebe: #{name} #{inspect(self())} had an unhandled error: #{inspect(error)}")
    end

    :ok
  end

  @doc false
  # Sends `on_error` with `error` appended back to `from`, or reports the
  # error when `on_error` is nil or `from` has ended.
  def bounce(from, on_error, error, context) do
    cond do
      on_error == nil ->
        unhandled(context, error)

      node(from) == node() and not Process.alive?(from) ->
        unhandled(context, error)

      true ->
        Holders.hold(from, Value.packed_pids(on_error) ++ Value.packed_pids(error))
        if from == self(), do: Holders.sent_self()
        send(from, {:glebe_failed, self(), on_error, error})
    end

    :ok
  end

  # ---------------------------------------------------------------------
  # Process

  @doc false
  def init(hash, context, owner) do
    :erlang.put(@context, context)
    :erlang.put(@revoked, MapSet.new())
    Holders.init(owner || :host)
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
      dirty: false,
      watched: Watchdog.new_cell()
    })
  end

  defp loop(state) do
    receive do
      {:glebe_call, from, reply_to, msg, deadline, gates} ->
        Holders.received(Value.packed_pids(msg))

        {result, state} =
          case dispatch(state, msg, gates) do
            {:ok, index} -> turn(state, call_run(state, index, msg), :packed, deadline)
            :revoked -> {{:ok, {nil, {}, []}}, state}
            {:error, error} -> {{:error, packed(error)}, state}
          end

        Holders.hold(from, Value.packed_pids(elem(result, 1)))
        send(reply_to, {:glebe_reply, reply_to, result})
        next(state)

      {:glebe_send, from, msg, on_error, gates} ->
        Holders.received(Value.packed_pids(msg) ++ if(on_error, do: Value.packed_pids(on_error), else: []))

        state =
          case dispatch(state, msg, gates) do
            {:ok, index} ->
              case turn(state, send_run(state, index, msg), :packed, :infinity) do
                {{:ok, _}, state} -> state
                {{:error, error}, state} -> bounced(state, from, on_error, error)
              end

            :revoked ->
              state

            {:error, error} ->
              bounced(state, from, on_error, packed(error))
          end

        handled(state, from)

      {:glebe_failed, from, on_error, error} ->
        Holders.received(Value.packed_pids(on_error) ++ Value.packed_pids(error))
        {name, arity} = packed_tag(on_error)

        state =
          case handler(state, {name, arity + 1}) do
            {:ok, index} ->
              case turn(state, failed_run(state, index, on_error, error), :packed, :infinity) do
                {{:ok, _}, state} -> state
                {{:error, error}, state} -> unhandled_in(state, error)
              end

            {:error, _} ->
              # Report the error `on_error` was meant to carry.
              unhandled_in(state, error)
          end

        handled(state, from)

      {:glebe_host_call, reply_to, message, deadline} ->
        {result, state} =
          case host_handler(state, message) do
            {:ok, index, args} -> turn(state, host_run(state, index, args), :elixir, deadline)
            {:error, error} -> {{:error, error_map(error)}, state}
          end

        Holders.hold(:host, host_pids(result, %{}) |> Map.keys())

        send(reply_to, {:glebe_reply, reply_to, result})
        next(state)

      {:glebe_host_info, reply_to, key} ->
        value =
          case key do
            :held -> Holders.held()
            :holders -> Holders.holders()
            _ -> Map.fetch!(state, key)
          end

        send(reply_to, {:glebe_reply, reply_to, value})
        loop(state)

      {:glebe_host_stop} ->
        finish(state)

      {:glebe_hold, holder, n} ->
        if Holders.change(holder, n), do: loop(state), else: finish(state)

      {:glebe_release, holder, n} ->
        if Holders.change(holder, -n), do: loop(state), else: finish(state)

      {:DOWN, ref, :process, _, _} when ref == state.owner ->
        finish(state)

      {:DOWN, ref, :process, _, _} when is_map_key(state.monitors, ref) ->
        {msg, monitors} = Map.pop!(state.monitors, ref)
        state = %{state | monitors: monitors}

        # Run `msg` as a send from this actor with no on_error.
        state =
          case handler(state, packed_tag(msg)) do
            {:ok, index} ->
              case turn(state, send_run(state, index, msg), :packed, :infinity) do
                {{:ok, _}, state} -> state
                {{:error, error}, state} -> unhandled_in(state, error)
              end

            {:error, error} ->
              unhandled_in(state, packed(error))
          end

        next(state)

      {:DOWN, ref, :process, pid, _} ->
        if Holders.down(pid, ref) == false, do: finish(state), else: loop(state)

      _other ->
        loop(state)
    after
      idle(state) ->
        loop(%{state | heap: collect(state, state.heap), dirty: false})
    end
  end

  defp idle(%{dirty: true}), do: if(Holders.holding?(), do: @idle_collect, else: :infinity)
  defp idle(_state), do: :infinity

  defp next(%{exiting: true} = state), do: finish(state)
  defp next(state), do: loop(%{state | dirty: true})

  # Goes on after a message from `from`. A message the actor sent itself
  # stops counting as a holder once handled, so the actor may end here.
  defp handled(state, from) do
    if from == self() and not Holders.handled_self(), do: finish(state), else: next(state)
  end

  # Collects the heap, releases the references nothing reaches any more,
  # and returns the heap. Monitor messages hold references too.
  defp collect(state, heap) do
    {heap, reached} = Heap.collect_reaching(heap, Tuple.to_list(state.fields))

    reached =
      Enum.reduce(state.monitors, reached, fn {_, msg}, reached ->
        Enum.reduce(Value.packed_pids(msg), reached, &Map.put(&2, &1, true))
      end)

    Holders.release(reached)
    heap
  end

  # Adds the pids of the references in `term`, from `Glebe.Value.to_elixir/2`,
  # to `pids`.
  defp host_pids(%Value.Opaque{value: {:ref, pid, _}}, pids), do: Map.put(pids, pid, true)
  defp host_pids(%_{}, pids), do: pids
  defp host_pids(term, pids) when is_map(term), do: Enum.reduce(term, pids, &host_pids/2)
  defp host_pids(term, pids) when is_list(term), do: Enum.reduce(term, pids, &host_pids/2)

  defp host_pids(term, pids) when is_tuple(term),
    do: term |> Tuple.to_list() |> Enum.reduce(pids, &host_pids/2)

  defp host_pids(_term, pids), do: pids

  defp bounced(state, from, on_error, error) do
    bounce(from, on_error, error, state.context)
    state
  end

  defp unhandled_in(state, error) do
    unhandled(state.context, error)
    state
  end

  # Answers what is left in the queue as if the actor had already ended,
  # then ends it.
  defp finish(state) do
    stopped = packed(stopped())

    receive do
      {:glebe_call, _from, reply_to, _msg, _deadline, _gates} ->
        send(reply_to, {:glebe_reply, reply_to, {:error, stopped}})
        finish(state)

      {:glebe_send, from, _msg, on_error, _gates} ->
        bounce(from, on_error, stopped, state.context)
        finish(state)

      {:glebe_failed, _from, _on_error, error} ->
        unhandled(state.context, error)
        finish(state)

      {:glebe_host_call, reply_to, _message, _deadline} ->
        send(reply_to, {:glebe_reply, reply_to, {:error, error_map(stopped())}})
        finish(state)
    after
      0 -> exit(:normal)
    end
  end

  defp packed({kind, message}), do: Value.packed_error(kind, message)

  # Returns the handler name and the number of arguments of a packed
  # message, which its sender checked is a tuple starting with a symbol.
  defp packed_tag({{:tup, elements, _}, _objects, _pids}) do
    {:sym, name} = elem(elements, 0)
    {name, tuple_size(elements) - 1}
  end

  # Returns what to do with a message that came through a reference with
  # `gates`: `{:ok, index}` to run the handler `index`, `:revoked` when the
  # message revoked a token, or `{:error, {kind, message}}`.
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

    if Enum.any?(gates, &MapSet.member?(revoked, &1)) do
      {:error, {:revoked, "this reference was revoked"}}
    else
      handler(state, packed_tag(msg))
    end
  end

  # Returns `{:ok, index}` with the entry index of the handler `name` that
  # takes `arity` arguments, or `{:error, {kind, message}}`.
  defp handler(state, {name, arity}) do
    actor = state.context.name

    case Map.fetch(state.definition.handlers, name) do
      :error ->
        {:error, {:no_handler, "#{actor} has no handler #{name}"}}

      {:ok, index} ->
        case elem(Code.fetch(state.hash).entries, index).arity do
          ^arity ->
            {:ok, index}

          expected ->
            {:error,
             {:no_handler, "#{actor}'s handler #{name} takes #{expected} arguments, not #{arity}"}}
        end
    end
  end

  # Returns the handler and arguments of a message from Elixir.
  defp host_handler(state, message) when is_tuple(message) and tuple_size(message) > 0 do
    [tag | args] = Tuple.to_list(message)

    with {:ok, name} <- handler_name(tag),
         {:ok, index} <- handler(state, {name, length(args)}) do
      {:ok, index, args}
    end
  end

  defp host_handler(_state, _message), do: not_a_message()

  defp handler_name(tag) when is_atom(tag) and tag not in [nil, true, false],
    do: {:ok, Atom.to_string(tag)}

  defp handler_name(%Value.Symbol{name: name}), do: {:ok, name}
  defp handler_name(_tag), do: not_a_message()

  defp not_a_message,
    do: {:error, {:type, "a message is a tuple whose first element is a symbol"}}

  # The functions a turn runs for each kind of message.

  defp call_run(state, index, msg) do
    fn ->
      value = Code.call(state.hash, index, args(msg))
      {packed, _count} = Value.pack(value, Turn.heap(), &Cost.charge("message", &1))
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

  defp host_run(state, index, args) do
    fn ->
      args = Enum.map(args, fn arg -> Turn.alloc(&Value.from_elixir(arg, &1)) end)
      value = Code.call(state.hash, index, args)
      Value.to_elixir(value, Turn.heap())
    end
  end

  # Unpacks a message into the turn's heap and returns its arguments.
  defp args(msg) do
    {:tup, elements, _} = Turn.alloc(&Value.unpack(msg, &1))
    [_tag | args] = Tuple.to_list(elements)
    args
  end

  # Runs `run` as a turn, and returns `{{:ok, value} | {:error, error},
  # state}`. `errors` is the form of the error, as `Glebe.Turn.run/5`
  # takes it, and `deadline` the milliseconds the caller waits.
  defp turn(state, run, errors, deadline) do
    limits = state.context.limits
    turns = state.turns + 1
    Watchdog.start_turn(state.watched, turns, limits.watchdog)
    :erlang.put(@exit, false)
    :erlang.put(@monitors, [])

    :erlang.put(
      @deadline,
      if(deadline == :infinity, do: :infinity, else: now() + deadline)
    )

    result =
      Turn.run(state.heap, state.fields, limits.fuel, run,
        cpu: limits.cpu,
        self: {:ref, self(), []},
        errors: errors
      )

    Watchdog.end_turn()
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

        heap = if Heap.collect?(heap), do: collect(state, heap), else: heap
        {{:ok, value}, %{state | heap: heap}}

      {:error, error, fuel} ->
        Enum.each(added, fn {ref, _} -> Process.demonitor(ref, [:flush]) end)
        {{:error, error}, %{state | last_fuel: fuel}}
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
