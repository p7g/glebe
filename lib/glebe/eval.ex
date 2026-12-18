defmodule Glebe.Eval do
  @moduledoc """
  Runs the built-in `eval(source, bindings)` inside a turn.

  `source` is a block of statements. Its free names are the keys of the
  map `bindings`, and it may start with imports of standard library
  modules (`glebe/...`). The value of its last statement, when that is
  an expression, is the result; `return` also ends it with a value.

  The code runs in the caller's turn, on the caller's fuel and memory, so
  running out of either rolls back the caller's turn. It may use every
  built-in, since the effect built-ins act only on references it was
  given, except `exit`, which would end the caller. It has no `this`.

  Each call charges fuel per byte of `source`, whether or not the code is
  compiled, so a turn's fuel doesn't depend on what the node has cached.
  A source that fails to parse or check raises `eval`, with each problem
  and its position in the message.
  """

  import Glebe.Error, only: [raise_error: 2]
  alias Glebe.{Check, Code, Compile, Cost, Heap, Library, Syntax, Turn}

  @table :glebe_eval_cache
  @depth :glebe_eval_depth
  @path "eval"
  @entry "eval"

  @statements [:let, :assign, :if, :while, :for, :return, :break, :continue, :raise, :try]

  @doc false
  # Creates the cache of compiled sources, owned by the calling process.
  def new_table, do: :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])

  @doc "Runs `source` with `bindings`, a guest map, in the running turn."
  def run(source, bindings) when is_binary(source) do
    Cost.charge("eval", byte_size(source))
    {names, values} = bindings |> entries!() |> Enum.sort() |> Enum.unzip()

    case cached(source, names) do
      {:ok, hash, index} ->
        depth = Process.get(@depth, 0)
        Process.put(@depth, depth + 1)

        try do
          Code.call(hash, index, values)
        after
          Process.put(@depth, depth)
        end

      {:error, message} ->
        raise_error(:eval, message)
    end
  end

  def run(other, _bindings),
    do: raise_error(:type, "eval takes a source string, not #{describe(other)}")

  @doc "Returns true while code run by `eval` is running in this process."
  def running?, do: Process.get(@depth, 0) > 0

  @doc false
  # Returns `{:ok, hash, index}` naming the compiled entry for `source`
  # with the parameters `names`, or `{:error, message}`, compiling it on
  # the first request.
  def cached(source, names) do
    key = :crypto.hash(:sha256, :erlang.term_to_binary({source, names}))

    case :ets.lookup(@table, key) do
      [{^key, result}] ->
        result

      [] ->
        result = compile(source, names)
        :ets.insert(@table, {key, result})
        result
    end
  end

  @doc false
  # Parses, checks and compiles `source` as the body of a function whose
  # parameters are `names`, and registers the result. Returns
  # `{:ok, hash, index}` or `{:error, message}`.
  def compile(source, names) do
    with {:ok, body, _docs} <- Syntax.parse_documented(source),
         {:ok, body} <- wrap(body, names),
         {:ok, checked} <- Check.run_parsed(%{@path => {:ok, body, %{}}}) do
      modules = Compile.run(checked, [])
      Enum.each(modules, fn {_path, module} -> Code.register(module) end)
      module = modules[@path]
      {:ok, module.hash, Map.fetch!(module.functions, @entry)}
    else
      {:error, %{line: _} = error} -> {:error, message([error])}
      {:error, errors} when is_list(errors) -> {:error, message(errors)}
      {:error, message} when is_binary(message) -> {:error, message}
    end
  end

  # Returns the module body that defines the entry: the source's imports,
  # then a function taking `names` whose body is the rest of the source,
  # with its last expression returned.
  defp wrap(body, names) do
    {imports, statements} = Enum.split_with(body, &match?({:import, _, _, _}, &1))

    case Enum.find(imports, fn {:import, _, path, _} -> not Map.has_key?(Library.sources(), path) end) do
      {:import, {line, column}, path, _} ->
        {:error, "line #{line}, column #{column}: eval can import only the standard library, not #{inspect(path)}"}

      nil ->
        {:ok, imports ++ [{:fn_def, {1, 1}, @entry, names, return_last(statements)}]}
    end
  end

  defp return_last([]), do: []

  defp return_last(statements) do
    {last, rest} = List.pop_at(statements, -1)

    if elem(last, 0) in @statements or elem(last, 0) in [:fn_def, :actor],
      do: statements,
      else: rest ++ [{:return, elem(last, 1), last}]
  end

  defp message(errors) do
    Enum.map_join(errors, "; ", fn e -> "line #{e.line}, column #{e.column}: #{e.message}" end)
  end

  # Returns the entries of the guest map `bindings`. Each key must be a
  # name a local could have.
  defp entries!({:obj, id} = value) do
    heap = Turn.heap()

    if Heap.kind(heap, id) != :map,
      do: raise_error(:type, "eval's bindings must be a map, not #{describe(value)}")

    entries = Heap.map_entries(heap, id)

    for {name, _} <- entries, not (is_binary(name) and name =~ ~r/\A[a-z_][A-Za-z0-9_]*\z/) do
      shown = if is_binary(name), do: inspect(name), else: describe(name)
      raise_error(:type, "eval's binding names must be lowercase names, not #{shown}")
    end

    entries
  end

  defp entries!(other),
    do: raise_error(:type, "eval's bindings must be a map, not #{describe(other)}")

  defp describe(value), do: Glebe.Ops.describe(value, Turn.heap())
end
