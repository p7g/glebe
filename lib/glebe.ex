defmodule Glebe do
  @moduledoc """
  An interpreter for Glebe: an actor language with object-capability
  security, run on the BEAM.
  """

  alias Glebe.{Check, Code, Compile, Library}

  @doc """
  Checks and compiles `sources`, a map from each module's path to its
  source text, and registers the compiled modules so any process can run
  them. They stay registered until the node stops; use a runtime
  (`Glebe.Code.load/3`) for code that should be collected once nothing
  uses it. `opts` go to `Glebe.Compile.run/2`.

  Returns `{:ok, modules}`, a map from path to `Glebe.Code.Module`, or
  `{:error, errors}` as `Glebe.Check.run/1` returns them.
  """
  def load(sources, opts \\ []) do
    with {:ok, modules} <- compile(sources, opts) do
      Enum.each(modules, fn {_path, module} -> Code.register(module, :host) end)
      {:ok, modules}
    end
  end

  @doc false
  # Checks and compiles `sources` as `load/2` does, without registering
  # the modules.
  def compile(sources, opts \\ []) do
    with {:ok, checked} <- Check.run(sources),
         do: {:ok, with_sources(Compile.run(checked, opts), sources)}
  end

  @doc false
  # Sets the source of each of the compiled `modules`, from `sources` or
  # the standard library.
  def with_sources(modules, sources) do
    Map.new(modules, fn {path, module} ->
      {path, %{module | source: Map.get_lazy(sources, path, fn -> Library.sources()[path] end)}}
    end)
  end
end
