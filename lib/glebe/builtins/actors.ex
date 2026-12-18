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
  alias Glebe.{Actor, Code, Cost, Ops, Turn, Value, Watchdog}

  @doc """
  Starts an actor from the definition `definition`, owned by the running
  actor and with its limits, and returns a reference to it.
  """
  def spawn({:def, hash, index}) do
    Cost.charge("spawn", 1)
    {name, _} = Enum.find(Code.fetch(hash).actors, fn {_, actor} -> actor.index == index end)
    context = %{Actor.context() | name: name}
    {:ref, Actor.spawn_actor(hash, context, self()), []}
  end

  def spawn(other), do: raise_error(:type, "spawn takes an actor definition, not #{describe(other)}")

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

      {:error, packed} ->
        throw({:glebe_raise, Turn.alloc(&Value.unpack(packed, &1))})

      {:down, reason} ->
        {kind, message} = Actor.down_error(reason)
        raise_error(kind, message)

      :timeout ->
        raise_error(:timeout, "the call's deadline passed before the reply")

      {:deadlock, path} ->
        names = Enum.map_join(path ++ [hd(path)], " -> ", fn {pid, name} -> "#{name} #{inspect(pid)}" end)
        raise_error(:deadlock, "this call closes a cycle of actors waiting on each other: #{names}")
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
        result

      {:DOWN, ^reply_to, :process, _, reason} ->
        {:down, reason}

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
      {:glebe_reply, ^reply_to, result} -> result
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
    do: raise_error(:type, "a deadline is a positive number of seconds, not #{describe(other)}")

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
      Actor.bounce(self(), on_error, Value.packed_error(kind, message), Actor.context())
    else
      Kernel.send(pid, {:glebe_send, self(), packed, on_error, gates})
    end

    nil
  end

  @doc "Ends the running actor once the turn returns. Returns nil."
  def exit do
    Actor.request_exit()
    nil
  end

  defp pack(value) do
    {packed, _count} = Value.pack(value, Turn.heap(), &Cost.charge("message", &1))
    packed
  end

  defp reference!({:ref, pid, gates}, _what) when is_pid(pid), do: {pid, gates}

  defp reference!(other, what),
    do: raise_error(:type, "#{what} takes a reference, not #{describe(other)}")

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

  defp describe(value), do: Ops.describe(value, Turn.heap())
end
