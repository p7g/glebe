defmodule Glebe.Check.Function do
  @moduledoc """
  A checked function, helper, handler or migration.

    * `:name` - its name, or for a migration the schema version it
      migrates from.
    * `:params` - the local ids of its parameters.
    * `:body` - its statements, with names resolved as `Glebe.Check`
      describes.
    * `:locals` - a map from each local id to the name it was declared
      with. Ids run from 0 and are unique within the function, including
      the lambdas inside it.
    * `:boxed` - the ids of locals that a lambda captures. They need a
      box, so the lambda and the scope that declared them share
      assignments.
    * `:doc` - the doc comment of a module function, helper or handler,
      or nil.
  """

  defstruct [:name, :pos, :doc, params: [], body: [], locals: %{}, boxed: MapSet.new()]
end
