defmodule Glebe do
  @moduledoc """
  An interpreter for Glebe: an actor language with object-capability
  security, run on the BEAM.
  """

  alias Glebe.{Check, Code, Compile}

  @doc """
  Checks and compiles `sources`, a map from each module's path to its
  source text, and registers the compiled modules so any process can run
  them. `opts` go to `Glebe.Compile.run/2`.

  Returns `{:ok, modules}`, a map from path to `Glebe.Code.Module`, or
  `{:error, errors}` as `Glebe.Check.run/1` returns them.
  """
  def load(sources, opts \\ []) do
    with {:ok, checked} <- Check.run(sources) do
      modules = Compile.run(checked, opts)
      Enum.each(modules, fn {_path, module} -> Code.register(module) end)
      {:ok, modules}
    end
  end
end
