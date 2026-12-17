defmodule Glebe.Check.Module do
  @moduledoc """
  A checked module: its definitions with every name resolved, and its
  version hash.

    * `:name` - the module's path, as `import` names it.
    * `:hash` - the version hash (see `Glebe.Version`).
    * `:imports` - a map from each alias the module uses to the path it
      names.
    * `:constants` - `Glebe.Check.Function` structs in source order, one
      per constant. Each takes no parameters and returns the constant's
      value.
    * `:functions` - `Glebe.Check.Function` structs in source order.
    * `:actors` - `Glebe.Check.Actor` structs in source order.
  """

  defstruct [:name, :hash, imports: %{}, constants: [], functions: [], actors: []]
end
