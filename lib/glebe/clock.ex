defmodule Glebe.Clock do
  @moduledoc """
  A native actor that tells the time and sends messages later.

      {:ok, clock} = Glebe.Clock.start(rt)

  Guest code sends it these messages, or calls the functions of the
  library module `glebe/clock`, which send them:

    * `(:now,)` - returns the seconds since the Unix epoch, as a float
      with microsecond precision, from the node's system clock.
    * `(:after, seconds, target, msg, on_error)` - sends `msg` to the
      reference `target` once `seconds` have passed, and returns nil at
      once. The message is sent as if `target` had sent it to itself, so
      a failure brings `on_error`, with the error appended, back to
      `target`; with `on_error` nil, it goes to the runtime's `on_error`.
      `seconds` is a number from 0 to about 49 days.

  Messages waiting to be sent are lost if the clock ends.
  """

  @behaviour Glebe.Native

  alias Glebe.{Actor, Native, Ref}

  # `Process.send_after/3` takes at most this many milliseconds.
  @max_ms 4_294_967_295

  @doc "Starts a clock in the runtime `rt`. Returns what `Glebe.Native.start/3` returns."
  def start(rt), do: Native.start(rt, __MODULE__, max: Glebe.Runtime.limits(rt).message)

  @impl Native
  def init(opts),
    do: {:ok, %{max: Keyword.get(opts, :max, Actor.defaults().message), pending: %{}}}

  # Keep each pending message in the state, where a collection pass can
  # find the code it refers to, and give the timer only its key.
  @impl Native
  def references(state), do: state.pending

  @impl Native
  def describe do
    %{
      "name" => "Clock",
      "doc" =>
        "Tells the time and sends messages later. The module glebe/clock wraps these messages.",
      "handlers" => [
        %{
          "name" => "now",
          "params" => [],
          "doc" => "Returns the seconds since the Unix epoch, as a float."
        },
        %{
          "name" => "after",
          "params" => ["seconds", "target", "msg", "on_error"],
          "doc" =>
            "Sends `msg` to `target` once `seconds` have passed, as if `target` had sent it " <>
              "to itself. A failure brings `on_error` back to `target`."
        }
      ]
    }
  end

  @impl Native
  def handle_message({:now}, _from, state) do
    {:reply, System.os_time(:microsecond) / 1_000_000, state}
  end

  def handle_message({:after, seconds, %Ref{} = target, msg, on_error}, _from, state)
      when is_number(seconds) and seconds >= 0 and is_tuple(msg) and
             (is_tuple(on_error) or is_nil(on_error)) do
    ms = round(seconds * 1000)

    if ms > @max_ms do
      {:error, type("a clock waits at most #{div(@max_ms, 1000)} seconds"), state}
    else
      key = make_ref()
      Process.send_after(self(), {:glebe_clock, key}, ms)
      {:reply, nil, put_in(state.pending[key], {target, msg, on_error})}
    end
  end

  def handle_message({:after, _, _, _, _}, _from, state) do
    {:error,
     type(
       "(:after, seconds, target, msg, on_error) takes a number of seconds, a reference and messages"
     ), state}
  end

  def handle_message(_message, _from, state) do
    {:error,
     %{
       "kind" => "no_handler",
       "message" => "a clock takes (:now,) and (:after, seconds, target, msg, on_error)"
     }, state}
  end

  @impl Native
  def handle_info({:glebe_clock, key}, state) do
    {{target, msg, on_error}, pending} = Map.pop!(state.pending, key)
    # The messages were checked when they came in, so this can't fail.
    :ok = Actor.send_message(target, msg, on_error: on_error, from: target.pid, max: state.max)
    {:noreply, %{state | pending: pending}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp type(message), do: %{"kind" => "type", "message" => message}
end
