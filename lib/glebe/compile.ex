defmodule Glebe.Compile do
  @moduledoc """
  Compiles checked modules into Elixir closures.

  Every function, constant, field initializer, helper, handler, migration
  and lambda becomes a `Glebe.Code.Entry`.

  Every expression and every statement compiles to a closure that takes
  a value, the fuel count `f`, the locals, `k`, and the entry bodies of
  its module. A closure doesn't
  return to the one before it: it calls the closure for what runs next,
  passing the locals as they now are. An expression's closure calls the
  closure that takes its value. A statement's closure calls the closure
  of the statement that runs next. So an
  assignment to a local binds a variable and builds nothing, a loop is a
  chain of tail calls, and the BEAM saves no locals on its stack between
  closures. The locals travel as separate arguments, up to a fixed
  number, and the rest in one tuple (see `Glebe.Compile.Shape`). Two
  locals share an argument when one is last used before the other is
  declared.

  `k` says what runs after the innermost loop the statement is in; the
  code for `while` describes it. While an expression is worked out, `k`
  also holds the values that wait for another and found no local
  argument free; the code for expressions describes that. A `return`
  returns `[value | f]`, its value and the fuel count, from the closure
  it is in, which returns it from the whole chain of calls.

  A call of a function, helper or lambda calls the callee's first
  closure, its entry's `body`, with the arguments where the callee's
  parameters are and the fuel count in `f`, and takes the pair back. The
  callee is in the tuple of entry bodies that every closure gets as its
  last argument, when it is in the same module, and in a tuple the call
  site captured, when it is in an imported one. So a call looks nothing
  up, and the fuel count stays out of the process dictionary across it.

  The fuel count lives in the process running the turn (see
  `Glebe.Turn`), and so do the heap and the fields. While only operations
  that can't raise or charge are running, the count is in `f` instead,
  and charging a run of statements is a subtraction. `f` is then an
  integer. Before an operation that can raise or charge, a closure writes
  the count back to the process and passes `:in_dict` as `f` from then
  on; the next charge reads the count from the process again. So code
  that calls a built-in in every statement reads and writes the process
  dictionary as often as if the count never left it.

  Language errors are thrown, as `Glebe.Error` describes, and `raise`
  throws `{:glebe_raise, value}`.

  A local that a lambda captures, or that a `try` assigns, lives in a box
  on the heap, and its slot holds the box. A lambda shares the box with
  the scope that declared the local, and a box keeps an assignment made in
  a `try` body that later raises, which locals passed along by value
  would lose.

  Each statement charges fuel for its own expression nodes before it runs,
  1 per node, and each call charges 1. A loop charges its condition, or 1
  per iteration of a `for`, each time around.
  """

  import Glebe.Error, only: [raise_error: 2]
  import Glebe.Compile.Shape
  alias Glebe.{Code, Cost, Heap, Ops, Turn}
  alias Glebe.Code.Entry
  alias Glebe.Check.Function
  alias Glebe.Compile.Shape
  require Heap

  @left Turn.left_key()
  @fields Turn.fields_key()
  # The largest integer the 64-bit BEAM holds without a bignum.
  @small_max Bitwise.bsl(1, 59) - 1

  @regs Shape.regs()

  # What `f` is while the fuel count is in the process dictionary.
  @in_dict :in_dict
  # The captures of a function that isn't a lambda.
  @none {:tup, {}, 0}
  # What a function that does an operation only when it has no cost
  # returns when it didn't do it. No Glebe value is this atom.
  @slow :"$glebe_slow"
  # Stands for a map key that isn't there. No Glebe value is this atom.
  @missing :"$glebe_missing"

  # A value `Glebe.Ops.size/1` counts as 0 whatever it holds, so storing
  # it has no cost.
  defguardp is_leaf(value)
            when not is_tuple(value) or (elem(value, 0) != :tup and elem(value, 0) != :fn)

  # Writes the fuel count `f` to the process dictionary, unless it is
  # there already.
  defmacrop sync(f) do
    quote do
      case unquote(f) do
        count when is_integer(count) -> :erlang.put(@left, count)
        _ -> :ok
      end
    end
  end

  # Expands to `body` with `f` bound to the fuel count after charging
  # `cost`. With the count in `f`, that is a subtraction unless the count
  # runs out. With the count in the process dictionary, it is a read and
  # a subtraction, and the count stays in `f` afterwards.
  #
  # `body` is expanded once for each way of charging, so the way that
  # calls a function joins no other (see "Expressions" below).
  defmacrop paying(cost, do: body) do
    quote generated: true do
      case var!(f) do
        count when is_integer(count) and count >= unquote(cost) ->
          var!(f) = count - unquote(cost)
          unquote(body)

        _ when unquote(cost) == 0 ->
          unquote(body)

        other ->
          # Reading the process dictionary calls no function. The count
          # is there after any operation that could charge or raise, so
          # this is the usual way to pay after a string `+` or a call of
          # a built-in.
          case :erlang.get(@left) do
            left when not is_integer(other) and left >= unquote(cost) ->
              var!(f) = left - unquote(cost)
              unquote(body)

            _ ->
              var!(f) = pay(other, unquote(cost))
              unquote(body)
          end
      end
    end
  end

  # Expands to the entry bodies of the module a call's callee is in.
  # `key` is `:own` for the module the closure belongs to, and the
  # bodies themselves for a module it imports (see `run/2`).
  defmacrop callee_bodies(key) do
    quote generated: true do
      case unquote(key) do
        :own -> bodies()
        linked -> linked
      end
    end
  end

  # Expands to what a call site does with `call`, the call of an entry's
  # body, which returns `[value | f]`. When `to` is `:return`, the call is
  # the value of a `return`, so the pair is the caller's own result and
  # the BEAM keeps no stack frame of the caller's: a function that calls
  # itself last runs in constant stack. Otherwise the closure `to` takes
  # the value.
  defmacrop returning(call) do
    quote generated: true do
      case var!(to) do
        :return ->
          unquote(call)

        _ ->
          [value | var!(f)] = unquote(call)
          go(var!(to), var!(f), var!(k), value)
      end
    end
  end

  # Expands to `yes` when `value` counts as true in a condition and to
  # `no` otherwise. Each is expanded more than once, as in `paying/2`.
  defmacrop if_truthy(value, do: yes, else: no) do
    quote generated: true do
      case unquote(value) do
        true -> unquote(yes)
        false -> unquote(no)
        nil -> unquote(no)
        other -> if Ops.truthy?(other), do: unquote(yes), else: unquote(no)
      end
    end
  end

  # Expands to a call of `to` with `value`, for a value that is worked
  # out without raising or charging. The fuel count stays where it is.
  defmacrop pass(value) do
    quote do
      go(var!(to), var!(f), var!(k), unquote(value))
    end
  end

  # Expands to a call of `to` with `value`, for a value whose working out
  # can raise or charge. It writes the fuel count back before that.
  defmacrop pass_slow(value) do
    quote do
      sync(var!(f))
      go(var!(to), @in_dict, var!(k), unquote(value))
    end
  end

  # Expands to the closure that works out the expression node `cond`,
  # then runs `yes` when its value is true and `no` otherwise. In both,
  # `f` is the fuel count to pass on.
  defmacrop deciding(cond, ctx, do: yes, else: no) do
    quote generated: true do
      decide =
        if boolean?(unquote(cond)) do
          st value do
            if value, do: unquote(yes), else: unquote(no)
          end
        else
          st value do
            if_truthy(value, do: unquote(yes), else: unquote(no))
          end
        end

      expr(unquote(cond), decide, unquote(ctx))
    end
  end

  @doc """
  Returns a map from each module's path to its `Glebe.Code.Module`, for
  the map of checked modules that `Glebe.Check.run/1` returns.

  Options:

    * `:fuel` - when false, the code charges no fuel, so a turn never
      runs out. Only benchmarks use this, to measure what charging
      costs. The modules' hashes get the suffix `"/unmetered"`, so their
      code is stored apart from the metered code. Default true.
  """
  def run(checked, opts \\ []) do
    metered? = Keyword.get(opts, :fuel, true)

    checked =
      if metered?,
        do: checked,
        else: Map.new(checked, fn {path, m} -> {path, %{m | hash: m.hash <> "/unmetered"}} end)

    layouts = Map.new(checked, fn {path, module} -> {path, layout(module)} end)

    # Compile each module after the ones it imports, so a call into
    # another module captures that module's entry bodies and finds its
    # callee there without a lookup. Imports form no cycle. A module's
    # stored code then holds a copy of the code of every module it
    # imports, directly or not.
    {modules, _linked} =
      checked
      |> order()
      |> Enum.reduce({%{}, %{}}, fn path, {modules, linked} ->
        module = module(layouts[path], layouts, linked, metered?)
        {Map.put(modules, path, module), Map.put(linked, path, Code.entry_bodies(module))}
      end)

    modules
  end

  # Returns the paths of `checked` with each module after the ones it
  # imports.
  defp order(checked) do
    {order, _seen} = Enum.reduce(Map.keys(checked), {[], MapSet.new()}, &visit(&1, checked, &2))
    Enum.reverse(order)
  end

  defp visit(path, checked, {order, seen}) do
    if MapSet.member?(seen, path) do
      {order, seen}
    else
      {order, seen} =
        for {_alias, target} <- checked[path].imports,
            target != path,
            reduce: {order, MapSet.put(seen, path)} do
          acc -> visit(target, checked, acc)
        end

      {[path | order], seen}
    end
  end

  # ---------------------------------------------------------------------
  # Layout
  #
  # Number every entry of every module before compiling any, so a call can
  # refer to an entry in another module, or to a lambda, by index.

  defp layout(module) do
    {sources, names} =
      {[], %{constants: %{}, functions: %{}, actors: %{}}}
      |> add_all(module.constants, :constants, nil)
      |> add_all(module.functions, :functions, nil)

    {sources, actors} =
      module.actors
      |> Enum.with_index()
      |> Enum.reduce({sources, %{}}, fn {actor, index}, {sources, actors} ->
        {sources, fields} = add_list(sources, actor.fields, actor.name)
        {sources, helpers} = add_named(sources, actor.helpers, actor.name)
        {sources, handlers} = add_named(sources, actor.handlers, actor.name)
        {sources, migrations} = add_named(sources, actor.migrations, actor.name)

        definition = %{
          index: index,
          version: actor.version,
          fields: fields,
          field_names: Enum.map(actor.fields, & &1.name),
          helpers: helpers,
          handlers: handlers,
          migrations: migrations,
          description: description(module.name, actor)
        }

        {sources, Map.put(actors, actor.name, definition)}
      end)

    # Each source so far is {function, owner, actor}. Add the lambdas
    # inside them, nested ones included, after all of them.
    sources = Enum.reverse(sources)

    lambdas =
      for {fun, owner, actor} <- sources,
          node <- lambdas(fun.body),
          do: {node, owner, actor}

    first = length(sources)

    lambda_index =
      lambdas |> Enum.with_index(first) |> Map.new(fn {{node, _, _}, i} -> {elem(node, 1), i} end)

    %{
      module: module,
      sources: sources ++ lambdas,
      constants: names.constants,
      functions: names.functions,
      actors: actors,
      lambdas: lambda_index
    }
  end

  # Returns what `describe` returns for `actor`, as Elixir terms. A
  # handler whose name starts with an underscore is left out; it can
  # still be called.
  defp description(path, actor) do
    %{
      "name" => actor.name,
      "module" => path,
      "doc" => actor.doc,
      "handlers" =>
        for handler <- actor.handlers, not String.starts_with?(handler.name, "_") do
          %{
            "name" => handler.name,
            "params" => Enum.map(handler.params, &handler.locals[&1]),
            "doc" => handler.doc
          }
        end
    }
  end

  defp add_all({sources, names}, funs, key, actor) do
    Enum.reduce(funs, {sources, names}, fn fun, {sources, names} ->
      index = length(sources)
      names = update_in(names, [key], &Map.put(&1, fun.name, index))
      {[{fun, fun, actor} | sources], names}
    end)
  end

  defp add_list(sources, funs, actor) do
    Enum.reduce(funs, {sources, []}, fn fun, {sources, indexes} ->
      {[{fun, fun, actor} | sources], indexes ++ [length(sources)]}
    end)
  end

  defp add_named(sources, funs, actor) do
    Enum.reduce(funs, {sources, %{}}, fn fun, {sources, names} ->
      {[{fun, fun, actor} | sources], Map.put(names, fun.name, length(sources))}
    end)
  end

  # Returns every lambda node in `tree`, outer ones before the ones inside
  # them.
  defp lambdas({:fn, _, ids, body, captures} = node) when is_list(ids) and is_list(captures),
    do: [node | lambdas(body)]

  defp lambdas(tree) when is_tuple(tree), do: tree |> Tuple.to_list() |> lambdas()
  defp lambdas(tree) when is_list(tree), do: Enum.flat_map(tree, &lambdas/1)
  defp lambdas(_), do: []

  # ---------------------------------------------------------------------
  # Modules and entries

  defp module(layout, layouts, linked, metered?) do
    module = layout.module

    arities =
      layout.sources
      |> Enum.map(fn
        {%Function{params: params}, _, _} -> length(params)
        {{:fn, _, ids, _, _}, _, _} -> length(ids)
      end)
      |> List.to_tuple()

    entries =
      Enum.map(layout.sources, fn {source, owner, actor} ->
        ctx = %{
          layouts: layouts,
          layout: layout,
          linked: linked,
          hash: module.hash,
          arities: arities,
          actor: actor && layout.actors[actor],
          boxed: boxed(owner),
          metered?: metered?
        }

        entry(source, owner, ctx)
      end)

    imports =
      for {_alias, path} <- module.imports,
          path != module.name,
          into: %{},
          do: {path, layouts[path].module.hash}

    %Code.Module{
      path: module.name,
      hash: module.hash,
      entries: List.to_tuple(entries),
      constants: layout.constants,
      functions: layout.functions,
      actors: layout.actors,
      imports: imports,
      refs: imports |> Map.values() |> Enum.uniq()
    }
  end

  defp entry(%Function{} = fun, _owner, ctx),
    do: entry(fun.name, fun.params, [], fun.body, ctx)

  defp entry({:fn, _pos, ids, body, captures}, _owner, ctx),
    do: entry("fn", ids, captures, body, ctx)

  defp entry(name, params, captures, body, ctx) do
    {slots, spilled} = slots(params, captures, body, ctx.boxed)

    # `slots` holds the slots of the locals in scope, and `free` the local
    # arguments that none of them has. A free argument can hold a value
    # that waits for another (see `expr/3`).
    free = Enum.to_list(0..(Shape.regs() - 1))
    ctx = Map.merge(ctx, %{all: slots, slots: %{}, free: free, try?: false, loop?: false})
    ctx = declare(params ++ captures, ctx)

    # A body that ends without `return` returns nil.
    finish = st(do: [nil | f])

    code = body(body, finish, ctx)
    # A call costs 1, and pays for the body's first run with it.
    cost = paid(1 + first_cost(body), ctx)

    # Give each boxed parameter its box before the body runs, in the
    # order of the parameters.
    code =
      params
      |> Enum.reverse()
      |> Enum.reduce(code, fn id, next ->
        if boxed?(id, ctx), do: box_param(slots[id], next), else: next
      end)

    code =
      captures
      |> Enum.with_index()
      |> Enum.reduce(code, fn {id, i}, next -> load_capture(slots[id], i, next) end)

    %Entry{name: name, arity: length(params), body: start(length(params), spilled, code, cost)}
  end

  defp box_param(slot, next) do
    by_slot slot do
      st do
        sync(f)
        value = get_slot()
        put_slot(Turn.alloc(Heap.new_box(value)))
        go(next, @in_dict)
      end
    end
  end

  # While an entry's first closures run, `k` is the lambda's captures.
  defp load_capture(slot, i, next) do
    by_slot slot do
      st do
        put_slot(elem(elem(k, 1), i))
        go(next, f)
      end
    end
  end

  # Returns the entry's `body` closure (see `Glebe.Code.Entry`) for
  # `arity` parameters and `spilled` locals kept in the tuple. It charges
  # `cost`, then runs `code`. Parameter `i` is in argument `i`, where the
  # caller put it.
  defp start(arity, spilled, code, cost) when arity <= @regs do
    over = if spilled > 0, do: :erlang.make_tuple(spilled, nil)

    st do
      paying(cost, do: begin(code, f, over))
    end
  end

  # The caller passes the parameters past the last argument as a list, in
  # the place of the tuple.
  defp start(_arity, spilled, code, cost) do
    st do
      init = spilled() |> Enum.with_index(1) |> Enum.map(fn {value, i} -> {i, value} end)
      over = :erlang.make_tuple(spilled, nil, init)
      paying(cost, do: begin(code, f, over))
    end
  end

  # Returns the fuel count `f` after charging `cost`. It counts down as
  # `Turn.charge/1` does.
  defp pay(f, cost) do
    left =
      case f do
        count when is_integer(count) -> count - cost
        _ -> :erlang.get(@left) - cost
      end

    if left < 0 do
      :erlang.put(@left, left)
      Turn.refill()
      @in_dict
    else
      left
    end
  end

  # Returns `ctx` with the locals `ids` in scope.
  defp declare(ids, ctx) do
    Enum.reduce(ids, ctx, fn id, ctx ->
      slot = Map.fetch!(ctx.all, id)

      free =
        case slot do
          {:reg, j} -> List.delete(ctx.free, j)
          {:over, _} -> ctx.free
        end

      %{ctx | slots: Map.put(ctx.slots, id, slot), free: free}
    end)
  end

  # Returns `{slots, spilled}`: a map from each local id the entry uses to
  # its slot (see `Glebe.Compile.Shape`), and how many slots are in the
  # tuple. Two locals share a local argument when one is last used before
  # the other is declared. Each `for` also gets a slot, under `{:for, id}`
  # for its first variable `id`, for the elements it hasn't reached yet,
  # unless its variable does the counting (see `counts?/2`).
  defp slots(params, captures, body, boxed) do
    # Parameters and captures have their values before the first
    # statement.
    locals = Map.new(params ++ captures, &{&1, {1, 0, 0}})
    {locals, _clock} = block(body, 1, boxed, {locals, 0})

    # Parameter `i` takes argument `i`.
    {in_regs, late} = Enum.split(params, Shape.regs())
    slots = in_regs |> Enum.with_index() |> Map.new(fn {id, j} -> {id, {:reg, j}} end)
    taken = for {id, j} <- Enum.with_index(in_regs), into: %{}, do: {j, [span(locals, id)]}

    # Each other local takes the first argument whose locals are all out
    # of use while it is in use. The locals used most choose first.
    # `taken` maps an argument to the spans of its locals.
    {slots, _taken, rest} =
      locals
      |> Map.drop(params)
      |> Enum.sort_by(fn {id, {weight, _, _}} -> {-weight, id} end)
      |> Enum.reduce({slots, taken, []}, fn {id, _}, {slots, taken, rest} ->
        span = span(locals, id)

        j =
          Enum.find(0..(Shape.regs() - 1), fn j ->
            not Enum.any?(Map.get(taken, j, []), &overlap?(&1, span))
          end)

        if j,
          do: {Map.put(slots, id, {:reg, j}), Map.update(taken, j, [span], &[span | &1]), rest},
          else: {slots, taken, [id | rest]}
      end)

    in_over = late ++ Enum.reverse(rest)
    over = in_over |> Enum.with_index(1) |> Map.new(fn {id, i} -> {id, {:over, i}} end)
    {Map.merge(slots, over), length(in_over)}
  end

  defp span(locals, id) do
    {_weight, from, to} = Map.fetch!(locals, id)
    {from, to}
  end

  defp overlap?({from, to}, {other_from, other_to}), do: from <= other_to and other_from <= to

  # Walks the block `stmts` and returns `{locals, clock}`. `locals` maps
  # each local to `{weight, from, to}`. `weight` counts its uses, a use in
  # a loop as 8 uses. `from` and `to` are the statements that declare it
  # and that use it last, as numbers that count statements in the order
  # they are written. `clock` is the number of the last statement so far.
  #
  # The slots of two locals are safe to share only if every use of each
  # is counted here. A use this walk missed would read the other local's
  # value.
  defp block(stmts, weight, boxed, acc), do: Enum.reduce(stmts, acc, &live(&1, weight, boxed, &2))

  defp live({:let, _, ids, expr}, weight, _boxed, {locals, clock}) when is_list(ids) do
    clock = clock + 1
    locals = uses(expr, weight, clock, locals)
    {Enum.reduce(ids, locals, &Map.put(&2, &1, {weight, clock, clock})), clock}
  end

  defp live({:if, _, clauses, else_body}, weight, boxed, {locals, clock}) do
    # Every condition runs before the body of its clause or of a later
    # one, so the conditions count as one statement before the bodies.
    clock = clock + 1
    locals = uses(Enum.map(clauses, &elem(&1, 0)), weight, clock, locals)

    Enum.reduce(Enum.map(clauses, &elem(&1, 1)) ++ [else_body || []], {locals, clock}, fn body,
                                                                                          acc ->
      block(body, weight, boxed, acc)
    end)
  end

  defp live({:while, _, cond, body}, weight, boxed, {locals, clock}) do
    start = clock + 1
    locals = uses(cond, weight * 8, start, locals)
    {locals, stop} = block(body, weight * 8, boxed, {locals, start})
    {repeated(locals, start, stop), stop}
  end

  defp live({:for, _, ids, iterable, body} = node, weight, boxed, {locals, clock})
       when is_list(ids) do
    # The iterable is worked out once, before the loop.
    locals = uses(iterable, weight, clock + 1, locals)
    start = clock + 2
    hidden = if counts?(node, boxed), do: ids, else: [{:for, hd(ids)} | ids]
    locals = Enum.reduce(hidden, locals, &Map.put(&2, &1, {weight * 8, start, start}))
    {locals, stop} = block(body, weight * 8, boxed, {locals, start})

    # The loop's own locals are in use until it ends.
    locals = Enum.reduce(hidden, locals, &used(&2, &1, 0, stop))
    {repeated(locals, start, stop), stop}
  end

  defp live({:try, _, body, catch_id, catch_body, finally_body}, weight, boxed, {locals, clock}) do
    {locals, clock} = block(body, weight, boxed, {locals, clock + 1})
    # The catch variable gets its value when the catch body starts.
    clock = clock + 1
    locals = if catch_id, do: Map.put(locals, catch_id, {weight, clock, clock}), else: locals
    {locals, clock} = block(catch_body || [], weight, boxed, {locals, clock})
    block(finally_body || [], weight, boxed, {locals, clock})
  end

  defp live(stmt, weight, _boxed, {locals, clock}),
    do: {uses(stmt, weight, clock + 1, locals), clock + 1}

  # Returns `locals` with every local that a loop uses, and that was
  # declared before it, in use until the loop ends. The loop is the
  # statements `start` to `stop`. A later iteration can use such a local
  # after any statement of the loop has run.
  defp repeated(locals, start, stop) do
    Map.new(locals, fn
      {id, {weight, from, to}} when from < start and to >= start -> {id, {weight, from, stop}}
      other -> other
    end)
  end

  # Counts each use of a local in the expression or simple statement
  # `tree`, which is part of statement `clock`. An assignment to a local
  # is a use of it. A lambda uses only the locals it captures; its body is
  # another entry.
  defp uses({:fn, _, ids, _body, captures}, weight, clock, locals)
       when is_list(ids) and is_list(captures),
       do: Enum.reduce(captures, locals, &used(&2, &1, weight, clock))

  defp uses({:local, _, id}, weight, clock, locals) when is_integer(id),
    do: used(locals, id, weight, clock)

  defp uses(tree, weight, clock, locals) when is_tuple(tree),
    do: uses(Tuple.to_list(tree), weight, clock, locals)

  defp uses(tree, weight, clock, locals) when is_list(tree),
    do: Enum.reduce(tree, locals, &uses(&1, weight, clock, &2))

  defp uses(_leaf, _weight, _clock, locals), do: locals

  defp used(locals, id, weight, clock) do
    Map.update!(locals, id, fn {total, from, to} -> {total + weight, from, max(to, clock)} end)
  end

  defp boxed?(id, ctx), do: MapSet.member?(ctx.boxed, id)

  # Returns the ids that need a box: those a lambda captures, and those
  # assigned anywhere inside a `try`.
  defp boxed(%Function{boxed: boxed, body: body}) do
    MapSet.union(boxed, MapSet.new(try_assigned(body, false)))
  end

  defp try_assigned({:try, _, _, _, _, _} = node, _inside?),
    do: node |> Tuple.to_list() |> try_assigned(true)

  defp try_assigned({:assign, _, _, {:local, _, id}, expr}, true),
    do: [id | try_assigned(expr, true)]

  defp try_assigned(tree, inside?) when is_tuple(tree),
    do: tree |> Tuple.to_list() |> try_assigned(inside?)

  defp try_assigned(tree, inside?) when is_list(tree),
    do: Enum.flat_map(tree, &try_assigned(&1, inside?))

  defp try_assigned(_, _), do: []

  # ---------------------------------------------------------------------
  # Statements
  #
  # Each function here takes `next`, the closure for what runs after the
  # statement, and returns the closure that starts the statement.

  @compounds [:if, :while, :for, :try]

  # Charge each straight-line run once, before its first statement, for
  # all of it. A run is a sequence of simple statements, followed by the
  # part of an if, while, for or try that always runs when it is reached:
  # an if's first condition, a while's first check of its condition, and a
  # for's iterable. The rest of a compound statement charges for itself as
  # it runs. A run that ends early by `return`, `break`, `continue` or an
  # error has paid for the statements it skipped, as the spec allows.
  #
  # A charge is a subtraction in the closure that goes on to the run,
  # where that closure can do it: a call's first closure, a branch, a
  # loop's head. Such a closure takes the run as a target,
  # `{code, cost}`, and pays `cost` before it calls `code`. Elsewhere a
  # closure of its own charges (see `charge/3`).

  # Returns the closure for `stmts`, which charges for its first run.
  defp block(stmts, next, ctx), do: charge(first_cost(stmts), body(stmts, next, ctx), ctx)

  # Returns the target for `stmts`.
  defp target(stmts, next, ctx), do: {body(stmts, next, ctx), paid(first_cost(stmts), ctx)}

  # Returns the cost of the first run of `stmts`.
  defp first_cost(stmts) do
    case runs(stmts) do
      [] -> 0
      [first | _] -> run_cost(first)
    end
  end

  # Returns the closure for `stmts` that leaves its first run unpaid, so
  # the caller pays `first_cost(stmts)` before it.
  defp body(stmts, next, ctx) do
    # Pair each statement with the locals in scope where it starts.
    {runs, _ctx} =
      stmts
      |> runs()
      |> Enum.map_reduce(ctx, fn run, ctx ->
        Enum.map_reduce(run, ctx, fn
          {:let, _, ids, _} = stmt, ctx -> {{stmt, ctx}, declare(ids, ctx)}
          stmt, ctx -> {{stmt, ctx}, ctx}
        end)
      end)

    {code, _cost} =
      runs
      |> Enum.reverse()
      |> Enum.reduce({next, 0}, fn run, after_run ->
        cost = run |> Enum.map(&elem(&1, 0)) |> run_cost()
        {run(run, after_run, ctx), paid(cost, ctx)}
      end)

    code
  end

  defp runs(stmts) do
    {runs, last} =
      Enum.reduce(stmts, {[], []}, fn stmt, {runs, current} ->
        if compound?(stmt),
          do: {[Enum.reverse([stmt | current]) | runs], []},
          else: {runs, [stmt | current]}
      end)

    Enum.reverse(if last == [], do: runs, else: [Enum.reverse(last) | runs])
  end

  defp run_cost(stmts), do: stmts |> Enum.map(&prepaid_cost/1) |> Enum.sum()

  # Returns the closure for the run `stmts`, unpaid. Each statement comes
  # with its own `ctx`. `after_run` is the target for what runs after the
  # run.
  defp run(stmts, {code, cost} = after_run, ctx) do
    next = charge(cost, code, ctx)

    stmts
    |> Enum.reverse()
    |> Enum.reduce(next, fn {stmt, ctx}, next ->
      # Only a run's last statement is compound, so what follows it is
      # `after_run`.
      if compound?(stmt),
        do: compound(stmt, next, after_run, ctx),
        else: simple(stmt, next, ctx)
    end)
  end

  # Returns what a statement's run pays for it in advance.
  defp prepaid_cost({:if, _, [{cond, _} | _], _}), do: count(cond)
  defp prepaid_cost({:for, _, _, iterable, _}), do: count(iterable)
  defp prepaid_cost({:while, _, cond, _}), do: count(cond)
  defp prepaid_cost({:try, _, _, _, _, _}), do: 0
  defp prepaid_cost(stmt), do: cost(stmt)

  defp compound?(stmt), do: elem(stmt, 0) in @compounds

  # Returns `cost` as the code charges it: nothing when it isn't metered.
  defp paid(cost, %{metered?: true}), do: cost
  defp paid(_cost, _ctx), do: 0

  # Returns a closure that charges `cost`, then runs `next`.
  defp charge(cost, next, %{metered?: true}) when cost > 0,
    do: st(do: paying(cost, do: go(next, f)))

  defp charge(_cost, next, _ctx), do: next

  # A `let` works out its value before its locals are in scope.
  defp simple({:let, _, [id], expr}, next, ctx),
    do: expr(expr, store(id, true, next, declare([id], ctx)), ctx)

  defp simple({:let, _, ids, expr}, next, ctx),
    do: expr(expr, unpack(ids, next, declare(ids, ctx)), ctx)

  defp simple({:assign, _, :=, {:local, _, id}, expr}, next, ctx),
    do: expr(expr, store(id, false, next, ctx), ctx)

  defp simple({:assign, pos, op, {:local, _, id} = target, expr}, next, ctx) do
    if boxed?(id, ctx) do
      combine = combine(op)
      quick = quick_combine(op)

      # Read the box after the assigned value is worked out, because
      # working it out can call a lambda that assigns the local.
      update =
        by_slot ctx.slots[id] do
          st assigned do
            {:obj, box} = get_slot()
            current = Heap.box_get(box)

            case quick.(current, assigned) do
              @slow ->
                sync(f)
                if Heap.box_set(box, combine.(current, assigned)), do: Turn.charge_stored()
                go(next, @in_dict)

              new ->
                Heap.box_set(box, new)
                go(next, f)
            end
          end
        end

      expr(expr, update, ctx)
    else
      # Nothing but an assignment changes a local without a box, so the
      # local can be read before the assigned value is worked out.
      expr({:binop, pos, operator(op), target, expr}, store(id, false, next, ctx), ctx)
    end
  end

  defp simple({:assign, _, :=, {:field, _, _, index}, expr}, next, ctx) do
    set =
      st value do
        Turn.set_field(index, value)
        go(next, f)
      end

    expr(expr, set, ctx)
  end

  defp simple({:assign, _, op, {:field, _, _, index}, expr}, next, ctx) do
    combine = combine(op)
    quick = quick_combine(op)

    # Read the field after the assigned value is worked out, because
    # working it out can call a helper that assigns the field.
    update =
      st assigned do
        current = Turn.field(index)

        case quick.(current, assigned) do
          @slow ->
            sync(f)
            Turn.set_field(index, combine.(current, assigned))
            go(next, @in_dict)

          new ->
            Turn.set_field(index, new)
            go(next, f)
        end
      end

    expr(expr, update, ctx)
  end

  defp simple({:assign, _, op, {:index, _, target, index}, expr}, next, ctx) do
    quick = quick_write(op)

    write =
      if op == := do
        &set/3
      else
        combine = combine(op)
        fn c, i, v -> set(c, i, combine.(get(c, i), v)) end
      end

    case {operand(target, ctx), operand(index, ctx)} do
      {container, key} when elem(container, 0) != :node and elem(key, 0) != :node ->
        # Neither the container nor the key needs working out, so only
        # the assigned value is passed along.
        assign =
          in_place container, key, value do
            case quick.(a, b, value) do
              @slow ->
                sync(f)
                write.(a, b, value)
                go(next, @in_dict)

              _ ->
                go(next, f)
            end
          end

        expr(expr, assign, ctx)

      _ ->
        assign =
          st [c, i, value] do
            case quick.(c, i, value) do
              @slow ->
                sync(f)
                write.(c, i, value)
                go(next, @in_dict)

              _ ->
                go(next, f)
            end
          end

        gather([target, index, expr], assign, ctx)
    end
  end

  # A function returns its value with the fuel count, `[value | f]`, so
  # the count stays out of the process dictionary across a call.
  defp simple({:return, _, nil}, _next, %{try?: false}), do: st(do: [nil | f])

  defp simple({:return, _, expr}, _next, %{try?: false} = ctx) do
    case expr do
      {:call, _, callee, _} ->
        # The result of a call of a function or helper is already the
        # pair to return (see `returning/1`).
        case callee(callee, ctx) do
          {:entry, _, _} -> expr(expr, :return, ctx)
          _ -> expr(expr, st(value, do: [value | f]), ctx)
        end

      _ ->
        # Read a local or a constant in the closure that returns it.
        unary operand(expr, ctx), ctx do
          [a | f]
        end
    end
  end

  # Inside a `try`, the closures run under the try's closure, which runs
  # `finally` before the function returns. Return what ended the body to
  # it: `{:return, value}`, `:break` or `:continue`.
  defp simple({:return, _, nil}, _next, _ctx) do
    st do
      sync(f)
      {:return, nil}
    end
  end

  defp simple({:return, _, expr}, _next, ctx) do
    return =
      st value do
        sync(f)
        {:return, value}
      end

    expr(expr, return, ctx)
  end

  defp simple({:break, _}, _next, %{loop?: true}), do: leave()

  defp simple({:break, _}, _next, _ctx) do
    st do
      sync(f)
      :break
    end
  end

  defp simple({:continue, _}, _next, %{loop?: true}), do: again()

  defp simple({:continue, _}, _next, _ctx) do
    st do
      sync(f)
      :continue
    end
  end

  defp simple({:raise, _, expr}, _next, ctx) do
    raise =
      st error do
        sync(f)
        check_error!(error)
        throw({:glebe_raise, error})
      end

    expr(expr, raise, ctx)
  end

  # An expression used as a statement, such as a call.
  defp simple(expr, next, ctx), do: expr(expr, st(_value, do: go(next, f)), ctx)

  # Returns a closure that takes a value, puts it in the local `id`, and
  # runs `next`. `declare?` says the local is new, so
  # a boxed one gets a new box.
  defp store(id, declare?, next, ctx) do
    cond do
      not boxed?(id, ctx) ->
        by_slot ctx.slots[id] do
          st value do
            put_slot(value)
            go(next, f)
          end
        end

      declare? ->
        by_slot ctx.slots[id] do
          st value do
            sync(f)
            put_slot(Turn.alloc(Heap.new_box(value)))
            go(next, @in_dict)
          end
        end

      true ->
        by_slot ctx.slots[id] do
          st value do
            {:obj, box} = get_slot()

            if is_leaf(value) do
              Heap.box_set(box, value)
              go(next, f)
            else
              sync(f)
              if Heap.box_set(box, value), do: Turn.charge_stored()
              go(next, @in_dict)
            end
          end
        end
    end
  end

  # Returns a closure that takes a tuple or list as its value, declares
  # `ids` from its elements, of which there must be exactly that
  # many, and runs `next`.
  defp unpack(ids, next, ctx) do
    n = length(ids)

    # Each closure takes the elements not yet bound.
    take =
      ids
      |> Enum.reverse()
      |> Enum.reduce(st([], do: go(next, f)), fn id, then ->
        if boxed?(id, ctx) do
          by_slot ctx.slots[id] do
            st [value | values] do
              put_slot(Turn.alloc(Heap.new_box(value)))
              go(then, f, k, values)
            end
          end
        else
          by_slot ctx.slots[id] do
            st [value | values] do
              put_slot(value)
              go(then, f, k, values)
            end
          end
        end
      end)

    st value do
      sync(f)
      values = elements(value)

      if length(values) != n do
        raise_error(:type, "can't unpack #{length(values)} values into #{n} names")
      end

      go(take, @in_dict, k, values)
    end
  end

  # `next` is the closure for what runs after the statement, and
  # `after_run` the target for the same code, for a closure that can pay
  # for it.
  defp compound({:if, _, clauses, else_body}, next, after_run, ctx) do
    otherwise = if else_body, do: target(else_body, next, ctx), else: after_run

    {first, 0} =
      clauses
      |> Enum.with_index()
      |> Enum.reverse()
      |> Enum.reduce(otherwise, fn {{cond, body}, i}, other ->
        branch = branch(cond, target(body, next, ctx), other, ctx)
        # The run that ends with this if has paid for the first condition.
        {branch, if(i == 0, do: 0, else: paid(count(cond), ctx))}
      end)

    first
  end

  # While a loop runs, `k` is `{head, after, k, last, body}`: the closure
  # that starts the next iteration or ends the loop, the closure for what
  # runs after the loop, the `k` that closure takes, the last integer of a
  # `for` over a range, and the closure for the loop's body. The head
  # takes the body from `k`, so the body can be built after the head and
  # end by calling it. A loop is then a chain of tail calls. `again/0` and
  # `leave/0` return the closures for `continue` and `break`.
  defp compound({:while, _, cond, body}, next, _after_run, ctx) do
    # The run that ends with this while has paid for the first check of
    # the condition. Each iteration pays for the check after it when its
    # body starts, so every check is paid without a charge of its own; one
    # that ends with `break` has paid for a check it skips.
    cost = paid(count(cond) + first_cost(body), ctx)

    head =
      deciding cond, ctx do
        paying(cost, do: go(elem(k, 4), f))
      else
        go(elem(k, 1), f, elem(k, 2))
      end

    body = body(body, head, %{ctx | loop?: true})
    st(do: go(head, f, {head, next, k, nil, body}))
  end

  defp compound({:for, _, ids, iterable, body} = node, next, _after_run, ctx) do
    # The run that ends with this for has paid for the iterable.
    counts? = counts?(node, ctx.boxed)
    hidden = {:for, hd(ids)}
    inner = declare(if(counts?, do: ids, else: [hidden | ids]), %{ctx | loop?: true})
    # Charge 1 per iteration.
    cost = paid(1 + first_cost(body), ctx)

    if counts? do
      [id] = ids

      # The loop variable holds the integer of the iteration before.
      step =
        by_slot inner.slots[id] do
          st do
            case get_slot() + 1 do
              i when i <= elem(k, 3) ->
                put_slot(i)
                paying(cost, do: go(elem(k, 4), f))

              _ ->
                go(elem(k, 1), f, elem(k, 2))
            end
          end
        end

      body = body(body, step, inner)

      # Because of `counts?/2`, we know the iterable is a range.
      start =
        by_slot inner.slots[id] do
          st all do
            {from, last} = iteration(all)
            put_slot(from - 1)
            go(step, f, {step, next, k, last, body})
          end
        end

      expr(iterable, start, ctx)
    else
      # The slot holds the next integer of a range, the bytes of a bytes
      # value that the loop hasn't reached, as a binary, or the elements
      # of anything else that it hasn't reached, as a list. In `k`, a
      # range has a last integer and anything else has nil there, and the
      # body's place holds the closure that takes an element and binds it.
      slot = inner.slots[hidden]

      step =
        by_slot slot do
          st do
            case get_slot() do
              [item | items] ->
                put_slot(items)
                paying(cost, do: go(elem(k, 4), f, k, item))

              i when is_integer(i) and i <= elem(k, 3) ->
                put_slot(i + 1)
                paying(cost, do: go(elem(k, 4), f, k, i))

              <<byte, rest::binary>> ->
                put_slot(rest)
                paying(cost, do: go(elem(k, 4), f, k, byte))

              _ ->
                go(elem(k, 1), f, elem(k, 2))
            end
          end
        end

      body = body(body, step, inner)

      bind =
        case ids do
          [id] -> store(id, true, body, inner)
          ids -> unpack(ids, body, inner)
        end

      start =
        by_slot slot do
          st all do
            case all do
              {:range, _, _, _} ->
                {from, last} = iteration(all)
                put_slot(from)
                go(step, f, {step, next, k, last, bind})

              {:bytes, data} ->
                put_slot(data)
                go(step, f, {step, next, k, nil, bind})

              _ ->
                sync(f)
                put_slot(iteration(all))
                go(step, @in_dict, {step, next, k, nil, bind})
            end
          end
        end

      expr(iterable, start, ctx)
    end
  end

  defp compound({:try, _, body, catch_id, catch_body, finally_body}, next, _after_run, ctx) do
    # The body's closures run under this statement's closure, so they
    # return what ended the body instead of calling what runs next. A
    # loop that starts inside the body is still a chain of calls.
    inner = %{ctx | try?: true, loop?: false}

    done =
      st do
        sync(f)
        :ok
      end

    body = block(body, done, inner)

    handler =
      if catch_body do
        caught = declare([catch_id], inner)
        store(catch_id, true, block(catch_body, done, caught), caught)
      end

    finally = finally_body && block(finally_body, done, inner)
    in_loop? = ctx.loop?
    in_try? = ctx.try?

    # The locals a try assigns are boxed, so `finally` and the code after
    # the try see their new values through the locals as they were before
    # it. After the body, the fuel count is in the process dictionary: a
    # throw leaves it there, and `done` puts it there.
    st do
      outcome = attempt(fn -> go(body, f, nil) end)

      outcome =
        case outcome do
          {:thrown, thrown} when handler != nil ->
            attempt(fn -> go(handler, @in_dict, nil, error_value(thrown)) end)

          _ ->
            outcome
        end

      # A `return`, `break` or `continue` in `finally` replaces what the
      # try was doing, as in Python.
      outcome =
        if finally do
          case go(finally, @in_dict, nil) do
            :ok -> outcome
            other -> other
          end
        else
          outcome
        end

      case outcome do
        :ok -> go(next, @in_dict)
        {:thrown, thrown} -> throw(thrown)
        {:return, value} -> if in_try?, do: outcome, else: [value | @in_dict]
        :break -> if in_loop?, do: go(elem(k, 1), @in_dict, elem(k, 2)), else: :break
        :continue -> if in_loop?, do: go(elem(k, 0), @in_dict), else: :continue
      end
    end
  end

  # Returns true when the variable of the `for` loop `node` can do the
  # loop's counting: the loop is over a range written in place, and its
  # body can't change the variable, which no lambda captures. `boxed` is
  # what `boxed/1` returns.
  defp counts?({:for, _, [id], {:range, _, _, _, _}, body}, boxed),
    do: not MapSet.member?(boxed, id) and not assigns?(body, id)

  defp counts?(_node, _boxed), do: false

  defp assigns?({:assign, _, _, {:local, _, id}, _}, id), do: true
  defp assigns?(tree, id) when is_tuple(tree), do: tree |> Tuple.to_list() |> assigns?(id)
  defp assigns?(tree, id) when is_list(tree), do: Enum.any?(tree, &assigns?(&1, id))
  defp assigns?(_leaf, _id), do: false

  # Returns a closure that runs the target `yes` when `cond` is true and
  # the target `no` otherwise.
  defp branch(cond, {yes, yes_cost}, {no, no_cost}, ctx) do
    deciding cond, ctx do
      paying(yes_cost, do: go(yes, f))
    else
      paying(no_cost, do: go(no, f))
    end
  end

  # Returns the closure that starts a loop's next iteration.
  defp again, do: st(do: go(elem(k, 0), f))

  # Returns the closure that ends a loop.
  defp leave, do: st(do: go(elem(k, 1), f, elem(k, 2)))

  # Runs `fun` and returns its result, or `{:thrown, thrown}` for an
  # error the program can catch. Running out of fuel is thrown as an atom
  # and passes through, so no `catch` or `finally` runs for it.
  defp attempt(fun) do
    fun.()
  catch
    {:glebe_raise, _} = thrown -> {:thrown, thrown}
    {:glebe_error, _, _} = thrown -> {:thrown, thrown}
  end

  def error_value({:glebe_raise, value}), do: value

  def error_value({:glebe_error, kind, message}),
    do: Turn.alloc(Heap.new_map([{"kind", Atom.to_string(kind)}, {"message", message}]))

  defp check_error!({:obj, id} = error) do
    if Heap.kind(id) != :map or not is_binary(fetch(id, "kind")) do
      raise_error(
        :type,
        ~s(raise takes a map with a "kind" string, not #{Ops.show(error, limit: 200)})
      )
    end
  end

  defp check_error!(error) do
    raise_error(
      :type,
      ~s(raise takes a map with a "kind" string, not #{Ops.describe(error)})
    )
  end

  defp fetch(id, key) do
    case Heap.map_fetch(id, key) do
      {:ok, value} -> value
      :error -> nil
    end
  end

  # Returns the elements a `for` loops over: a list's elements and a map's
  # keys as they were when the loop started, a tuple's elements, or
  # `{from, last}` for a range's integers. A `for` reads the bytes of a
  # bytes value itself.
  defp iteration({:obj, id}) do
    case Heap.kind(id) do
      :list -> Heap.list_items(id)
      :map -> id |> Heap.map_entries() |> Enum.map(&elem(&1, 0))
    end
  end

  defp iteration({:tup, elements, _}), do: Tuple.to_list(elements)
  defp iteration({:range, from, to, true}), do: {from, to}
  defp iteration({:range, from, to, false}), do: {from, to - 1}

  defp iteration(value) do
    raise_error(
      :type,
      "for takes a list, map, tuple, range or bytes, not #{Ops.describe(value)}"
    )
  end

  defp elements({:tup, elements, _}), do: Tuple.to_list(elements)

  defp elements({:obj, id} = value) do
    if Heap.kind(id) == :list,
      do: Heap.list_items(id),
      else: raise_error(:type, "can't unpack #{Ops.describe(value)}")
  end

  defp elements(value), do: raise_error(:type, "can't unpack #{Ops.describe(value)}")

  # ---------------------------------------------------------------------
  # Assignment

  # Returns the function that an assignment operator other than `=`
  # applies to the current value and the assigned one.
  defp combine(:"+="), do: &add/2
  defp combine(:"-="), do: fn a, b -> Ops.binary(:-, a, b) end
  defp combine(:"*="), do: fn a, b -> Ops.binary(:*, a, b) end
  defp combine(:"/="), do: fn a, b -> Ops.binary(:/, a, b) end

  # Returns the binary operator an assignment operator applies.
  defp operator(:"+="), do: :+
  defp operator(:"-="), do: :-
  defp operator(:"*="), do: :*
  defp operator(:"/="), do: :/

  # Charges for the bytes of a string `+` builds, so joining strings in a
  # loop can't build a large string for one unit of fuel per step.
  defp add(a, b) when is_integer(a) and is_integer(b), do: small(a + b)

  defp add(a, b) when is_binary(a) and is_binary(b) do
    Cost.charge("+", byte_size(a) + byte_size(b))
    a <> b
  end

  defp add({:bytes, a}, {:bytes, b}) do
    Cost.charge("+", byte_size(a) + byte_size(b))
    {:bytes, a <> b}
  end

  defp add(a, b), do: Ops.binary(:+, a, b)

  # Returns whether `a is b`: the same object for lists and maps, and the
  # same value for anything else.
  def identical?({:obj, a}, {:obj, b}), do: a == b
  def identical?(a, b), do: Ops.same?(a, b, &Cost.charge_compare/1)

  def get({:obj, id}, key), do: Heap.get(id, key, &Cost.charge_key/1)

  def get({:tup, elements, _}, key),
    do: elem(elements, Heap.index!(key, tuple_size(elements), "tuple"))

  def get({:bytes, data}, key), do: :binary.at(data, Heap.index!(key, byte_size(data), "bytes"))
  def get(container, _key), do: not_indexable(container)

  def set({:obj, id}, key, value) do
    if Heap.set(id, key, value, &Cost.charge_key/1), do: Turn.charge_stored()
    :ok
  end

  def set({:tup, _, _}, _key, _value), do: raise_error(:type, "a tuple can't change")
  def set({:bytes, _}, _key, _value), do: raise_error(:type, "bytes can't change")
  def set(container, _key, _value), do: not_indexable(container)

  defp not_indexable(value),
    do: raise_error(:type, "#{Ops.describe(value)} can't be indexed")

  # ---------------------------------------------------------------------
  # Expressions
  #
  # `expr(node, to, ctx)` returns the closure that works out the value of
  # `node` and calls the closure `to` with it. It doesn't return the
  # value to the closure that called it. So no closure waits for another,
  # and the BEAM saves no locals on its stack between them.
  #
  # A closure does its operation itself, and leaves the fuel count where
  # it is, when the operation can't raise or charge: adding two small
  # integers, say, or reading an element that is there. Otherwise it
  # writes the count back first and calls the function that does the
  # operation for any values (see `pass/1` and `pass_slow/1`).
  #
  # A closure that calls a function and then goes on saves every local
  # on the stack around the call, on each path that joins the one with
  # the call. So the code here keeps a call on a path of its own that
  # ends by calling the next closure, and the path without a call saves
  # nothing.
  #
  # `to` gets the `k` that the expression's closure was called with.
  #
  # In `f(x) + g(y)` the first value must wait while the second is worked
  # out. It waits in a local argument that no local in scope has, and
  # each closure passes it on with the locals. No local comes into scope
  # inside an expression, so we know that nothing else stores to that
  # argument while the value waits. A value that waits while another
  # already does takes the next such argument. When none is left, the
  # value waits at the head of `k`, which is a list until the value is
  # taken off again.

  defp expr(node, to, ctx) do
    # Keep the left value of two that both need working out in a local
    # argument that no local in scope has, when there is one. The closure
    # for the operation then reads it there as it reads a local.
    with [j | free] <- ctx.free,
         {left, right, rebuild} <- pair(node),
         {:node, _} <- operand(left, ctx),
         {:node, _} <- operand(right, ctx) do
      # The right operand can't use argument `j`. The left one can,
      # because its value is stored only once it is worked out.
      rest = plain(rebuild.({:kept, j}), to, %{ctx | free: free})
      expr(left, keep({:reg, j}, rest), ctx)
    else
      _ -> plain(node, to, ctx)
    end
  end

  # Returns the two operands of a node that works them out in order, and
  # a function that builds the same node with another left operand.
  # Returns nil for any other node.
  defp pair({:binop, pos, op, left, right}) when op not in [:&&, :||],
    do: {left, right, &{:binop, pos, op, &1, right}}

  defp pair({:index, pos, left, right}), do: {left, right, &{:index, pos, &1, right}}

  defp pair({:range, pos, left, right, inclusive?}),
    do: {left, right, &{:range, pos, &1, right, inclusive?}}

  defp pair({:call, pos, callee, [left, right]}),
    do: {left, right, &{:call, pos, callee, [&1, right]}}

  defp pair({kind, pos, [left, right]}) when kind in [:tuple, :list],
    do: {left, right, &{kind, pos, [&1, right]}}

  defp pair(_node), do: nil

  # Returns the closure that stores its value in the slot `slot` and
  # calls the closure `next`.
  defp keep(slot, next) do
    by_slot slot do
      st value do
        put_slot(value)
        go(next, f)
      end
    end
  end

  defp plain({:lit, _, value}, to, _ctx), do: st(do: pass(value))

  defp plain({:sym, _, name}, to, _ctx) do
    value = Ops.symbol(name)
    st(do: pass(value))
  end

  defp plain({:local, _, id}, to, ctx) do
    if boxed?(id, ctx) do
      by_slot ctx.slots[id] do
        st do
          {:obj, box} = get_slot()
          pass(Heap.box_value(box))
        end
      end
    else
      by_slot ctx.slots[id] do
        st(do: pass(get_slot()))
      end
    end
  end

  defp plain({:field, _, _, index}, to, _ctx) do
    # Read the field as `Turn.field/1` does, without a call.
    position = index + 1
    st(do: pass(:erlang.element(position, :erlang.get(@fields))))
  end

  defp plain({:this, _}, to, _ctx), do: st(do: pass(Turn.this()))

  defp plain({:const, _, path, name} = node, to, ctx) do
    case operand(node, ctx) do
      {:const, value} ->
        st(do: pass(value))

      {:node, _} ->
        # Build a constant that isn't a scalar (a tuple, range or lambda)
        # on each read.
        layout = ctx.layouts[path]
        index = layout.constants[name]
        hash = layout.module.hash
        key = Code.key(hash)
        st(do: pass_slow(Code.call(key, hash, index, [])))
    end
  end

  defp plain({:fn_ref, _, path, name}, to, ctx) do
    layout = ctx.layouts[path]
    value = {:fn, layout.module.hash, layout.functions[name], {:tup, {}, 0}}
    st(do: pass(value))
  end

  defp plain({:def_ref, _, path, name}, to, ctx) do
    layout = ctx.layouts[path]
    value = {:def, layout.module.hash, layout.actors[name].index}
    st(do: pass(value))
  end

  defp plain({:helper, _, name}, to, ctx) do
    value = {:fn, ctx.hash, ctx.actor.helpers[name], {:tup, {}, 0}}
    st(do: pass(value))
  end

  defp plain({:builtin, _, module, name}, to, _ctx) do
    value = {:builtin, module, name}
    st(do: pass(value))
  end

  # Build tuples of one and two elements without a list, since pairs are
  # common.
  defp plain({:tuple, _, [x]}, to, ctx) do
    unary operand(x, ctx), ctx do
      pass_slow(Ops.tuple_of({a}))
    end
  end

  defp plain({:tuple, _, [x, y]}, to, ctx) do
    binary operand(x, ctx), operand(y, ctx), ctx do
      pass_slow(Ops.tuple_of({a, b}))
    end
  end

  defp plain({:tuple, _, [_, _, _] = items}, to, ctx) do
    # Build a tuple of three without a list of its elements, as the two
    # clauses above do, because small tuples are common.
    {[x, y, z], steps} = places(items, ctx)

    build =
      st value do
        c = place_value(z, value, k)
        k = after_place(z, k)
        b = place_value(y, value, k)
        k = after_place(y, k)
        a = place_value(x, value, k)
        k = after_place(x, k)
        pass_slow(Ops.tuple_of({a, b, c}))
      end

    chain(steps, build)
  end

  defp plain({:tuple, _, items}, to, ctx),
    do: gather(items, st(values, do: pass_slow(Ops.tuple(values))), ctx)

  defp plain({:list, _, items}, to, ctx),
    do: gather(items, st(values, do: pass_slow(Turn.alloc(Heap.new_list(values)))), ctx)

  defp plain({:map, _, pairs}, to, ctx) do
    # Work out each key, then its value.
    parts = Enum.flat_map(pairs, fn {key, value} -> [key, value] end)

    build =
      st values do
        pairs = values |> Enum.chunk_every(2) |> Enum.map(&List.to_tuple/1)
        pass_slow(Turn.alloc(Heap.new_map(pairs, &Cost.charge_key/1)))
      end

    gather(parts, build, ctx)
  end

  defp plain({:range, _, from, to_node, inclusive?}, to, ctx) do
    slow = fn _, _ -> raise_error(:type, "a range's ends must be integers") end

    binary operand(from, ctx), operand(to_node, ctx), ctx do
      if is_integer(a) and is_integer(b),
        do: pass({:range, a, b, inclusive?}),
        else: hand(general(slow, a, b, to), f, k)
    end
  end

  # `&&` and `||` give the left value when it decides, and the right
  # value otherwise.
  defp plain({:binop, _, :&&, left, right}, to, ctx) do
    right = expr(right, to, ctx)

    decide =
      st a do
        if_truthy(a, do: go(right, f), else: pass(a))
      end

    expr(left, decide, ctx)
  end

  defp plain({:binop, _, :||, left, right}, to, ctx) do
    right = expr(right, to, ctx)

    decide =
      st a do
        if_truthy(a, do: pass(a), else: go(right, f))
      end

    expr(left, decide, ctx)
  end

  defp plain({:binop, _, :is, left, right}, to, ctx) do
    slow = &identical?/2

    binary operand(left, ctx), operand(right, ctx), ctx do
      hand(general(slow, a, b, to), f, k)
    end
  end

  defp plain({:binop, _, op, left, right}, to, ctx) when op in [:==, :!=] do
    # What the operator gives for operands that are equal, and for
    # operands that aren't. Each closure tests and then passes one of the
    # two, because the BEAM tests `==` faster than it builds its result.
    same = op == :==
    different = not same

    case {scalar(left), scalar(right)} do
      {nil, nil} ->
        slow = fn a, b -> equal?(a, b) == same end

        binary operand(left, ctx), operand(right, ctx), ctx do
          case a do
            _ when is_number(a) and is_number(b) ->
              if a == b, do: pass(same), else: pass(different)

            # A symbol is equal only to a symbol with its number and,
            # when the number is negative, its name (see
            # `Ops.symbol_number/1`).
            {:sym, number, name} ->
              case b do
                {:sym, ^number, other} when number >= 0 or other == name -> pass(same)
                _ -> pass(different)
              end

            _ ->
              hand(general(slow, a, b, to), f, k)
          end
        end

      {nil, {constant}} ->
        equals_constant(left, constant, same, to, ctx)

      {{constant}, _} ->
        equals_constant(right, constant, same, to, ctx)
    end
  end

  # Returns the closure that passes `same` to `to` when the value of
  # `node` is `==` to `constant`, a value from `scalar/1`, and
  # `not same` otherwise.
  defp equals_constant(node, {:sym, number, name}, same, to, ctx) do
    different = not same

    # Match the symbol's number, which is a small integer, so the BEAM
    # compares it without a call. Comparing two whole symbols calls the
    # runtime, as comparing two names does: 11 ns, where this takes 1.
    # A number that isn't negative belongs to one name only (see
    # `Ops.symbol_number/1`), so only a longer name is compared.
    unary operand(node, ctx), ctx do
      case a do
        {:sym, ^number, other} when number >= 0 or other == name -> pass(same)
        _ -> pass(different)
      end
    end
  end

  defp equals_constant(node, constant, same, to, ctx) do
    different = not same

    # A number compares by value with any number and is unequal to
    # anything else, and Erlang's `==` does the same.
    unary operand(node, ctx), ctx do
      if a == constant, do: pass(same), else: pass(different)
    end
  end

  for {op, accept} <- [<: [:lt], <=: [:lt, :eq], >: [:gt], >=: [:gt, :eq]] do
    defp plain({:binop, _, unquote(op), left, right}, to, ctx) do
      slow =
        fn a, b ->
          Ops.compare(unquote(op), a, b, &Cost.charge_compare/1) in unquote(accept)
        end

      binary operand(left, ctx), operand(right, ctx), ctx do
        if is_number(a) and is_number(b),
          do: pass(unquote(op)(a, b)),
          else: hand(general(slow, a, b, to), f, k)
      end
    end
  end

  for op <- [:+, :-, :*] do
    defp plain({:binop, _, unquote(op), left, right}, to, ctx) do
      slow =
        unquote(
          if op == :+, do: quote(do: &add/2), else: quote(do: &Ops.binary(unquote(op), &1, &2))
        )

      binary operand(left, ctx), operand(right, ctx), ctx do
        if is_integer(a) and is_integer(b) do
          case unquote(op)(a, b) do
            # A result this large has a cap to check, which can raise.
            # `slow` works the result out again. Handing it `n` would
            # save that, and it makes this closure capture one more
            # value, which slows a loop that adds small integers by a
            # tenth.
            n when n > @small_max or n < -@small_max -> hand(general(slow, a, b, to), f, k)
            n -> pass(n)
          end
        else
          hand(general(slow, a, b, to), f, k)
        end
      end
    end
  end

  defp plain({:binop, _, :%, left, right}, to, ctx) do
    slow = &Ops.binary(:%, &1, &2)

    binary operand(left, ctx), operand(right, ctx), ctx do
      if is_integer(a) and is_integer(b) and b != 0 do
        # A floored modulo of integers is no larger than the divisor, so
        # it needs no check against the cap. Work it out here as
        # `Integer.mod/2` does, without a call.
        case rem(a, b) do
          n when n * b < 0 -> pass(n + b)
          n -> pass(n)
        end
      else
        hand(general(slow, a, b, to), f, k)
      end
    end
  end

  defp plain({:binop, _, op, left, right}, to, ctx) do
    binary operand(left, ctx), operand(right, ctx), ctx do
      pass_slow(Ops.binary(op, a, b))
    end
  end

  defp plain({:unop, _, :!, operand}, to, ctx) do
    unary operand(operand, ctx), ctx do
      if_truthy(a, do: pass(false), else: pass(true))
    end
  end

  defp plain({:unop, _, :-, operand}, to, ctx) do
    unary operand(operand, ctx), ctx do
      if is_number(a), do: pass(-a), else: pass_slow(Ops.unary(:-, a))
    end
  end

  defp plain({:index, _, target, index}, to, ctx) do
    slow = &get/2

    binary operand(target, ctx), operand(index, ctx), ctx do
      case a do
        # Read a byte with a match. It fails for an index that isn't an
        # integer from 0 up to the last byte's. The match calls nothing,
        # but the BEAM builds a 5-word match context for it, which is
        # garbage straight away. `:binary.at/2` builds nothing, and as a
        # call it makes this closure save every local on the stack: a
        # loop that reads a byte per pass takes 1.3 to 2.3 ns longer.
        {:bytes, <<_::binary-size(b), byte, _::binary>>} ->
          pass(byte)

        _ ->
          # Read an element of a short list or of a tuple, or an entry
          # of a map, here, because the read calls nothing, so this
          # closure saves nothing on the stack. `s = xs[i]` on a list of 4 takes 8.5 ns through
          # `quick_get/2` and 4.3 ns here.
          found =
            case a do
              {:obj, id} ->
                Heap.quick_element(id, b, @slow)

              {:tup, elements, _} when is_integer(b) and b >= 0 and b < tuple_size(elements) ->
                :erlang.element(b + 1, elements)

              _ ->
                @slow
            end

          case found do
            @slow ->
              case quick_get(a, b) do
                @slow -> hand(general(slow, a, b, to), f, k)
                value -> pass(value)
              end

            value ->
              pass(value)
          end
      end
    end
  end

  defp plain({:call, _, {:builtin, _, module, name} = callee, args}, to, ctx)
       when length(args) <= 3 do
    # Call a built-in that has a function of its own directly, after
    # trying the function from `quick_builtin/3` if it has one.
    fun = Glebe.Builtins.Impl.direct(module, name, length(args))
    quick = quick_builtin(module, name, length(args))

    case args do
      _ when fun == nil ->
        call(callee, args, to, ctx)

      [] ->
        st(do: pass_slow(fun.()))

      [x] when quick == nil ->
        unary operand(x, ctx), ctx do
          pass_slow(fun.(a))
        end

      [x] ->
        unary operand(x, ctx), ctx do
          case quick.(a) do
            @slow -> pass_slow(fun.(a))
            value -> pass(value)
          end
        end

      [x, y] ->
        quick = quick || fn _, _ -> @slow end
        slow = fun

        binary operand(x, ctx), operand(y, ctx), ctx do
          case quick.(a, b) do
            @slow -> hand(general(slow, a, b, to), f, k)
            value -> pass(value)
          end
        end

      [x, y, z] ->
        quick = quick || fn _, _, _ -> @slow end

        case {operand(x, ctx), operand(y, ctx)} do
          {left, right} when elem(left, 0) != :node and elem(right, 0) != :node ->
            # Neither of the first two arguments needs working out, so
            # only the third is passed along.
            finish =
              in_place left, right, c do
                case quick.(a, b, c) do
                  @slow -> pass_slow(fun.(a, b, c))
                  value -> pass(value)
                end
              end

            expr(z, finish, ctx)

          _ ->
            finish =
              st [a, b, c] do
                case quick.(a, b, c) do
                  @slow -> pass_slow(fun.(a, b, c))
                  value -> pass(value)
                end
              end

            gather(args, finish, ctx)
        end
    end
  end

  defp plain({:call, _, callee, args}, to, ctx), do: call(callee, args, to, ctx)

  defp plain({:fn, pos, _, _, captures}, to, ctx) do
    hash = ctx.hash
    index = ctx.layout.lambdas[pos]

    # A captured local is boxed, so its slot holds the box.
    slots = Enum.map(captures, &ctx.slots[&1])
    st(do: pass_slow({:fn, hash, index, Ops.tuple(slot_values(slots))}))
  end

  # Calls the closure `to` with `fun.(a, b)`, after writing the fuel count
  # back. An operation with two operands has one closure for each pair of
  # places the operands can be. They all call this function for operands
  # they can't handle themselves, which keeps each of them small. The
  # operands come as arguments, because a list or tuple that held them
  # would be built on every string concatenation and on every call of a
  # built-in that has no function without a cost.
  defst general(fun, a, b, to) do
    sync(f)
    go(to, @in_dict, k, fun.(a, b))
  end

  # Returns the closure that works out `nodes` in order and calls the
  # closure `to` with the list of their values.
  defp gather([], to, _ctx), do: st(do: go(to, f, k, []))

  defp gather([x], to, ctx) do
    unary operand(x, ctx), ctx do
      go(to, f, k, [a])
    end
  end

  defp gather([x, y], to, ctx) do
    binary operand(x, ctx), operand(y, ctx), ctx do
      go(to, f, k, [a, b])
    end
  end

  defp gather(nodes, to, ctx) do
    {places, steps} = places(nodes, ctx)

    # Read the places from the last to the first, because the values at
    # the head of `k` come off in that order.
    collect =
      case places do
        [x, y, z] ->
          st value do
            c = place_value(z, value, k)
            k = after_place(z, k)
            b = place_value(y, value, k)
            k = after_place(y, k)
            a = place_value(x, value, k)
            k = after_place(x, k)
            go(to, f, k, [a, b, c])
          end

        [w, x, y, z] ->
          st value do
            d = place_value(z, value, k)
            k = after_place(z, k)
            c = place_value(y, value, k)
            k = after_place(y, k)
            b = place_value(x, value, k)
            k = after_place(x, k)
            a = place_value(w, value, k)
            k = after_place(w, k)
            go(to, f, k, [a, b, c, d])
          end

        _ ->
          reversed = Enum.reverse(places)
          st(value, do: hand(collect(reversed, [], value, to), f, k))
      end

    chain(steps, collect)
  end

  # Returns a place for each of `nodes` (see `Shape.place_value/3`), and
  # the steps that `chain/2` takes to work out those that need it. A local
  # with an argument of its own and a constant are read where they are:
  # because such a local can't change while an expression is worked out,
  # we know that reading it late gives the value it had at its turn. The
  # last of the other nodes hands its value to the closure that reads the
  # places. Each one before it leaves its value in a local argument that
  # no local in scope has, or at the head of `k` when none is left.
  #
  # A step is `{node, how, ctx}`. `ctx` leaves out the arguments that hold
  # the values of the nodes before it.
  defp places(nodes, ctx) do
    operands = Enum.map(nodes, &operand(&1, ctx))
    count = Enum.count(operands, &match?({:node, _}, &1))

    {both, _} =
      Enum.map_reduce(operands, {count, ctx}, fn
        {:node, node}, {1, ctx} ->
          {{:value, {node, :value, ctx}}, {0, ctx}}

        {:node, node}, {left, %{free: [j | free]} = ctx} ->
          {{{:reg, j}, {node, {:keep, j}, ctx}}, {left - 1, %{ctx | free: free}}}

        {:node, node}, {left, ctx} ->
          {{:waiting, {node, :push, ctx}}, {left - 1, ctx}}

        operand, acc ->
          {{operand, nil}, acc}
      end)

    {Enum.map(both, &elem(&1, 0)), for({_place, step} <- both, step != nil, do: step)}
  end

  # Returns the closure that takes `steps` in order, as `places/2`
  # describes them, and then calls the closure `collect`.
  defp chain(steps, collect) do
    steps
    |> Enum.reverse()
    |> Enum.reduce(collect, fn
      {node, :value, ctx}, next -> expr(node, next, ctx)
      {node, {:keep, j}, ctx}, next -> expr(node, keep({:reg, j}, next), ctx)
      {node, :push, ctx}, next -> expr(node, st(value, do: go(next, f, [value | k])), ctx)
    end)
  end

  # Calls the closure `to` with the values at `places`, a list whose last
  # place comes first, in front of `values`. `value` is the value for the
  # place `:value`.
  defst collect(places, values, value, to) do
    case places do
      [] ->
        go(to, f, k, values)

      [place | places] ->
        found = place_value(place, value, k)
        k = after_place(place, k)
        hand(collect(places, [found | values], value, to), f, k)
    end
  end

  # Returns the closure for a call of `callee` with the argument nodes
  # `args`. The arguments are worked out before a callee that isn't known
  # until the call.
  defp call(callee, args, to, ctx) do
    case callee(callee, ctx) do
      {:entry, key, index} when length(args) <= 2 ->
        # Put the arguments where the entry's parameters are, and pass
        # the fuel count in and take it back with the result.
        case args do
          [] ->
            st do
              m = callee_bodies(key)
              returning(enter(elem(m, index), f, [], @none, m))
            end

          [x] ->
            unary operand(x, ctx), ctx do
              m = callee_bodies(key)
              returning(enter(elem(m, index), f, [a], @none, m))
            end

          [x, y] ->
            binary operand(x, ctx), operand(y, ctx), ctx do
              m = callee_bodies(key)
              returning(enter(elem(m, index), f, [a, b], @none, m))
            end
        end

      {:entry, key, index} when length(args) <= 4 ->
        # Read three or four arguments from their places, as `gather/3`
        # does, without a list of them.
        {places, steps} = places(args, ctx)

        call =
          case places do
            [x, y, z] ->
              st value do
                c = place_value(z, value, k)
                k = after_place(z, k)
                b = place_value(y, value, k)
                k = after_place(y, k)
                a = place_value(x, value, k)
                k = after_place(x, k)
                m = callee_bodies(key)
                returning(enter(elem(m, index), f, [a, b, c], @none, m))
              end

            [w, x, y, z] ->
              st value do
                d = place_value(z, value, k)
                k = after_place(z, k)
                c = place_value(y, value, k)
                k = after_place(y, k)
                b = place_value(x, value, k)
                k = after_place(x, k)
                a = place_value(w, value, k)
                k = after_place(w, k)
                m = callee_bodies(key)
                returning(enter(elem(m, index), f, [a, b, c, d], @none, m))
              end
          end

        chain(steps, call)

      {:entry, key, index} ->
        call =
          st values do
            m = callee_bodies(key)
            returning(Code.enter(elem(m, index), f, values, @none, m))
          end

        gather(args, call, ctx)

      {:known, fun} ->
        # Build the argument list of one or two arguments in the closure
        # that reads them.
        case args do
          [x] ->
            unary operand(x, ctx), ctx do
              pass_slow(fun.([a]))
            end

          [x, y] ->
            binary operand(x, ctx), operand(y, ctx), ctx do
              pass_slow(fun.([a, b]))
            end

          _ ->
            gather(args, st(values, do: pass_slow(fun.(values))), ctx)
        end

      :value ->
        # A function value made from this module's code, a lambda mostly,
        # names an entry whose body is in the closure's own tuple of
        # bodies. Call it as a function is called, after checking that it
        # takes this many arguments. Its hash is then the very term
        # `hash` is, so comparing the two takes no time.
        hash = ctx.hash
        arities = ctx.arities
        arity = length(args)

        case {operand(callee, ctx), args} do
          {fun, [x]} when elem(fun, 0) == :reg ->
            slow = fn fun, x -> Code.apply_value(fun, [x]) end

            binary fun, operand(x, ctx), ctx do
              case a do
                {:fn, found, index, captures} when found == hash and elem(arities, index) == 1 ->
                  [value | f] = enter(elem(bodies(), index), f, [b], captures, bodies())
                  go(to, f, k, value)

                {:fn, _, _, _} ->
                  hand(apply_other(a, [b], to), f, k)

                _ ->
                  hand(general(slow, a, b, to), f, k)
              end
            end

          _ ->
            apply =
              st fun do
                [values | k] = k

                case fun do
                  {:fn, found, index, captures}
                  when found == hash and elem(arities, index) == arity ->
                    m = bodies()
                    [value | f] = Code.enter(elem(m, index), f, values, captures, m)
                    go(to, f, k, value)

                  {:fn, _, _, _} ->
                    hand(apply_other(fun, values, to), f, k)

                  _ ->
                    pass_slow(Code.apply_value(fun, values))
                end
              end

            callee = expr(callee, apply, ctx)
            gather(args, st(values, do: go(callee, f, [values | k])), ctx)
        end
    end
  end

  # Calls the function value `fun`, which another module's code made,
  # with the argument list `values`, and calls the closure `to` with the
  # result. The fuel count stays in `f` when the module is registered and
  # the function takes this many arguments. Otherwise
  # `Code.apply_value/2` raises the error.
  defst apply_other(fun, values, to) do
    {:fn, hash, index, captures} = fun

    case Code.bodies(hash) do
      m when elem(elem(m, tuple_size(m) - 1), index) == length(values) ->
        [value | f] = Code.enter(elem(m, index), f, values, captures, m)
        go(to, f, k, value)

      _ ->
        sync(f)
        go(to, @in_dict, k, Code.apply_value(fun, values))
    end
  end

  # Returns `{:entry, key, index}` for a function or helper, with
  # `key` as `callee_bodies/1` takes it, `{:known, fun}` for a built-in,
  # with a function from the argument values to the result, or `:value`
  # for a callee that is an expression.
  defp callee({:fn_ref, _, path, name}, ctx) do
    layout = ctx.layouts[path]
    key = if layout.module.hash == ctx.hash, do: :own, else: Map.fetch!(ctx.linked, path)
    {:entry, key, layout.functions[name]}
  end

  defp callee({:helper, _, name}, ctx),
    do: {:entry, :own, ctx.actor.helpers[name]}

  defp callee({:builtin, _, module, name}, _ctx),
    do: {:known, fn args -> Glebe.Builtins.Impl.call(module, name, args) end}

  defp callee(_expr, _ctx), do: :value

  defp value_node(layout, index) do
    {%Function{body: [{:return, _, node}]}, _, _} = Enum.at(layout.sources, index)
    node
  end

  # Returns an integer result, checking it against the cap only when it is
  # a bignum, as `Ops.int/1` does.
  defp small(n) when n > @small_max or n < -@small_max, do: Ops.int(n)
  defp small(n), do: n

  defp equal?(a, b) when is_number(a) and is_number(b), do: a == b
  defp equal?(a, b), do: Ops.equal?(a, b, &Cost.charge_compare/1)

  # Returns the value of `node` when it is a literal or symbol that is `==`
  # only to the same Erlang term, or a number, which is `==` to the numbers
  # Erlang's `==` accepts. Strings of 256 bytes or more cost fuel to
  # compare, so they don't count. Returns nil for anything else.
  defp scalar({:lit, _, value}) when is_number(value) or is_boolean(value), do: {value}
  defp scalar({:lit, _, nil}), do: {nil}
  defp scalar({:lit, _, s}) when is_binary(s) and byte_size(s) < 256, do: {s}
  defp scalar({:sym, _, name}), do: {Ops.symbol(name)}
  defp scalar(_node), do: nil

  # Returns the operand for `node` (see `Glebe.Compile.Shape`): `{:reg,
  # j}` for a local that isn't boxed and has an argument of its own,
  # `{:const, value}` for a literal, a symbol or a constant that holds
  # one, and `{:node, node}` for anything else.
  defp operand({:local, _, id} = node, ctx) do
    case {boxed?(id, ctx), ctx.slots[id]} do
      {false, {:reg, _} = slot} -> slot
      _ -> {:node, node}
    end
  end

  defp operand({:kept, j}, _ctx), do: {:reg, j}
  defp operand({:lit, _, value}, _ctx), do: {:const, value}
  defp operand({:sym, _, name}, _ctx), do: {:const, Ops.symbol(name)}

  defp operand({:const, _, path, name} = node, ctx) do
    layout = ctx.layouts[path]

    case value_node(layout, layout.constants[name]) do
      {:lit, _, value} -> {:const, value}
      {:sym, _, name} -> {:const, Ops.symbol(name)}
      _ -> {:node, node}
    end
  end

  defp operand(node, _ctx), do: {:node, node}

  # Returns whether `node` always gives `true` or `false`, so a condition
  # can skip `truthy?/1`.
  defp boolean?({:binop, _, op, _, _}) when op in [:==, :!=, :<, :<=, :>, :>=, :is], do: true
  defp boolean?({:unop, _, :!, _}), do: true

  defp boolean?({:binop, _, op, left, right}) when op in [:&&, :||],
    do: boolean?(left) and boolean?(right)

  defp boolean?(_node), do: false

  def truthy?(true), do: true
  def truthy?(false), do: false
  def truthy?(nil), do: false
  def truthy?(value), do: Ops.truthy?(value)

  # ---------------------------------------------------------------------
  # Operations without a cost
  #
  # Each function here does an operation when doing it charges no fuel
  # and raises nothing, and otherwise returns `@slow` and changes nothing.
  # A closure tries it first, because it runs with the fuel count in a
  # variable.

  # Returns a function that does the assignment `container[key] op value`
  # and returns `:ok`, or returns `@slow`.
  defp quick_write(:=), do: &quick_set/3

  defp quick_write(op) do
    combine = quick_combine(op)

    fn
      {:obj, id}, key, value -> Heap.try_update(id, key, value, combine, @slow)
      _, _, _ -> @slow
    end
  end

  # Returns a function that applies an assignment operator other than `=`
  # to the current value and the assigned one, or returns `@slow`.
  for {assign, op} <- ["+=": :+, "-=": :-, "*=": :*] do
    defp quick_combine(unquote(assign)) do
      fn
        a, b when is_integer(a) and is_integer(b) ->
          case unquote(op)(a, b) do
            # An integer this large has a cap to check, which can raise.
            n when n > @small_max or n < -@small_max -> @slow
            n -> n
          end

        _, _ ->
          @slow
      end
    end
  end

  defp quick_combine(_op), do: fn _, _ -> @slow end

  defp quick_get({:bytes, data}, i) when is_integer(i) and i >= 0 and i < byte_size(data),
    do: :binary.at(data, i)

  defp quick_get({:tup, elements, _}, i)
       when is_integer(i) and i >= 0 and i < tuple_size(elements),
       do: elem(elements, i)

  defp quick_get({:obj, id}, key), do: Heap.try_get(id, key, @slow)
  defp quick_get(_container, _key), do: @slow

  defp quick_set({:obj, id}, key, value),
    do: if(Heap.try_set(id, key, value), do: :ok, else: @slow)

  defp quick_set(_container, _key, _value), do: @slow

  # Returns a function that gives what the built-in gives, or `@slow`.
  # Returns nil for a built-in that has no such function.
  defp quick_builtin("Bytes", "len", 1) do
    fn
      {:bytes, data} -> byte_size(data)
      _ -> @slow
    end
  end

  defp quick_builtin("Bytes", "at", 2) do
    fn
      {:bytes, data}, i when is_integer(i) and i >= 0 and i < byte_size(data) ->
        :binary.at(data, i)

      _, _ ->
        @slow
    end
  end

  defp quick_builtin("List", "len", 1) do
    fn
      {:obj, id} -> Heap.try_list_size(id, @slow)
      _ -> @slow
    end
  end

  defp quick_builtin("List", "push", 2) do
    fn
      {:obj, id}, value when is_leaf(value) ->
        case Heap.list_push(id, value) do
          :error -> @slow
          _ -> nil
        end

      _, _ ->
        @slow
    end
  end

  defp quick_builtin("Map", "get", 2) do
    fn
      {:obj, id}, key -> Heap.try_map_get(id, key, nil, @slow)
      _, _ -> @slow
    end
  end

  defp quick_builtin("Map", "get", 3) do
    fn
      {:obj, id}, key, default -> Heap.try_map_get(id, key, default, @slow)
      _, _, _ -> @slow
    end
  end

  defp quick_builtin("Map", "has", 2) do
    fn
      {:obj, id}, key ->
        case Heap.try_map_get(id, key, @missing, @slow) do
          @slow -> @slow
          @missing -> false
          _ -> true
        end

      _, _ ->
        @slow
    end
  end

  defp quick_builtin("String", "byte_len", 1) do
    fn
      s when is_binary(s) -> byte_size(s)
      _ -> @slow
    end
  end

  defp quick_builtin("Int", "div", 2) do
    fn
      a, b when is_integer(a) and is_integer(b) and b != 0 -> Integer.floor_div(a, b)
      _, _ -> @slow
    end
  end

  for {name, fun} <- [{"and", :band}, {"or", :bor}, {"xor", :bxor}] do
    defp quick_builtin("Int", unquote(name), 2) do
      fn
        a, b when is_integer(a) and is_integer(b) -> Bitwise.unquote(fun)(a, b)
        _, _ -> @slow
      end
    end
  end

  defp quick_builtin(_module, _name, _arity), do: nil

  # ---------------------------------------------------------------------
  # Fuel

  # Returns what a simple statement charges: 1 for itself and 1 per
  # expression node it evaluates.
  def cost(node), do: 1 + count(node)

  # Counts the expression nodes in `tree`. A lambda counts as 1, since its
  # body runs only when it is called and charges then.
  defp count({:fn, _, ids, _, captures}) when is_list(ids) and is_list(captures), do: 1

  defp count(tree) when is_tuple(tree) and tuple_size(tree) >= 2 do
    own = if is_atom(elem(tree, 0)) and expression?(elem(tree, 0)), do: 1, else: 0
    own + (tree |> Tuple.to_list() |> Enum.drop(1) |> Enum.map(&count/1) |> Enum.sum())
  end

  defp count(tree) when is_list(tree), do: tree |> Enum.map(&count/1) |> Enum.sum()
  defp count(_), do: 0

  @expressions ~w(lit sym local field this const fn_ref def_ref helper builtin tuple list map
                  range binop unop index call)a

  defp expression?(kind), do: kind in @expressions
end
