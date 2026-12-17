defmodule Experiments.Builtins do
  @moduledoc """
  The names the language provides without an import.

  Operations on built-in types are defined once, by type. A variant with
  methods offers them as methods (`xs.push(4)`); a variant with functions
  offers them as module functions (`List.push(xs, 4)`). Arities below count
  the receiver.
  """

  @types %{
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
      "merge" => [2]
    },
    "String" => %{
      "len" => [1],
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
      "repeat" => [2]
    },
    "Tuple" => %{"len" => [1]}
  }

  # Modules every variant has, because their functions have no receiver.
  @modules %{"JSON" => %{"encode" => [1], "decode" => [1]}}

  # Functions every variant has. `{:min, n}` means n or more arguments.
  @functions %{
    "spawn" => {:min, 1},
    "spawn_at" => {:min, 2},
    "call" => [2, 3],
    "send" => [3],
    "monitor" => [2],
    "revocable" => [1],
    "describe" => [1],
    "exit" => [0],
    "copy" => [1],
    "type" => [1],
    "inspect" => [1],
    "string" => [1],
    "int" => [1],
    "float" => [1],
    "min" => {:min, 2},
    "max" => {:min, 2}
  }

  @doc """
  Returns the global functions: a map from name to arity spec, where a spec
  is a list of allowed arities or `{:min, n}`.
  """
  def functions, do: @functions

  @doc """
  Returns the modules `variant` provides: a map from module name to a map
  from function name to arity spec.
  """
  def modules(%{calls: :functions}), do: Map.merge(@types, @modules)
  def modules(%{calls: :methods}), do: @modules

  @doc """
  Returns the methods `variant` provides: a map from method name to the
  allowed arities, not counting the receiver. Empty for a variant without
  methods.
  """
  def methods(%{calls: :functions}), do: %{}

  def methods(%{calls: :methods}) do
    for {_type, fns} <- @types, {name, arities} <- fns, reduce: %{} do
      acc ->
        Map.update(
          acc,
          name,
          Enum.map(arities, &(&1 - 1)),
          &Enum.uniq(&1 ++ Enum.map(arities, fn a -> a - 1 end))
        )
    end
  end

  @doc """
  Returns the type modules that define an operation named `name`, such as
  `["List", "String"]` for `"len"`. Used to suggest the other variant's form.
  """
  def types_with(name) do
    for {type, fns} <- @types, Map.has_key?(fns, name), do: type
  end

  @doc """
  Returns true when `count` arguments satisfy the arity spec `spec`.
  """
  def arity_ok?({:min, n}, count), do: count >= n
  def arity_ok?(arities, count), do: count in arities
end
