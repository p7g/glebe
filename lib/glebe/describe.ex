defmodule Glebe.Describe do
  @moduledoc """
  Builds what the built-in `describe` returns, without running the actor
  it describes.

  A description is a map with string keys:

    * `"name"` - the definition's name, such as `"TaskList"`.
    * `"module"` - the path of the module that defines it, or for a
      native actor the path it declares (see `Glebe.Native`), which
      `docs` takes, or nil when it declares none.
    * `"doc"` - its doc comment, or nil.
    * `"handlers"` - a list with a map per handler, in source order, each
      with `"name"`, `"params"` (a list of names) and `"doc"`. Handlers
      whose names start with an underscore are left out, and so are
      those a narrowed reference doesn't reach.

  The process that starts an actor records the definition it runs in a
  node-wide table before the start returns, so a reference can be
  described as soon as it exists, and the census process
  (`Glebe.Census`) removes the entry when the actor ends. `describe`
  reads the table and, for revocation, the actor's process dictionary
  through `:erlang.process_info/2`, so it works while the actor runs a
  long turn.
  """

  alias Glebe.{Actor, Code, Native}

  @table :glebe_definitions

  @control %{
    "name" => "control",
    "module" => nil,
    "doc" =>
      "Controls an actor: stops it or changes its limits. Messages through it " <>
        "never reach the actor's own handlers.",
    "handlers" => [
      %{
        "name" => "stop",
        "params" => [],
        "doc" => "Ends the actor once it reaches this message, and its children with it."
      },
      %{
        "name" => "limits",
        "params" => ["limits"],
        "doc" =>
          "Sets the actor's \"fuel\", \"memory\" and \"actors\" limits, each at most " <>
            "what its owner had when it spawned the actor."
      }
    ]
  }

  @revoker %{
    "name" => "revoker",
    "module" => nil,
    "doc" => "Revokes the reference made with it by `revocable`.",
    "handlers" => [
      %{
        "name" => "revoke",
        "params" => [],
        "doc" => "Makes every message through the revoked reference fail with `revoked`."
      }
    ]
  }

  @doc false
  # Creates the table of definitions, owned by the calling process.
  def new_table, do: :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])

  @doc false
  # Records that `pid` runs `definition`: `{hash, name}` for a guest
  # actor, or `{:native, module}`. Call it before `Glebe.Census.watch/2`,
  # which removes the entry when `pid` ends.
  def record(pid, definition), do: :ets.insert(@table, {pid, definition})

  @doc false
  # Removes the entry of `pid`, which has ended.
  def forget(pid), do: :ets.delete(@table, pid)

  @doc false
  # Returns the pids of the live actors, guest and native, on this node.
  def pids, do: :ets.select(@table, [{{:"$1", :_}, [], [:"$1"]}])

  @doc """
  Returns the description of the definition at `index` in the module
  `hash`.
  """
  def definition(hash, index) do
    Enum.find_value(Code.fetch(hash).actors, fn {_name, d} ->
      d.index == index && d.description
    end)
  end

  @doc """
  Returns `{:ok, description}` for the local actor `pid` reached through
  a reference with `gates`, `{:error, :revoked}` when the reference was
  revoked, or `{:error, :stopped}` when the actor has ended.
  """
  def reference(pid, gates) do
    case {recorded(pid), Actor.revoked(pid)} do
      {nil, _} ->
        {:error, :stopped}

      {_, nil} ->
        {:error, :stopped}

      {definition, revoked} ->
        cond do
          match?({:revoker, _}, gates) -> {:ok, @revoker}
          Enum.any?(gates, &MapSet.member?(revoked, &1)) -> {:error, :revoked}
          # A native actor has no control capability, so a control gate can't name it.
          control?(gates) and match?({:native, _}, definition) -> {:error, :revoked}
          control?(gates) -> {:ok, @control}
          true -> {:ok, definition |> of() |> narrowed(gates)}
        end
    end
  end

  @doc """
  Returns the name `bindings` gives a reference's definition, or nil
  when the actor has ended or the reference was revoked.
  """
  def name(pid, gates) do
    case reference(pid, gates) do
      {:ok, description} -> description["name"]
      {:error, _} -> nil
    end
  end

  defp control?(gates), do: Enum.any?(gates, &match?({:control, _}, &1))

  # Keep only the handlers a narrowed reference reaches.
  defp narrowed(description, gates) do
    case List.keyfind(gates, :only, 0) do
      nil ->
        description

      {:only, names} ->
        Map.update!(description, "handlers", fn hs -> Enum.filter(hs, &(&1["name"] in names)) end)
    end
  end

  defp of({:native, module}), do: Native.description(module)
  defp of({hash, name}), do: Code.fetch(hash).actors[name].description

  # Returns the definition recorded for `pid`, or nil.
  defp recorded(pid) do
    case :ets.lookup(@table, pid) do
      [{^pid, definition}] -> definition
      [] -> nil
    end
  end
end
