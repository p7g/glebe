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
  """
  def call(ref, msg) do
    {pid, gates} = reference!(ref, "call")
    message!(msg, "call's message")

    if pid == self() do
      raise_error(:deadlock, "an actor can't call itself; call a helper fn instead")
    end

    Cost.charge("call", 1)
    packed = pack(msg)
    reply_to = :erlang.monitor(:process, pid, alias: :reply_demonitor)
    send(pid, {:glebe_call, reply_to, packed, :infinity, gates})
    Watchdog.pause()

    result =
      receive do
        {:glebe_reply, ^reply_to, result} -> result
        {:DOWN, ^reply_to, :process, _, reason} -> {:down, reason}
      end

    Watchdog.resume()

    case result do
      {:ok, packed} ->
        Turn.alloc(&Value.unpack(packed, &1))

      {:error, packed} ->
        throw({:glebe_raise, Turn.alloc(&Value.unpack(packed, &1))})

      {:down, reason} ->
        {kind, message} = Actor.down_error(reason)
        raise_error(kind, message)
    end
  end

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
