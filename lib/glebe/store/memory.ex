defmodule Glebe.Store.Memory do
  @moduledoc """
  A `Glebe.Store` backend that keeps values in the store's process.
  Values last until the store ends.
  """

  @behaviour Glebe.Store

  @impl true
  def open(_opts), do: {:ok, %{}}

  @impl true
  def get(map, key), do: Map.fetch(map, key)

  @impl true
  def put(map, key, value), do: Map.put(map, key, value)

  @impl true
  def delete(map, key), do: Map.delete(map, key)

  @impl true
  def keys(map, prefix), do: for(key <- Map.keys(map), String.starts_with?(key, prefix), do: key)
end
