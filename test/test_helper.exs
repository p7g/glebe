defmodule Glebe.TestHelpers do
  @moduledoc false

  # Returns `term` with every position `{line, column}` replaced by its
  # line, so tests can spell trees compactly. Tests of columns read
  # positions directly.
  def lines(%MapSet{} = set), do: set
  def lines(%module{} = struct), do: struct(module, lines(Map.from_struct(struct)))

  def lines(map) when is_map(map) do
    Map.new(map, fn
      {:pos, {line, _column}} -> {:pos, line}
      {k, v} -> {k, lines(v)}
    end)
  end

  def lines(list) when is_list(list), do: Enum.map(list, &lines/1)

  def lines(tuple) when is_tuple(tuple) do
    case Tuple.to_list(tuple) do
      [tag, {line, column} | rest]
      when (is_atom(tag) or is_binary(tag)) and is_integer(line) and is_integer(column) ->
        List.to_tuple([tag, line | Enum.map(rest, &lines/1)])

      items ->
        items |> Enum.map(&lines/1) |> List.to_tuple()
    end
  end

  def lines(other), do: other
end

defmodule Glebe.TestRun do
  @moduledoc false

  # Runs Glebe code in a turn and returns its result as Elixir terms.

  alias Glebe.{Code, Turn, Value}

  @budget 1_000_000

  # Loads `source` as module "main" and calls its function `name` with
  # `args`, converted from Elixir. Returns `{:ok, value}` or
  # `{:error, error}`.
  def call(source, name, args \\ [], budget \\ @budget) do
    module = load!(source)
    index = Map.fetch!(module.functions, name)

    turn({}, budget, fn -> Code.call(module.hash, index, Enum.map(args, &from/1)) end)
    |> result()
  end

  # Loads `source`, starts actor `actor` by running its field
  # initializers, then runs `handler` with `args`. Returns
  # `{:ok, value, fields}` with the fields as a map from name to value, or
  # `{:error, error}`.
  def handle(source, actor, handler, args \\ []) do
    module = load!(source)
    definition = Map.fetch!(module.actors, actor)
    empty = List.to_tuple(Enum.map(definition.fields, fn _ -> nil end))

    init = fn ->
      definition.fields
      |> Enum.with_index()
      |> Enum.each(fn {entry, i} -> Turn.set_field(i, Code.call(module.hash, entry, [])) end)
    end

    {:ok, _, fields, _} = Turn.run(empty, @budget, init)
    index = Map.fetch!(definition.handlers, handler)

    run = fn ->
      value = Code.call(module.hash, index, Enum.map(args, &from/1))
      fields = Turn.field_values()

      {Value.to_elixir(value),
       definition.field_names
       |> Enum.zip(Tuple.to_list(fields))
       |> Map.new(fn {name, v} -> {name, Value.to_elixir(v)} end)}
    end

    case Turn.run(fields, @budget, run) do
      {:ok, {value, fields}, _, _} -> {:ok, value, fields}
      {:error, error, _} -> {:error, error}
    end
  end

  # Like `call/4`, but returns `{:ok, value, fuel}` with the fuel used.
  def fuel(source, name, args \\ []) do
    module = load!(source)
    index = Map.fetch!(module.functions, name)

    case turn({}, @budget, fn -> Code.call(module.hash, index, Enum.map(args, &from/1)) end) do
      {:ok, value, _, fuel} -> {:ok, value, fuel}
      other -> other
    end
  end

  defp load!(source) do
    case Glebe.load(%{"main" => source}) do
      {:ok, modules} -> modules["main"]
      {:error, errors} -> raise "Glebe check failed: #{inspect(errors)}"
    end
  end

  defp turn(fields, budget, fun) do
    Turn.run(fields, budget, fn -> Value.to_elixir(fun.()) end)
  end

  defp result({:ok, value, _, _}), do: {:ok, value}
  defp result({:error, error, _}), do: {:error, error}

  defp from(term), do: Turn.alloc(Value.from_elixir(term))
end

# Collect code only when a test asks. Tests run turns in their own
# processes, which no collection pass can search.
Application.put_env(:glebe, :collect_code_after, :never)

# Run the tests of the operating system sandbox only where one exists,
# and those of one platform's sandbox only on that platform.
sandbox_exclusions =
  case :os.type() do
    {:unix, :darwin} ->
      [:linux | if(File.exists?("/usr/bin/sandbox-exec"), do: [], else: [:sandbox])]

    {:unix, :linux} ->
      if System.find_executable("bwrap"), do: [], else: [:sandbox, :linux]

    _ ->
      [:sandbox, :linux]
  end

ExUnit.start(exclude: sandbox_exclusions)
