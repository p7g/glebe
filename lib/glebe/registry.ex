defmodule Glebe.Registry do
  @moduledoc """
  A native actor that gives guest code a runtime's registry (see
  `Glebe.Code.load/3`).

      {:ok, registry} = Glebe.Registry.start(rt)

  Guest code sends it these messages, or calls the functions of the
  library module `glebe/registry`, which send them:

    * `(:lookup, name)` - returns the definition `name`, a module path, a
      dot and an actor name, at its registered version, or nil.
    * `(:names,)` - returns the names of the registered definitions,
      sorted.
    * `(:source, path)` - returns the source text of the module
      registered at `path`, or of the standard library module `path`,
      such as `glebe/http`, or nil. `glebe/builtins` returns the doc
      comments of the global functions, and `glebe/builtins/bytes` those
      of the built-in module `Bytes`, and so on for each module, as
      `Glebe.Builtins.source/1` renders them.
    * `(:load, sources)` - loads `sources`, a map from module path to
      source text, as `Glebe.Code.load/3` does, and moves the registry's
      names. Returns a map from definition name to definition for every
      module compiled. Raises `eval` for code that doesn't check, with
      the problems in its `"issues"` list.
    * `(:read_only,)` - returns a reference to the same registry that
      takes only `:lookup`, `:names` and `:source`.

  Looking up code grants no authority, since a module acts only on the
  references passed to it. Moving names does: it changes what every
  later lookup, spawn by name and upgrade gets.
  """

  @behaviour Glebe.Native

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
  def describe do
    %{
      "name" => "Registry",
      "doc" =>
        "Maps module paths to versions. The module glebe/registry wraps these messages. " <>
          "A read-only registry takes only lookup, names and source.",
      "handlers" => [
        %{
          "name" => "lookup",
          "params" => ["name"],
          "doc" => "Returns the registered definition `name`, such as \"tasks.TaskList\", or nil."
        },
        %{
          "name" => "names",
          "params" => [],
          "doc" => "Returns the registered definition names, sorted."
        },
        %{
          "name" => "source",
          "params" => ["path"],
          "doc" =>
            "Returns the source text of the module registered at `path`, or of the " <>
              "standard library module `path`, or nil. \"glebe/builtins\" and " <>
              "\"glebe/builtins/bytes\", say, return the built-ins' doc comments."
        },
        %{
          "name" => "load",
          "params" => ["sources"],
          "doc" =>
            "Loads `sources`, a map from module path to source text, and moves the names. " <>
              "Returns a map from definition name to definition."
        },
        %{
          "name" => "read_only",
          "params" => [],
          "doc" =>
            "Returns a reference to this registry that takes only lookup, names and source."
        }
      ]
    }
  end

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
        # Library modules aren't registered, and their paths can't be.
        :error -> Glebe.Library.sources()[path] || Glebe.Builtins.source(path)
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
