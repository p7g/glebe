defmodule Glebe.Check.Actor do
  @moduledoc """
  A checked actor definition.

    * `:fields` - `Glebe.Check.Function` structs in declaration order, one
      per field, named by the field. Each takes no parameters and returns
      the field's initial value. A field's position in this list is the
      index `{:field, pos, name, index}` nodes refer to.
    * `:version` - the schema version, 1 when the actor declares none.
    * `:migrations` - `Glebe.Check.Function` structs, one per `migrate`,
      named by the version they migrate from.
    * `:helpers` - `fn` members, as `Glebe.Check.Function` structs.
    * `:handlers` - `on` members, as `Glebe.Check.Function` structs.
    * `:doc` - the actor's doc comment, or nil.
  """

  defstruct [:name, :pos, :doc, version: 1, fields: [], migrations: [], helpers: [], handlers: []]
end
