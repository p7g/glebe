defmodule Glebe.Store.DETS do
  @moduledoc """
  A `Glebe.Store` backend that keeps values in a DETS file, so they last
  across restarts.

  Takes the option `:path`, the file to open or create. DETS closes the
  file when the store ends. It writes changes to disk at least every
  three minutes and when the file closes, so a crash of the whole node
  can lose the writes since the last save. `:keys` reads every key in
  the file.
  """

  @behaviour Glebe.Store

  @impl true
  def open(opts) do
    path = Keyword.fetch!(opts, :path)
    File.mkdir_p!(Path.dirname(path))

    case :dets.open_file({__MODULE__, path}, file: String.to_charlist(path), type: :set) do
      {:ok, table} ->
        {:ok, table}

      {:error, reason} ->
        {:error,
         %{"kind" => "store_failed", "message" => "can't open #{path}: #{inspect(reason)}"}}
    end
  end

  @impl true
  def get(table, key) do
    case :dets.lookup(table, key) do
      [{^key, value}] -> {:ok, value}
      [] -> :error
    end
  end

  @impl true
  def put(table, key, value) do
    :ok = :dets.insert(table, {key, value})
    table
  end

  @impl true
  def delete(table, key) do
    :ok = :dets.delete(table, key)
    table
  end

  @impl true
  def keys(table, prefix) do
    :dets.foldl(
      fn {key, _value}, keys ->
        if String.starts_with?(key, prefix), do: [key | keys], else: keys
      end,
      [],
      table
    )
  end
end
