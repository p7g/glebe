defmodule Glebe.Builtins.Actors do
  @moduledoc """
  Runs the built-ins that act on other actors, inside a turn of the actor
  that calls them (see `Glebe.Actor`).

  `call` and `send` charge a base price and, per value, the message they
  copy. A turn waiting in `call` handles no other message, and the
  watchdog doesn't count the wait.
  """

  import Kernel, except: [spawn: 1]
  import Glebe.Error, only: [raise_error: 2]
  alias Glebe.{Actor, Census, Code, Cost, Describe, Heap, Ops, Turn, Value, Watchdog}

  @doc """
  Starts an actor from the definition `definition`, owned by the running
  actor, and returns `(ref, control)`: a reference to it, and its control
  capability (see `Glebe.Actor`).

  The child gets its owner's limits, lowered by `limits`, a map with any
  of "fuel", "memory" and "actors", each a positive integer. Raises
  `limits` when a value is larger than the owner's, or when the spawn
  would put an actor tree past its limit of live actors, and `type` for
  another key or value.
  """
  def spawn(definition, limits \\ nil)

  def spawn({:def, hash, index}, limits) do
    pairs = limits!(limits)
    Cost.charge("spawn", 1)
    {name, _} = Enum.find(Code.fetch(hash).actors, fn {_, actor} -> actor.index == index end)
    owner = Actor.context()
    ceiling = Actor.limits(owner)

    child =
      case Actor.change_limits(ceiling, pairs, ceiling) do
        {:ok, child} -> child
        {:error, {kind, message}} -> raise_error(kind, message)
      end

    token = make_ref()

    context = %{
      owner
      | name: name,
        limits: %{owner.limits | fuel: child.fuel, cpu: child.cpu, memory: child.memory},
        # Give every child a counter of its own, so its control capability
        # can change the limit on its subtree.
        counters: [Census.new_counter(child.actors) | owner.counters],
        control: token,
        ceiling: ceiling
    }

    pid = Actor.spawn_actor(hash, context, self())
    {:tup, {{:ref, pid, []}, {:ref, pid, [{:control, token}]}}, 2}
  end

  def spawn(other, _limits),
    do: raise_error(:type, "spawn takes an actor definition, not #{describe_value(other)}")

  @limit_keys ["fuel", "memory", "actors"]

  # Returns the pairs of `limits`, a map value or nil, as `{key, n}`.
  defp limits!(nil), do: []

  defp limits!({:obj, id} = value) do
    heap = Turn.heap()

    if Heap.kind(heap, id) != :map do
      raise_error(:type, "spawn's limits must be a map, not #{describe_value(value)}")
    end

    for {key, n} <- Heap.map_entries(heap, id) do
      unless key in @limit_keys do
        raise_error(
          :type,
          "spawn's limits take \"fuel\", \"memory\" and \"actors\", not #{describe_key(key)}"
        )
      end

      unless is_integer(n) and n > 0 do
        raise_error(
          :type,
          "the #{key} limit must be a positive integer, not #{describe_value(n)}"
        )
      end

      {key, n}
    end
  end

  defp limits!(other),
    do: raise_error(:type, "spawn's limits must be a map, not #{describe_value(other)}")

  defp describe_key(key) when is_binary(key), do: inspect(key)
  defp describe_key(key), do: describe_value(key)

  @doc """
  Sends `msg` to the actor `ref` names, waits for its handler to return,
  and returns what it returned. Raises what the handler raised, or the
  error for an actor that ended (see `Glebe.Actor.down_error/1`).

  Waits at most `seconds`, a positive number or nil, and never past the
  running turn's own deadline; past it, raises `timeout` and drops the
  reply. Raises `deadlock` when the call closes a cycle of actors waiting
  on each other, or when the actor calls itself.
  """
  def call(ref, msg, seconds \\ nil) do
    {pid, gates} = reference!(ref, "call")
    message!(msg, "call's message")
    deadline = deadline!(seconds)

    case gates do
      {:revoker, token} when pid == self() -> revoke_own(token, msg)
      _ -> call(pid, gates, msg, deadline)
    end
  end

  # Revokes a reference to the running actor, as its loop would.
  defp revoke_own(token, {:tup, {{:sym, "revoke"}}, 1}) do
    Cost.charge("call", 1)
    Actor.revoke(token)
    nil
  end

  defp revoke_own(_token, _msg),
    do: raise_error(:no_handler, "a revoker takes only the message (:revoke,)")

  defp call(pid, gates, msg, deadline) do
    if pid == self() do
      raise_error(:deadlock, "an actor can't call itself; call a helper fn instead")
    end

    Cost.charge("call", 1)
    packed = pack(msg)
    started = System.monotonic_time()

    if deadline != :infinity and deadline <= now() do
      raise_error(:timeout, "the call's deadline has passed")
    end

    reply_to = :erlang.monitor(:process, pid, alias: :reply_demonitor)

    # Send the probe first, so it was sent before any wait the call
    # causes the callee to start.
    send(pid, {:glebe_probe, self(), reply_to, [me()], System.monotonic_time()})
    send(pid, {:glebe_call, reply_to, packed, left(deadline), gates})
    Watchdog.pause()
    result = wait(pid, reply_to, deadline, started)
    Watchdog.resume()

    case result do
      {:ok, packed} ->
        Turn.alloc(&Value.unpack(packed, &1))

      # A native actor's reply that charges for the work it did.
      {:ok, packed, fuel} ->
        Turn.charge(fuel)
        Turn.alloc(&Value.unpack(packed, &1))

      {:error, packed} ->
        throw({:glebe_raise, Turn.alloc(&Value.unpack(packed, &1))})

      {:down, reason} ->
        {kind, message} = Actor.down_error(reason)
        raise_error(kind, message)

      :timeout ->
        raise_error(:timeout, "the call's deadline passed before the reply")

      {:deadlock, path} ->
        names =
          Enum.map_join(path ++ [hd(path)], " -> ", fn {pid, name} ->
            "#{name} #{inspect(pid)}"
          end)

        raise_error(
          :deadlock,
          "this call closes a cycle of actors waiting on each other: #{names}"
        )
    end
  end

  # Waits for the reply to the call `reply_to` sent to `pid`, forwarding
  # deadlock probes (Chandy-Misra-Haas edge chasing) while it waits.
  #
  # Each waiting actor has one edge, to its callee. A probe that returns
  # to the actor that sent it, for the call it is still waiting on, went
  # around a cycle of waits, and every wait in such a cycle is blocked
  # until a reply that can't come. A probe sent before this wait began
  # was meant for an actor that wasn't waiting yet, so drop it: then only
  # the call that closed a cycle fails, as the spec says. Monotonic times
  # are comparable only on one node, which stage 6 must revisit.
  defp wait(pid, reply_to, deadline, started) do
    self = self()

    receive do
      {:glebe_reply, ^reply_to, result} ->
        Actor.turn_input(result)
        result

      {:DOWN, ^reply_to, :process, _, reason} ->
        {:down, reason}

      {:glebe_code_report, _pass} ->
        Actor.answer_in_turn()
        wait(pid, reply_to, deadline, started)

      {:glebe_probe, ^self, ^reply_to, path, _sent_at} ->
        cancel(reply_to, {:deadlock, path})

      {:glebe_probe, initiator, id, path, sent_at} ->
        if initiator != self and sent_at >= started do
          send(pid, {:glebe_probe, initiator, id, path ++ [me()], System.monotonic_time()})
        end

        wait(pid, reply_to, deadline, started)
    after
      timeout(deadline) -> cancel(reply_to, :timeout)
    end
  end

  # Stops waiting for `reply_to`, and returns `outcome` unless the reply
  # arrived meanwhile.
  defp cancel(reply_to, outcome) do
    :erlang.demonitor(reply_to, [:flush])
    :erlang.unalias(reply_to)

    receive do
      {:glebe_reply, ^reply_to, result} ->
        Actor.turn_input(result)
        result
    after
      0 -> outcome
    end
  end

  defp me, do: {self(), Actor.context().name}

  # Returns the monotonic time in milliseconds by which a call with
  # `seconds` must return, the sooner of its own and the turn's.
  defp deadline!(nil), do: Actor.deadline()

  defp deadline!(seconds) when is_number(seconds) and seconds > 0 do
    own = now() + ceil(seconds * 1000)

    case Actor.deadline() do
      deadline when is_integer(deadline) -> min(own, deadline)
      _ -> own
    end
  end

  defp deadline!(other),
    do:
      raise_error(
        :type,
        "a deadline is a positive number of seconds, not #{describe_value(other)}"
      )

  defp left(:infinity), do: :infinity
  defp left(deadline), do: max(deadline - now(), 0)

  defp timeout(:infinity), do: :infinity
  defp timeout(deadline), do: max(deadline - now(), 0)

  defp now, do: System.monotonic_time(:millisecond)

  @doc """
  Sends `msg` to the actor `ref` names and returns nil without waiting.
  When the handler fails, or the message can't be delivered, the running
  actor gets `on_error` with the error appended, or the error is reported
  when `on_error` is nil.
  """
  def send(ref, msg, on_error) do
    {pid, gates} = reference!(ref, "send")
    message!(msg, "send's message")
    if on_error != nil, do: message!(on_error, "send's on_error")
    Cost.charge("send", 1)
    packed = pack(msg)
    on_error = on_error && pack(on_error)

    if node(pid) == node() and not Process.alive?(pid) do
      # Deliver the error as the target would have, so it arrives after
      # this turn.
      {kind, message} = Actor.down_error(:noproc)
      Actor.bounce(self(), on_error, Value.packed_error(kind, message), packed, Actor.context())
    else
      Kernel.send(pid, {:glebe_send, self(), packed, on_error, gates})
    end

    nil
  end

  @doc """
  Sends `msg` to the running actor, as a send with no on_error, when the
  actor `ref` names ends or can't be reached. Returns nil. The monitor is
  removed if the turn fails.

  The handler `msg` names may take one more argument than `msg` has. It
  then gets, last, an error map saying why the actor ended, as a caller
  of the actor would get: `"kind"` is `"memory"` when the actor passed its
  memory limit, `"cpu"` when a turn ran too long, `"stopped"` when it
  called `exit()`, got `(:stop,)` or lost its owner, was already gone, or
  its runtime shut down, `"disconnected"` when its node can't be reached,
  and `"internal"` for any other failure. A handler that takes exactly
  the arguments `msg` has gets no reason.
  """
  def monitor(ref, msg) do
    {pid, _gates} = reference!(ref, "monitor")
    message!(msg, "monitor's message")
    Cost.charge("monitor", 1)
    packed = pack(msg)
    Actor.add_monitor(Process.monitor(pid), packed)
    nil
  end

  @doc """
  Returns `(r, revoke)`: `r` reaches the same actor as `ref`, until
  `revoke` gets the message `(:revoke,)`. From then on every message
  through `r`, or a reference made from it, fails with `revoked`.
  """
  def revocable(ref) do
    case reference!(ref, "revocable") do
      {_pid, {:revoker, _}} ->
        raise_error(:type, "revocable takes a reference to an actor, not a revoker")

      {pid, gates} ->
        Cost.charge("revocable", 1)
        token = make_ref()
        {:tup, {{:ref, pid, [token | gates]}, {:ref, pid, {:revoker, token}}}, 2}
    end
  end

  @max_handlers 64

  @doc """
  Returns a reference to the same actor as `ref` that reaches only the
  handlers named in `names`, a list of 1 to #{@max_handlers} symbols. A
  message through it for any other handler raises `no_handler`, and so
  does one through a reference made from it, by `revocable` or by a
  native actor such as `Http.scope`. Revoking `ref` revokes it too.
  Raises `type` when `ref` is a control capability or a revoker, when
  `names` isn't such a list, or when `ref` is already narrowed and
  doesn't reach one of `names`, since narrowing never widens.
  """
  def narrow(ref, names) do
    gates =
      case reference!(ref, "narrow") do
        {_pid, {:revoker, _}} ->
          raise_error(:type, "narrow takes a reference to an actor, not a revoker")

        {_pid, gates} ->
          gates
      end

    if List.keymember?(gates, :control, 0),
      do: raise_error(:type, "narrow takes a reference to an actor, not a control capability")

    names = handler_names!(names)
    Cost.charge("narrow", 1)
    {:ref, pid, _} = ref

    case List.keyfind(gates, :only, 0) do
      nil ->
        {:ref, pid, [{:only, names} | gates]}

      {:only, reached} ->
        case names -- reached do
          [] ->
            {:ref, pid, List.keyreplace(gates, :only, 0, {:only, names})}

          [name | _] ->
            raise_error(
              :type,
              "this reference doesn't reach the handler #{name}, so it can't be narrowed to it"
            )
        end
    end
  end

  # Returns `names`, a guest list of symbols, as a sorted list of strings
  # without repeats. Raises `type` for anything else.
  defp handler_names!({:obj, id} = names) do
    items =
      if Heap.kind(Turn.heap(), id) == :list,
        do: Heap.list_items(Turn.heap(), id),
        else: names_error(names)

    if items == [] or length(items) > @max_handlers, do: names_error(names)

    items
    |> Enum.map(fn
      {:sym, name} -> name
      _ -> names_error(names)
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp handler_names!(names), do: names_error(names)

  defp names_error(names),
    do:
      raise_error(
        :type,
        "narrow takes a list of 1 to #{@max_handlers} handler names as symbols, such as [:get], not #{describe_value(names)}"
      )

  @doc """
  Returns a map that describes the definition `value`, or the definition
  of the actor the reference `value` reaches, as `Glebe.Describe` lays
  out. The actor described doesn't run. Raises `revoked` for a revoked
  reference and `stopped` for an actor that has ended.
  """
  def describe({:def, hash, index}), do: described(Describe.definition(hash, index))

  def describe({:ref, pid, gates}) when is_pid(pid) do
    if node(pid) != node(),
      do: raise_error(:internal, "describe of an actor on another node isn't available yet")

    case Describe.reference(pid, gates) do
      {:ok, description} -> described(description)
      {:error, :revoked} -> raise_error(:revoked, "this reference was revoked")
      {:error, :stopped} -> raise_error(:stopped, "the actor no longer exists")
    end
  end

  def describe(other),
    do:
      raise_error(
        :type,
        "describe takes a reference or a definition, not #{describe_value(other)}"
      )

  @doc """
  Returns a map from each name in `pairs`, a list of `(name, value)`
  pairs the checker builds from the locals in scope, to a map with the
  value's `"type"`. A reference's map also has `"definition"`, its
  definition's name, or nil when the actor has ended or the reference
  was revoked.
  """
  def bindings({:obj, id}) do
    pairs = Heap.list_items(Turn.heap(), id)
    Cost.charge("bindings", length(pairs))

    pairs
    |> Map.new(fn {:tup, {name, value}, _size} -> {name, name_entry(value)} end)
    |> guest()
  end

  defp name_entry({:ref, pid, gates} = value) when node(pid) == node(),
    do: %{"type" => type(value), "definition" => Describe.name(pid, gates)}

  defp name_entry(value), do: %{"type" => type(value)}

  defp type(value), do: Glebe.Builtins.Impl.call(nil, "type", [value])

  defp guest(term), do: Turn.alloc(&Value.from_elixir(term, &1))

  defp described(description) do
    Cost.charge("describe", values(description))
    guest(description)
  end

  # Returns the number of values in a description: each string, nil,
  # list and map.
  defp values(list) when is_list(list), do: Enum.reduce(list, 1, &(values(&1) + &2))

  defp values(map) when is_map(map),
    do: Enum.reduce(map, 1, fn {k, v}, n -> n + values(k) + values(v) end)

  defp values(_value), do: 1

  @doc """
  Ends the running actor once the turn returns. Returns nil. Raises
  `eval` in code run by `eval`, which would otherwise end its caller.
  """
  def exit do
    if Glebe.Eval.running?(), do: raise_error(:eval, "code run by eval can't call exit")
    Actor.request_exit()
    nil
  end

  defp pack(value) do
    max = Actor.context().limits.message
    {packed, _count} = Value.pack(value, Turn.heap(), max, &Cost.charge("message", &1))
    packed
  end

  defp reference!({:ref, pid, gates}, _what) when is_pid(pid), do: {pid, gates}

  defp reference!(other, what),
    do: raise_error(:type, "#{what} takes a reference, not #{describe_value(other)}")

  defp message!({:tup, elements, _} = msg, what) when tuple_size(elements) > 0 do
    case elem(elements, 0) do
      {:sym, _} -> :ok
      _ -> not_a_message(msg, what)
    end
  end

  defp message!(other, what), do: not_a_message(other, what)

  defp not_a_message(other, what) do
    raise_error(
      :type,
      "#{what} must be a tuple whose first element is a symbol, not #{Ops.show(other, Turn.heap(), limit: 200)}"
    )
  end

  defp describe_value(value), do: Ops.describe(value, Turn.heap())
end
