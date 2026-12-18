defmodule Glebe.Code do
  @moduledoc """
  Holds compiled modules and calls their functions.

  A compiled module is stored under its version hash in `:persistent_term`,
  so any process can call it without copying it. Function values name
  their code by hash and index, `{:fn, hash, index, captures}` with
  `captures` a tuple value, so they stay valid in any process on the
  node, until `Glebe.Collector` erases a module nothing refers to.
  """

  import Glebe.Error, only: [raise_error: 2]
  alias Glebe.{Ops, Turn}

  defmodule Entry do
    @moduledoc """
    One compiled function, constant, field initializer, helper, handler,
    migration or lambda.

      * `:name` - its name, for messages.
      * `:arity` - the number of parameters.
      * `:start` - a function from the argument list and a lambda's
        captures, a tuple value, to the frame the body starts with: the
        arguments and captured boxes in their slots, with a new box for
        each boxed parameter.
      * `:body` - the compiled body, which charges for the call itself, a
        function from a frame to a result (see `Glebe.Compile`).
    """
    defstruct [:name, :arity, :start, :body]
  end

  defmodule Module do
    @moduledoc """
    A compiled module.

      * `:path` and `:hash` - its path and version hash.
      * `:entries` - a tuple of `Glebe.Code.Entry`, indexed by the numbers
        below and in function values.
      * `:constants` and `:functions` - maps from name to entry index.
      * `:actors` - a map from name to its definition: `:index`, its
        position among the module's actors; `:fields`, entry indexes in
        field order; and `:helpers`, `:handlers` and `:migrations`, maps
        from name (or schema version) to entry index; and `:description`,
        what `describe` returns for the definition, as Elixir terms.
      * `:refs` - the hashes of the other modules its code refers to: the
        modules it imports.
    """
    defstruct [:path, :hash, entries: {}, constants: %{}, functions: %{}, actors: %{}, refs: []]
  end

  @doc """
  Checks and compiles `sources`, a map from each module's path to its
  source text, and loads the modules into the runtime `rt`, so
  `Glebe.Runtime.spawn_root/3` can find their definitions by path. A
  module's imports must be among `sources` or in the standard library
  (`Glebe.Library`); the library modules it imports are loaded with it.

  Loading is all or nothing. Returns `{:ok, versions}`, a map from path
  to the module's version hash, or `{:error, errors}` as
  `Glebe.Check.run/1` returns them, having loaded nothing. A path loaded
  again names the new module from then on; actors running the old one
  keep running it.
  """
  def load(rt, sources) do
    with {:ok, modules} <- Glebe.compile(sources) do
      Enum.each(modules, fn {_path, module} -> register(module, rt) end)
      :ok = Glebe.Runtime.loaded(rt, modules)
      {:ok, Map.new(modules, fn {path, module} -> {path, module.hash} end)}
    end
  end

  @doc """
  Stores `module` so code in any process can call it. `holder`, a pid or
  `:host`, keeps it from being collected while the pid lives, or for
  good. Without one, `Glebe.Collector` erases it once nothing refers to
  it.
  """
  def register(%Module{hash: hash} = module, holder \\ nil) do
    Glebe.Collector.registered(module, holder)
    key = {__MODULE__, hash}
    if :persistent_term.get(key, nil) == nil, do: :persistent_term.put(key, module)
    :ok
  end

  @doc """
  Returns the registered module with version `hash`. Raises `internal`
  when there is none, which means a collection pass erased a module
  something still refers to.
  """
  def fetch(hash) do
    case :persistent_term.get({__MODULE__, hash}, nil) do
      nil -> raise_error(:internal, "the code #{inspect(hash)} was collected while still in use")
      module -> module
    end
  end

  @doc false
  # Removes the module `hash`. Only `Glebe.Collector` calls it.
  def erase(hash), do: :persistent_term.erase({__MODULE__, hash})

  @doc """
  Erases the compiled modules nothing on this node refers to, and returns
  `%{erased: n, kept: n}`. See `Glebe.Collector`.
  """
  def collect(timeout \\ :infinity), do: Glebe.Collector.collect(timeout)

  @doc "Calls entry `index` of the module `hash` with `args`."
  def call(hash, index, args), do: invoke(elem(fetch(hash).entries, index), args, {:tup, {}, 0})

  @doc """
  Calls the function value `f` with `args`. Raises `type` when `f` isn't a
  function or takes a different number of arguments.
  """
  def apply_value({:fn, hash, index, captures}, args) do
    entry = elem(fetch(hash).entries, index)

    if length(args) != entry.arity do
      raise_error(:type, "the function takes #{entry.arity} arguments, not #{length(args)}")
    end

    invoke(entry, args, captures)
  end

  def apply_value({:builtin, module, name}, args) do
    arities =
      if module, do: Glebe.Builtins.function(module, name), else: Glebe.Builtins.function(name)

    if length(args) not in arities do
      expected = Enum.map_join(arities, " or ", &Integer.to_string/1)
      raise_error(:type, "the function takes #{expected} arguments, not #{length(args)}")
    end

    Glebe.Builtins.Impl.call(module, name, args)
  end

  def apply_value(value, _args),
    do: raise_error(:type, "#{Ops.describe(value, Turn.heap())} can't be called")

  @doc """
  Returns a function from an argument list of `arity` values to the result
  of calling `f` with it, as `apply_value/2` returns. Built-ins that call
  `f` once per element use it to look `f` up once. When `f` can't take
  `arity` arguments, the returned function raises as `apply_value/2` does,
  so nothing raises until `f` would be called.
  """
  def callable({:fn, hash, index, captures} = f, arity) do
    entry = elem(fetch(hash).entries, index)

    if entry.arity == arity,
      do: fn args -> invoke(entry, args, captures) end,
      else: fn args -> apply_value(f, args) end
  end

  def callable({:builtin, module, name} = f, arity) do
    arities =
      if module, do: Glebe.Builtins.function(module, name), else: Glebe.Builtins.function(name)

    if arity in arities,
      do: fn args -> Glebe.Builtins.Impl.call(module, name, args) end,
      else: fn args -> apply_value(f, args) end
  end

  def callable(f, _arity), do: fn args -> apply_value(f, args) end

  @doc """
  Runs `entry` with `args` and a lambda's `captures`, a tuple value, and
  returns its result, or nil when its body ends without `return`.
  """
  def invoke(%Entry{start: start, body: body}, args, captures) do
    case body.(start.(args, captures)) do
      {:return, value} -> value
      _ -> nil
    end
  end
end
