defmodule Glebe.Builtins do
  @moduledoc """
  The names Glebe provides without an import: global functions, and
  modules of functions on built-in types.

  Arities are lists of the argument counts a function accepts.
  """

  @modules %{
    "List" => %{
      "push" => [2],
      "pop" => [1],
      "insert" => [3],
      "remove_at" => [2],
      "len" => [1],
      "is_empty" => [1],
      "first" => [1],
      "last" => [1],
      "contains" => [2],
      "index_of" => [2],
      "sort" => [1, 2],
      "reverse" => [1],
      "slice" => [3],
      "concat" => [2],
      "from" => [1],
      "join" => [2],
      "map" => [2],
      "filter" => [2],
      "find" => [2],
      "any" => [2],
      "all" => [2],
      "count" => [2],
      "reduce" => [3],
      "sum" => [1],
      "enumerate" => [1]
    },
    "Map" => %{
      "get" => [2, 3],
      "has" => [2],
      "delete" => [2],
      "keys" => [1],
      "values" => [1],
      "items" => [1],
      "len" => [1],
      "is_empty" => [1],
      "merge" => [2],
      "from_items" => [1]
    },
    "String" => %{
      "len" => [1],
      "byte_len" => [1],
      "is_empty" => [1],
      "upper" => [1],
      "lower" => [1],
      "trim" => [1],
      "split" => [2],
      "contains" => [2],
      "starts_with" => [2],
      "ends_with" => [2],
      "replace" => [3],
      "slice" => [3],
      "repeat" => [2],
      "codes" => [1],
      "from_codes" => [1]
    },
    "Int" => %{
      "div" => [2],
      "and" => [2],
      "or" => [2],
      "xor" => [2],
      "shl" => [2],
      "shr" => [2]
    },
    "Bytes" => %{
      "len" => [1],
      "at" => [2],
      "slice" => [3],
      "from" => [1],
      "to_string" => [1],
      "to_list" => [1],
      "concat" => [1],
      "index_of" => [2, 3],
      "xor" => [2],
      "uint" => [3],
      "from_uint" => [2],
      "is_utf8" => [1],
      "to_hex" => [1],
      "from_hex" => [1],
      "to_base64" => [1],
      "from_base64" => [1],
      "to_base64url" => [1],
      "from_base64url" => [1],
      "hash" => [2],
      "hmac" => [3],
      "verify" => [4],
      "hmac_verify" => [4]
    },
    "URL" => %{
      "encode" => [1],
      "decode" => [1],
      "encode_form" => [1],
      "decode_form" => [1]
    },
    "Tuple" => %{"len" => [1]},
    "JSON" => %{"encode" => [1], "decode" => [1]}
  }

  @functions %{
    "spawn" => [1, 2],
    "spawn_at" => [2, 3],
    "call" => [2, 3],
    "send" => [3],
    "monitor" => [2],
    "revocable" => [1],
    "narrow" => [2],
    "describe" => [1],
    "bindings" => [0],
    "eval" => [2],
    "exit" => [0],
    "copy" => [1],
    "type" => [1],
    "inspect" => [1],
    "string" => [1],
    "int" => [1],
    "float" => [1],
    "min" => [2],
    "max" => [2]
  }

  # Global functions that act on other actors. A migration runs with no
  # references, so it can't use these.
  @effects ~w(spawn spawn_at call send monitor revocable narrow eval exit)

  @all Enum.sort(
         for(
           {module, functions} <- @modules,
           {name, arities} <- functions,
           arity <- arities,
           do: {module, name, arity}
         ) ++ for({name, arities} <- @functions, arity <- arities, do: {nil, name, arity})
       )

  @doc false
  # Returns the names of the global functions above.
  def effects, do: @effects

  @doc """
  Returns every built-in function as `{module, name, arity}`, sorted, with
  one entry per arity it accepts. The module of a global function is nil.
  """
  def all, do: @all

  @doc """
  Returns the arities of the global function `name`, or nil if there is
  none.
  """
  def function(name), do: Map.get(@functions, name)

  @doc """
  Returns true when `module` is a built-in module.
  """
  def module?(module), do: Map.has_key?(@modules, module)

  @doc """
  Returns the arities of `module`'s function `name`, or nil if there is
  none.
  """
  def function(module, name), do: @modules |> Map.get(module, %{}) |> Map.get(name)

  @doc """
  Returns true when the global function `name` acts on other actors.
  """
  def effect?(name), do: name in @effects
end
