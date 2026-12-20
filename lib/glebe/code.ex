defmodule Glebe.Code do
  @moduledoc """
  Holds compiled modules and calls their functions.

  A compiled module is stored in `:persistent_term`, where its version
  hash finds it, so any process can call it without copying it. Function
  values name
  their code by hash and index, `{:fn, hash, index, captures}` with
  `captures` a tuple value, so they stay valid in any process on the
  node, until `Glebe.Collector` erases a module nothing refers to.
  """

  import Glebe.Error, only: [raise_error: 2]
  alias Glebe.{Ops, Syntax, Turn}

  @left Turn.left_key()

  @loads :glebe_code_loads
  @loads_kept 64

  defmodule Entry do
    @moduledoc """
    One compiled function, constant, field initializer, helper, handler,
    migration or lambda.

      * `:name` - its name, for messages.
      * `:arity` - the number of parameters.
      * `:body` - the closure that runs it, which `Glebe.Compile` builds.
        It takes what every closure there takes: the fuel count, the
        arguments in the places of the first locals, and a lambda's
        captures, a tuple value, as `k`. It charges for the call itself
        and returns `[value | f]`, the result and the fuel count, with
        nil as the result when the body ends without `return`. Call it
        with `Glebe.Code.enter/4`.
    """
    defstruct [:name, :arity, :body]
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
      * `:imports` - a map from the path of each module it imports to the
        version it was compiled against.
      * `:refs` - the hashes of the other modules its code refers to: the
        modules it imports.
      * `:source` - its source text, or nil for code `eval` compiled.
    """
    defstruct [
      :path,
      :hash,
      :source,
      entries: {},
      constants: %{},
      functions: %{},
      actors: %{},
      imports: %{},
      refs: []
    ]
  end

  @doc """
  Checks and compiles `sources`, a map from each module's path to its
  source text, against the registry of the runtime `rt`, and stores the
  modules.

  A module may import any module in `sources`, in the registry, or in
  the standard library (`Glebe.Library`). Every registered module that
  imports a path in `sources`, directly or not, is compiled again
  against the new code, so it gets a new version too.

  With `register: true`, the default, the registry's names move to the
  new versions at once, so `Glebe.Runtime.spawn_root/3` finds them.
  Actors running the old versions keep running them. With `register:
  false` the registry is unchanged.

  Loads into one runtime run one at a time, each against the registry
  the one before left, so every registered module imports the registered
  version of each module it imports.

  A load that repeats one of the last 64, the same sources against the
  same registry, takes the modules that one compiled, while they are
  still stored, and costs no parsing or compiling.

  Loading is all or nothing. Returns `{:ok, versions}`, a map from path
  to version hash for every module compiled (the registered and library
  modules it imports included). Returns `{:error, errors}` as
  `Glebe.Check.run/1` returns them when a module doesn't check, such as
  a registered module that no longer checks against the new code.
  """
  def load(rt, sources, opts \\ []) do
    register? = Keyword.get(opts, :register, true)
    holder = Keyword.get(opts, :hold)

    Glebe.Runtime.serialize(rt, fn ->
      with {:ok, modules, moved} <- prepare(rt, sources),
           do: commit(rt, modules, if(register?, do: moved, else: []), holder)
    end)
  end

  @doc false
  # Unpins `versions`, a map that `load/3` with `hold: self()` returned,
  # from the calling process.
  def release(versions) do
    Enum.each(versions, fn {_path, hash} -> Glebe.Collector.unpin(hash, self()) end)
  end

  @doc """
  Returns the runtime `rt`'s registry as a map from path to `%{source:,
  hash:}`, for `load_snapshot/2`. Library modules aren't in it.
  """
  def snapshot(rt) do
    Map.new(Glebe.Runtime.registry(rt), fn {path, hash} ->
      {path, %{source: fetch(hash).source, hash: hash}}
    end)
  end

  @doc """
  Loads `snapshot`, as `snapshot/1` returns it, into the registry of the
  runtime `rt`. Returns what `load/3` returns, or `{:error, {:changed,
  paths}}`, having loaded nothing, when the modules at `paths` compile
  to different versions than the snapshot names, as they can under
  another interpreter version.
  """
  def load_snapshot(rt, snapshot) do
    sources = Map.new(snapshot, fn {path, %{source: source}} -> {path, source} end)

    Glebe.Runtime.serialize(rt, fn ->
      with {:ok, modules, moved} <- prepare(rt, sources) do
        changed = for {path, %{hash: hash}} <- snapshot, modules[path].hash != hash, do: path

        if changed == [],
          do: commit(rt, modules, moved, nil),
          else: {:error, {:changed, Enum.sort(changed)}}
      end
    end)
  end

  # Checks and compiles `sources` with the registered modules they need.
  # Returns `{:ok, modules, moved}`, where `moved` lists the paths whose
  # names the load moves: `sources` and the registered modules rebuilt
  # because they import one. Returns `{:error, errors}` otherwise.
  defp prepare(rt, sources) do
    registry = Glebe.Runtime.registry(rt)
    opts = compile_opts()
    # A load's result depends only on the sources, the registry, whose
    # hashes name the registered modules' code, and the compile options.
    # So a load that repeats an earlier one, such as the same code booted
    # in a fresh runtime, can take the modules that one stored instead of
    # compiling them again.
    key =
      :crypto.hash(:sha256, :erlang.term_to_binary({sources, registry, opts}, [:deterministic]))

    # Check the paths before the cache: the documented paths depend on
    # the host's settings too, which can change between two loads.
    with [] <- Glebe.Check.reserved(Map.keys(sources)) do
      case cached(key) do
        {:ok, modules, moved} ->
          {:ok, modules, moved}

        :miss ->
          with {:ok, modules, moved} <- build(sources, registry, opts) do
            remember(key, modules, moved)
            {:ok, modules, moved}
          end
      end
    else
      errors -> {:error, errors}
    end
  end

  # Returns `{:ok, modules, moved}` as `prepare/2` returns it for the load
  # `key`, when an earlier load stored it and every module it compiled is
  # still stored. Returns `:miss` otherwise.
  defp cached(key) do
    with [{^key, versions, moved}] <- :ets.lookup(@loads, key),
         modules = Map.new(versions, fn {path, hash} -> {path, stored(path, hash)} end),
         false <- Enum.any?(modules, fn {_path, module} -> module == nil end) do
      {:ok, modules, moved}
    else
      _ -> :miss
    end
  end

  # Returns the stored module `hash` as compiled for `path`, or nil when
  # it was collected. Two paths can hold the same code, and so share a
  # hash and the module stored first.
  defp stored(path, hash) do
    case lookup(hash) do
      {_, module, _} -> %{module | path: path}
      nil -> nil
    end
  end

  # Records the result of the load `key`. Keep at most @loads_kept: a
  # runtime usually repeats one of the last few loads.
  defp remember(key, modules, moved) do
    if :ets.info(@loads, :size) >= @loads_kept, do: :ets.delete_all_objects(@loads)
    :ets.insert(@loads, {key, Map.new(modules, fn {path, m} -> {path, m.hash} end), moved})
  end

  defp build(sources, registry, opts) do
    parsed = Map.new(sources, fn {path, text} -> {path, Syntax.parse_documented(text)} end)
    {rebuilt, kept} = needed(parsed, registry)
    added = Map.new(rebuilt ++ kept, &{&1, fetch(registry[&1]).source})
    all = Map.merge(added, sources)

    parsed =
      Map.merge(
        Map.new(added, fn {p, text} -> {p, Syntax.parse_documented(text)} end),
        parsed
      )

    with {:ok, checked} <- Glebe.Check.run_parsed(parsed),
         do:
           {:ok, Glebe.with_sources(Glebe.Compile.run(checked, opts), all),
            Map.keys(sources) ++ rebuilt}
  end

  # Returns the options every load passes to `Glebe.Compile.run/2`, from
  # the application environment. Only benchmarks set them, to run a whole
  # runtime on code that charges no fuel.
  defp compile_opts, do: Application.get_env(:glebe, :compile_opts, [])

  # Returns `{rebuilt, kept}`, the registered paths a load of `parsed`
  # needs besides `parsed`. `rebuilt` lists the registered modules that
  # import a path in `parsed`, directly or not, which get new versions.
  # `kept` lists every other registered module those and `parsed`
  # import, directly or not, which keep theirs.
  defp needed(parsed, registry) do
    imports = import_map(parsed, registry)

    importers =
      for {path, targets} <- imports, target <- targets, reduce: %{} do
        acc -> Map.update(acc, target, [path], &[path | &1])
      end

    loaded = Map.keys(parsed)
    rebuilt = reach(loaded, importers, MapSet.new(loaded))
    all = reach(MapSet.to_list(rebuilt), imports, rebuilt)

    registered = fn set ->
      set |> Enum.filter(&Map.has_key?(registry, &1)) |> Enum.reject(&(&1 in loaded))
    end

    {registered.(rebuilt), registered.(MapSet.difference(all, rebuilt))}
  end

  @doc false
  # Returns a map from path to source of the registered modules that
  # `parsed`, a map from path to what `Glebe.Syntax.parse_documented/1`
  # returns, imports directly or not. `Glebe.Eval` uses it.
  def registered_imports(parsed, registry) do
    loaded = Map.keys(parsed)

    loaded
    |> reach(import_map(parsed, registry), MapSet.new(loaded))
    |> Enum.filter(&(Map.has_key?(registry, &1) and &1 not in loaded))
    |> Map.new(&{&1, fetch(registry[&1]).source})
  end

  # Returns a map from each path in `registry` and `parsed` to the paths
  # it imports.
  defp import_map(parsed, registry) do
    Map.new(registry, fn {path, hash} -> {path, Map.keys(fetch(hash).imports)} end)
    |> Map.merge(
      Map.new(parsed, fn
        {path, {:ok, body, _docs}} -> {path, for({:import, _, target, _} <- body, do: target)}
        {path, _error} -> {path, []}
      end)
    )
  end

  # Returns `seen` with every path reachable from `paths` along `edges`.
  defp reach([], _edges, seen), do: seen

  defp reach([path | rest], edges, seen) do
    next = for p <- Map.get(edges, path, []), not MapSet.member?(seen, p), do: p
    reach(next ++ rest, edges, MapSet.union(seen, MapSet.new(next)))
  end

  # Stores `modules`, moves the registry's names at `moved` to them, and
  # returns `{:ok, versions}`. Pins the modules to `holder` too, unless
  # it is nil.
  defp commit(rt, modules, moved, holder) do
    # Pin the modules to this process until the runtime pins the ones it
    # registers, so a collection pass can't erase them in between.
    Enum.each(modules, fn {_path, module} -> register(module, self()) end)

    if holder,
      do: Enum.each(modules, fn {_path, module} -> Glebe.Collector.pin(module.hash, holder) end)

    if moved != [], do: Glebe.Runtime.register(rt, Map.new(moved, &{&1, modules[&1].hash}))
    Enum.each(modules, fn {_path, module} -> Glebe.Collector.unpin(module.hash, self()) end)
    {:ok, Map.new(modules, fn {path, module} -> {path, module.hash} end)}
  end

  @doc """
  Stores `module` so code in any process can call it. `holder`, a pid or
  `:host`, keeps it from being collected while the pid lives, or for
  good. Without one, `Glebe.Collector` erases it once nothing refers to
  it.
  """
  def register(%Module{hash: hash} = module, holder \\ nil) do
    Glebe.Collector.registered(module, holder)
    if lookup(hash) == nil, do: store(key(hash), module)
    :ok
  end

  # A module is stored under an integer made from the start of its hash,
  # as `{hash, module, bodies}`, with `bodies` what `entry_bodies/1`
  # returns. Looking a term up by an integer takes 5 to 15 ns, depending
  # on what other keys the VM's table holds, where a tuple holding the
  # hash takes about 23 ns, because all of the hash is hashed again. Only
  # a call from outside compiled code, or of a function value that another
  # module's code made, pays for the lookup (see `Glebe.Compile`).
  #
  # Two hashes can give the same integer, and so can a hash too short to
  # give one. The module that finds the integer taken is stored under
  # `{Glebe.Code, hash}` instead, and found there after the integer's
  # entry turns out to hold another hash.
  defp store(key, %Module{hash: hash} = module) do
    bodies = entry_bodies(module)

    if key != nil and :persistent_term.get(key, nil) == nil do
      :persistent_term.put(key, {hash, module, bodies})
    end

    # Check that the write above happened and wasn't replaced by another
    # process storing another hash under the same integer just then.
    case :persistent_term.get(key, nil) do
      {^hash, _, _} -> :ok
      _ -> :persistent_term.put({__MODULE__, hash}, {hash, module, bodies})
    end
  end

  @doc """
  Returns the integer that finds the module with version `hash` fastest,
  for `call/4`, or nil when the hash is too short to have one.
  """
  def key(<<start::56, _::binary>> = hash), do: start + byte_size(hash)
  def key(_hash), do: nil

  @doc "Returns whether a module with version `hash` is registered."
  def registered?(hash), do: lookup(hash) != nil

  @doc """
  Returns the registered module with version `hash`. Raises `internal`
  when there is none, which means a collection pass erased a module
  something still refers to.
  """
  def fetch(hash) do
    case lookup(hash) do
      {_, module, _} -> module
      nil -> collected(hash)
    end
  end

  # Returns what `store/2` stored for `hash`, or nil.
  defp lookup(hash) do
    case :persistent_term.get(key(hash), nil) do
      {^hash, _, _} = found -> found
      _ -> :persistent_term.get({__MODULE__, hash}, nil)
    end
  end

  defp collected(hash),
    do: raise_error(:internal, "the code #{inspect(hash)} was collected while still in use")

  @doc false
  # Removes the module `hash`. Only `Glebe.Collector` calls it.
  def erase(hash) do
    key = key(hash)

    case :persistent_term.get(key, nil) do
      {^hash, _, _} -> :persistent_term.erase(key)
      _ -> :persistent_term.erase({__MODULE__, hash})
    end
  end

  @doc """
  Erases the compiled modules nothing on this node refers to, and returns
  `%{erased: n, kept: n}`. See `Glebe.Collector`.
  """
  def collect(timeout \\ :infinity), do: Glebe.Collector.collect(timeout)

  @doc "Calls entry `index` of the module `hash` with `args`."
  def call(hash, index, args), do: call(key(hash), hash, index, args)

  @doc "As `call/3`, given `key(hash)` as `key`, which saves working it out."
  def call(key, hash, index, args) do
    case :persistent_term.get(key, nil) do
      {^hash, _, bodies} -> run(elem(bodies, index), args, {:tup, {}, 0}, bodies)
      _ -> run(hash, index, args, {:tup, {}, 0})
    end
  end

  @doc """
  Returns what `entry_bodies/1` returns for the registered module `hash`,
  or nil when there is none.
  """
  def bodies(hash) do
    case lookup(hash) do
      {_, _, bodies} -> bodies
      nil -> nil
    end
  end

  # Returns `{module, bodies}` for the registered module `hash`, and
  # raises as `fetch/1` does when there is none.
  defp found(hash) do
    case lookup(hash) do
      {_, module, bodies} -> {module, bodies}
      nil -> collected(hash)
    end
  end

  @regs Glebe.Compile.Shape.regs()

  @doc """
  Calls the entry body `body` with the fuel count `f`, the argument list
  `args`, `captures`, and `bodies`, the entry bodies of its module. Returns
  `[value | f]`, the result and the fuel count after it (see
  `Glebe.Code.Entry`).
  """
  def enter(body, f, args, captures, bodies)

  for n <- 0..@regs do
    args = Macro.generate_arguments(n, __MODULE__)
    unused = List.duplicate(nil, @regs - n)

    def enter(body, f, unquote(args), captures, bodies),
      do: body.(nil, f, unquote_splicing(args), unquote_splicing(unused), nil, captures, bodies)
  end

  def enter(body, f, args, captures, bodies) do
    {first, rest} = Enum.split(args, @regs)
    apply(body, [nil, f | first] ++ [rest, captures, bodies])
  end

  # Calls `body` as `enter/5` does, with the fuel count in the process
  # dictionary before and after, and returns the result.
  defp run(body, args, captures, bodies) when is_function(body) do
    [value | f] = enter(body, :in_dict, args, captures, bodies)
    if is_integer(f), do: :erlang.put(@left, f)
    value
  end

  defp run(hash, index, args, captures) do
    {_, bodies} = found(hash)
    run(elem(bodies, index), args, captures, bodies)
  end

  @doc """
  Calls the function value `f` with `args`. Raises `type` when `f` isn't a
  function or takes a different number of arguments.
  """
  def apply_value({:fn, hash, index, captures}, args) do
    {module, bodies} = found(hash)
    entry = elem(module.entries, index)

    if length(args) != entry.arity do
      raise_error(:type, "the function takes #{entry.arity} arguments, not #{length(args)}")
    end

    run(elem(bodies, index), args, captures, bodies)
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
    do: raise_error(:type, "#{Ops.describe(value)} can't be called")

  @doc """
  Returns a function from an argument list of `arity` values to the result
  of calling `f` with it, as `apply_value/2` returns. Built-ins that call
  `f` once per element use it to look `f` up once. When `f` can't take
  `arity` arguments, the returned function raises as `apply_value/2` does,
  so nothing raises until `f` would be called.
  """
  def callable({:fn, hash, index, captures} = f, arity) do
    {module, bodies} = found(hash)
    entry = elem(module.entries, index)

    if entry.arity == arity,
      do: fn args -> run(elem(bodies, index), args, captures, bodies) end,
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
  Runs entry `index` of `module`, which needn't be registered, with
  `args`, and returns its result, or nil when its body ends without
  `return`.
  """
  def invoke(%Module{} = module, index, args) do
    bodies = entry_bodies(module)
    run(elem(bodies, index), args, {:tup, {}, 0}, bodies)
  end

  @doc """
  Returns the tuple every closure of `module` takes as its last argument
  (see `Glebe.Compile.Shape`): each entry's `body`, and after them one
  tuple of each entry's arity.
  """
  def entry_bodies(%Module{entries: entries}) do
    entries = Tuple.to_list(entries)
    arities = entries |> Enum.map(& &1.arity) |> List.to_tuple()
    List.to_tuple(Enum.map(entries, & &1.body) ++ [arities])
  end
end
