defmodule Glebe.Random do
  @moduledoc """
  A native actor that returns random values. It is kept out of the
  built-ins so that a turn's result depends only on its messages and
  replies, and turns can be replayed.

      {:ok, random} = Glebe.Random.start(rt)

  Guest code sends it these messages, or calls the functions of the
  library module `glebe/random`, which send them:

    * `(:int, low, high)` - returns an integer from `low` to `high`,
      both included.
    * `(:float,)` - returns a float from 0.0 up to but not including 1.0.
    * `(:bytes, n)` - returns a list of `n` integers from 0 to 255, at
      most 65,536 of them. A list, since a string must be valid UTF-8.

  Without a seed, `:bytes` comes from `:crypto.strong_rand_bytes/1`, so
  it can make tokens. With the option `seed: integer`, every value comes
  from `:rand` seeded with it, so the same seed gives the same values in
  the same order, which tests can use.
  """

  @behaviour Glebe.Native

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
  def describe do
    %{
      "name" => "Random",
      "doc" => "Returns random values. The module glebe/random wraps these messages.",
      "handlers" => [
        %{
          "name" => "int",
          "params" => ["low", "high"],
          "doc" => "Returns an integer from `low` to `high`, both included."
        },
        %{
          "name" => "float",
          "params" => [],
          "doc" => "Returns a float from 0.0 up to but not including 1.0."
        },
        %{
          "name" => "bytes",
          "params" => ["n"],
          "doc" => "Returns a list of `n` integers from 0 to 255."
        }
      ]
    }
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
    {:reply, :binary.bin_to_list(bytes), %{state | rand: rand}}
  end

  def handle_message({:bytes, n}, _from, state)
      when is_integer(n) and n >= 0 and n <= @max_bytes do
    {:reply, :binary.bin_to_list(:crypto.strong_rand_bytes(n)), state}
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
