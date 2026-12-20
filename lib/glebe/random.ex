defmodule Glebe.Random do
  @moduledoc """
  A native actor that returns random values. It is kept out of the
  built-ins so that a turn's result depends only on its messages and
  replies, and turns can be replayed.

      {:ok, random} = Glebe.Random.start(rt)

  Without a seed, `:bytes` comes from `:crypto.strong_rand_bytes/1`, so
  it can make tokens. With the option `seed: integer`, every value comes
  from `:rand` seeded with it, so the same seed gives the same values in
  the same order, which tests can use.
  """

  use Glebe.Native,
    path: "glebe/random",
    doc: """
    Returns random values. The library module glebe/random wraps these
    messages. Unless the host seeded it for tests, its bytes come from a
    cryptographically strong source, so they can make tokens.
    """,
    handlers: [
      {"int(low, high)",
       """
       Returns an integer from `low` to `high`, both included. Raises
       `type` unless both are integers with `low <= high`.
       """},
      {"float()", "Returns a float from 0.0 up to but not including 1.0."},
      {"bytes(n)",
       """
       Returns `n` random bytes, at most 65,536, as a bytes value.
       Raises `type` for any other `n`.
       """}
    ]

  alias Glebe.Native

  @max_bytes 65_536

  @doc """
  Starts a random source in the runtime `rt`, with the option `:seed`.
  Returns what `Glebe.Native.start/3` returns.
  """
  def start(rt, opts \\ []), do: Native.start(rt, __MODULE__, opts)

  @impl Native
  def init(opts) do
    case Keyword.fetch(opts, :seed) do
      {:ok, seed} when is_integer(seed) ->
        {:ok, %{rand: :rand.seed_s(:exsss, seed), seeded: true}}

      :error ->
        {:ok, %{rand: :rand.seed_s(:exsss), seeded: false}}
    end
  end

  @impl Native
  def handle_message({:int, low, high}, _from, state)
      when is_integer(low) and is_integer(high) and low <= high do
    {n, rand} = :rand.uniform_s(high - low + 1, state.rand)
    {:reply, low + n - 1, %{state | rand: rand}}
  end

  def handle_message({:int, _, _}, _from, state),
    do: {:error, type("(:int, low, high) takes two integers with low <= high"), state}

  def handle_message({:float}, _from, state) do
    {x, rand} = :rand.uniform_s(state.rand)
    {:reply, x, %{state | rand: rand}}
  end

  def handle_message({:bytes, n}, _from, %{seeded: true} = state)
      when is_integer(n) and n >= 0 and n <= @max_bytes do
    {bytes, rand} = :rand.bytes_s(n, state.rand)
    {:reply, %Glebe.Bytes{data: bytes}, %{state | rand: rand}}
  end

  def handle_message({:bytes, n}, _from, state)
      when is_integer(n) and n >= 0 and n <= @max_bytes do
    {:reply, %Glebe.Bytes{data: :crypto.strong_rand_bytes(n)}, state}
  end

  def handle_message({:bytes, _}, _from, state),
    do: {:error, type("(:bytes, n) takes an integer from 0 to #{@max_bytes}"), state}

  def handle_message(_message, _from, state) do
    {:error,
     %{
       "kind" => "no_handler",
       "message" => "a random source takes (:int, low, high), (:float,) and (:bytes, n)"
     }, state}
  end

  defp type(message), do: %{"kind" => "type", "message" => message}
end
