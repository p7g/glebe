defmodule Glebe.Eval do
  @moduledoc """
  Runs the built-in `eval(source, bindings)` inside a turn.

  `source` is a block of statements. Its free names are the keys of the
  map `bindings`, and it may start with imports of standard library
  modules (`glebe/...`) and of the modules registered in the actor's
  runtime, at their registered versions when `eval` runs. The value of its last statement, when that is
  an expression, is the result; `return` also ends it with a value.

  The code runs in the caller's turn, on the caller's fuel and memory, so
  running out of either rolls back the caller's turn. It may use every
  built-in, since the effect built-ins act only on references it was
  given, except `exit`, which would end the caller. It has no `this`.

  Each call charges fuel per byte of `source`, and of each registered
  module it imports, for parsing, checking and compiling them. A byte
  between the quotes of a string literal costs the price of copying a
  byte (`"eval literal"` in `Glebe.Cost`), far less than another byte.
  A source that fails to parse or check raises `eval`, with each problem
  and its position in the message.

  The compiled code is stored in the node's code registry only when it
  defines a lambda or a nested function, since a function value refers to
  its code by hash and can outlive the call. Other code is run directly
  and stores nothing.
  """

  import Glebe.Error, only: [raise_error: 2]
  alias Glebe.{Check, Code, Compile, Cost, Heap, Syntax, Turn}

  @depth :glebe_eval_depth
  @path "eval"
  # Use a name no source can write, so a call to `eval` inside the source
  # reaches the built-in rather than the generated function.
  @entry "eval entry"

  @statements [:let, :assign, :if, :while, :for, :return, :break, :continue, :raise, :try]

  @doc "Runs `source` with `bindings`, a guest map, in the running turn."
  def run(source, bindings) when is_binary(source) do
    Cost.charge_source(source)
    {names, values} = bindings |> entries!() |> Enum.sort() |> Enum.unzip()

    case compile(source, names) do
      {:ok, module} ->
        # Store the module only when it has entries besides the generated
        # function. Those are lambdas and nested functions, which compiled
        # code finds by hash. The generated function itself is called only
        # here, so it needs no lookup.
        if tuple_size(module.entries) > 1 do
          Code.register(module)
          Glebe.Actor.turn_code(module.hash)
        end

        # The code calls the modules it imports by hash. Record them, so a
        # collection pass during the turn keeps them even if the registry
        # moves on.
        Enum.each(module.refs, &Glebe.Actor.turn_code/1)

        entry = elem(module.entries, Map.fetch!(module.functions, @entry))
        depth = Process.get(@depth, 0)
        Process.put(@depth, depth + 1)

        try do
          Code.invoke(entry, values, {:tup, {}, 0})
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
  # Parses, checks and compiles `source` as the body of a function whose
  # parameters are `names`. Returns `{:ok, module}`, not yet registered,
  # or `{:error, message}`. Registers the standard library modules the
  # source imports, which the node keeps anyway.
  def compile(source, names) do
    with {:ok, body, _docs} <- Syntax.parse_documented(source),
         {:ok, body} <- wrap(body, names),
         parsed = Map.put(registered(body), @path, {:ok, body, %{}}),
         {:ok, checked} <- Check.run_parsed(parsed) do
      {module, library} = checked |> Compile.run([]) |> Map.pop!(@path)
      Enum.each(library, fn {_path, module} -> Code.register(module) end)
      {:ok, module}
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
    {:ok, imports ++ [{:fn_def, {1, 1}, @entry, names, return_last(statements)}]}
  end

  # Returns the registered modules `body` imports, directly or not,
  # parsed, and charges for their source.
  defp registered(body) do
    case registry() do
      registry when registry == %{} ->
        %{}

      registry ->
        %{@path => {:ok, body, %{}}}
        |> Code.registered_imports(Map.delete(registry, @path))
        |> Map.new(fn {path, source} ->
          Cost.charge_source(source)
          {path, Syntax.parse_documented(source)}
        end)
    end
  end

  # Returns the registry of the running actor's runtime, or an empty map
  # outside an actor or when the runtime has ended.
  defp registry do
    case Glebe.Actor.runtime() do
      nil -> %{}
      runtime -> Glebe.Runtime.registry(runtime)
    end
  catch
    :exit, _ -> %{}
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
