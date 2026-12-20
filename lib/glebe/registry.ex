defmodule Glebe.Registry do
  @moduledoc """
  A native actor that gives guest code a runtime's registry (see
  `Glebe.Code.load/3`).

      {:ok, registry} = Glebe.Registry.start(rt)
  """

  use Glebe.Native,
    path: "glebe/registry",
    doc: """
    Maps module paths to the versions registered at them. Guest code
    reaches it through the functions of the library module
    glebe/registry.
    """,
    handlers: [
      {"lookup(name)", "Returns a registered definition; see `Registry.lookup`."},
      {"names()", "Returns the registered names; see `Registry.names`."},
      {"source(path)", "Returns a module's source text; see `Registry.source`."},
      {"load(sources)", "Loads code and moves names; see `Registry.load`."},
      {"read_only()", "Returns a read-only reference; see `Registry.read_only`."}
    ]

  alias Glebe.{Code, Native}

  @doc "Starts a registry for the runtime `rt`. Returns what `Glebe.Native.start/3` returns."
  def start(rt), do: Native.start(rt, __MODULE__, runtime: rt)

  @impl Native
  def init(opts), do: {:ok, %{runtime: Keyword.fetch!(opts, :runtime)}}

  # Definitions this actor returns are pinned to it until their reply has
  # gone, not held in its state.
  @impl Native
  def references(_state), do: nil

  @impl Native
  def handle_message({:lookup, name}, _from, state) when is_binary(name) do
    registry = Glebe.Runtime.registry(state.runtime)

    definition =
      with [_, path, actor] <- Regex.run(~r/^(.+)\.([^.]+)$/, name),
           {:ok, hash} <- Map.fetch(registry, path),
           %{^actor => %{index: index}} <- Code.fetch(hash).actors do
        Glebe.Value.definition(hash, index)
      else
        _ -> nil
      end

    {:reply, definition, state}
  end

  def handle_message({:names}, _from, state) do
    names =
      for {path, hash} <- Glebe.Runtime.registry(state.runtime),
          actor <- Map.keys(Code.fetch(hash).actors),
          do: "#{path}.#{actor}"

    {:reply, Enum.sort(names), state}
  end

  def handle_message({:source, path}, _from, state) when is_binary(path) do
    source =
      case Map.fetch(Glebe.Runtime.registry(state.runtime), path) do
        {:ok, hash} -> Code.fetch(hash).source
        :error -> nil
      end

    {:reply, source, state}
  end

  def handle_message({:source, _}, _from, state),
    do: {:error, type("(:source, path) takes a module path, a string"), state}

  def handle_message({:read_only}, _from, state),
    do: {:reply, Native.facet_ref(:read_only), state}

  def handle_message({:load, sources}, from, state) do
    if Native.facet(from) == :read_only,
      do: {:error, no_handler(from), state},
      else: load(sources, state.runtime, true, state)
  end

  def handle_message({:lookup, _}, _from, state),
    do: {:error, type("(:lookup, name) takes a definition name, a string"), state}

  def handle_message(_message, from, state), do: {:error, no_handler(from), state}

  @impl Native
  def handle_info({:glebe_release, versions}, state) do
    Code.release(versions)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @doc false
  # Loads `sources` into the runtime `rt`, moving names if `register?`,
  # and returns a native reply. Shared with `Glebe.CodeLoader`, whose
  # `handle_info/2` must release versions as this module's does.
  def load(sources, rt, register?, state) do
    with :ok <- sources!(sources),
         {:ok, versions} <- Code.load(rt, sources, register: register?, hold: self()) do
      # Keep the versions pinned to this process until the reply is sent:
      # the loop sends it before it takes the next message.
      send(self(), {:glebe_release, versions})
      {:reply, definitions(versions), state}
    else
      {:error, %{"kind" => _} = error} -> {:error, error, state}
      {:error, issues} -> {:error, eval_error(issues), state}
    end
  end

  # Returns :ok when `sources` maps strings to strings.
  defp sources!(sources) when is_map(sources) do
    if Enum.all?(sources, fn {k, v} -> is_binary(k) and is_binary(v) end),
      do: :ok,
      else: {:error, type("a load takes a map from module path to source text, both strings")}
  end

  defp sources!(_), do: {:error, type("a load takes a map from module path to source text")}

  # Returns a map from definition name to definition for the modules at
  # `versions` outside the standard library.
  defp definitions(versions) do
    for {path, hash} <- versions,
        not Glebe.Library.library?(path),
        {actor, %{index: index}} <- Code.fetch(hash).actors,
        into: %{},
        do: {"#{path}.#{actor}", Glebe.Value.definition(hash, index)}
  end

  @doc false
  # Returns the `eval` error map for a load that failed with `issues`.
  def eval_error(issues) do
    shown =
      issues
      |> Enum.take(3)
      |> Enum.map_join("; ", fn i ->
        "#{i.module}, line #{i.line}, column #{i.column}: #{i.message}"
      end)

    more = if length(issues) > 3, do: "; and #{length(issues) - 3} more", else: ""

    %{
      "kind" => "eval",
      "message" => "the code doesn't check: " <> shown <> more,
      "issues" =>
        Enum.map(issues, fn i ->
          %{"module" => i.module, "line" => i.line, "column" => i.column, "message" => i.message}
        end)
    }
  end

  defp no_handler(from) do
    message =
      if Native.facet(from) == :read_only,
        do: "a read-only registry takes (:lookup, name), (:names,) and (:source, path)",
        else:
          "a registry takes (:lookup, name), (:names,), (:source, path), (:load, sources) and (:read_only,)"

    %{"kind" => "no_handler", "message" => message}
  end

  defp type(message), do: %{"kind" => "type", "message" => message}
end
