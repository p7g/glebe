defmodule Glebe.Store do
  @moduledoc """
  A native actor that keeps values by key, over a backend that holds
  them.

      {:ok, store} = Glebe.Store.start(rt, Glebe.Store.DETS, path: "data/app.dets")

  A backend is a module with the callbacks below. It runs in the store's
  process, so it needs no locking of its own.
  """

  use Glebe.Native,
    path: "glebe/store",
    doc: """
    Keeps values by string key, and outlives restarts when the host's
    backend does. Guest code reaches it through the functions of the
    library module glebe/store.
    """,
    handlers: [
      {"get(key)", "Returns the value under `key`; see `Store.get`."},
      {"put(key, value)", "Stores a value; see `Store.put`."},
      {"delete(key)", "Removes a key; see `Store.delete`."},
      {"keys(prefix?)", "Returns the keys; see `Store.keys` and `Store.keys_under`."},
      {"scope(prefix)", "Returns a reference to part of the store; see `Store.scope`."}
    ]

  alias Glebe.Native

  @doc """
  Opens the backend with `opts` and returns `{:ok, handle}`, or
  `{:error, error}` with an error map.
  """
  @callback open(opts :: keyword()) :: {:ok, term()} | {:error, Native.error()}

  @doc "Returns `{:ok, value}` for `key`, or `:error` when nothing is stored."
  @callback get(handle :: term(), key :: String.t()) :: {:ok, term()} | :error

  @doc "Stores `value` under `key` and returns the handle."
  @callback put(handle :: term(), key :: String.t(), value :: term()) :: term()

  @doc "Removes `key` and returns the handle."
  @callback delete(handle :: term(), key :: String.t()) :: term()

  @doc "Returns every key that starts with `prefix`, in any order."
  @callback keys(handle :: term(), prefix :: String.t()) :: [String.t()]

  @doc """
  Starts a store over `backend`, opened with `opts`, as a native actor in
  the runtime `rt`. Returns what `Glebe.Native.start/3` returns.
  """
  def start(rt, backend, opts \\ []) do
    Native.start(rt, __MODULE__, backend: backend, backend_opts: opts)
  end

  @impl Native
  def init(opts) do
    backend = Keyword.fetch!(opts, :backend)

    with {:ok, handle} <- backend.open(Keyword.get(opts, :backend_opts, [])) do
      {:ok, %{backend: backend, handle: handle}}
    end
  end

  # A store refuses functions and definitions, so its data never refers
  # to code.
  @impl Native
  def references(_state), do: nil

  @impl Native
  def handle_message(message, from, state) do
    scope = Native.facet(from) || ""

    case message do
      {:get, key} when is_binary(key) ->
        case state.backend.get(state.handle, scope <> key) do
          {:ok, value} -> {:reply, value, state}
          :error -> {:reply, nil, state}
        end

      {:put, key, value} when is_binary(key) ->
        case storable(value) do
          :ok ->
            {:reply, nil, %{state | handle: state.backend.put(state.handle, scope <> key, value)}}

          {:error, error} ->
            {:error, error, state}
        end

      {:delete, key} when is_binary(key) ->
        {:reply, nil, %{state | handle: state.backend.delete(state.handle, scope <> key)}}

      {:keys} ->
        {:reply, keys(state, scope), state}

      {:keys, prefix} when is_binary(prefix) ->
        {:reply, keys(state, scope <> prefix) |> Enum.map(&(prefix <> &1)), state}

      {:scope, prefix} when is_binary(prefix) ->
        {:reply, Native.facet_ref(scope <> prefix), state}

      {name, _} when name in [:get, :delete, :scope, :keys] ->
        {:error, type("a key or prefix must be a string"), state}

      {:put, _, _} ->
        {:error, type("a key must be a string"), state}

      _ ->
        {:error,
         %{
           "kind" => "no_handler",
           "message" =>
             "a store takes (:get, key), (:put, key, value), (:delete, key), " <>
               "(:keys,), (:keys, prefix) and (:scope, prefix)"
         }, state}
    end
  end

  # Returns the keys under `prefix`, sorted, with `prefix` removed.
  defp keys(state, prefix) do
    state.backend.keys(state.handle, prefix)
    |> Enum.map(&binary_part(&1, byte_size(prefix), byte_size(&1) - byte_size(prefix)))
    |> Enum.sort()
  end

  defp storable(%Glebe.Ref{}), do: refuse("a reference")
  defp storable(%Glebe.Value.Opaque{}), do: refuse("a function or actor definition")
  defp storable(%Glebe.Secret{}), do: refuse("a secret")
  defp storable(%Glebe.Value.Symbol{}), do: :ok
  defp storable(list) when is_list(list), do: all(list)
  defp storable(tuple) when is_tuple(tuple), do: all(Tuple.to_list(tuple))

  defp storable(map) when is_map(map) and not is_struct(map),
    do: all(Enum.flat_map(map, fn {k, v} -> [k, v] end))

  defp storable(_value), do: :ok

  defp all(values) do
    Enum.find_value(values, :ok, fn value ->
      case storable(value) do
        :ok -> nil
        error -> error
      end
    end)
  end

  defp refuse(what) do
    {:error,
     %{
       "kind" => "bad_value",
       "message" => "a store can't keep #{what}, which means nothing after a restart"
     }}
  end

  defp type(message), do: %{"kind" => "type", "message" => message}
end
