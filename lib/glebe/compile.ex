defmodule Glebe.Compile do
  @moduledoc """
  Compiles checked modules into Elixir closures.

  Every function, constant, field initializer, helper, handler, migration
  and lambda becomes a `Glebe.Code.Entry`.

  An expression compiles to a closure from the locals to a value. A
  statement compiles to a closure that takes the fuel count `f`, the
  locals and `k`. It doesn't return to the statement before it: it calls
  the closure of the statement that runs next, passing the locals as
  they now are. So an assignment to a local binds a variable and builds
  nothing, and a loop is a chain of tail calls. The locals travel as
  separate arguments, up to a fixed number, and the rest in one tuple
  (see `Glebe.Compile.Shape`).

  `k` says what runs after the innermost loop the statement is in; the
  code for `while` describes it. A `return` returns its value from the
  closure it is in, which returns it from the whole chain of calls.

  The fuel count lives in the process running the turn (see
  `Glebe.Turn`), and so do the heap and the fields. While only statements
  that can't raise or charge are running, the count is in `f` instead, and
  charging a run of statements is a subtraction. `f` is then an integer.
  Before anything that can raise or charge, a statement writes the count
  back to the process and passes `:in_dict` as `f` from then on; the next
  charge reads the count from the process again. So code that calls a
  function in every statement reads and writes the process dictionary as
  often as if the count never left it.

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

  @left Turn.left_key()
  # The largest integer the 64-bit BEAM holds without a bignum.
  @small_max Bitwise.bsl(1, 59) - 1

  # What `f` is while the fuel count is in the process dictionary.
  @in_dict :in_dict
  # What a closure from `quick/2` returns in place of a value.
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

  # Returns the fuel count `f` after charging `cost`. It counts down as
  # `Turn.charge/1` does. With the count in `f`, that touches the process
  # dictionary only when the count runs out.
  defmacrop pay(f, cost) do
    quote do
      case unquote(cost) do
        0 ->
          unquote(f)

        cost ->
          left =
            case unquote(f) do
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
    end
  end

  # Expands to a statement closure that runs `yes` when the expression
  # node `cond` is true and `no` otherwise. In both, `f` is the fuel
  # count to pass on.
  defmacrop deciding(cond, ctx, do: yes, else: no) do
    quote generated: true do
      test = expr(unquote(cond), unquote(ctx))

      case {quick(unquote(cond), unquote(ctx)), boolean?(unquote(cond))} do
        {nil, true} ->
          st do
            sync(var!(f))
            var!(f) = @in_dict
            if ev(test), do: unquote(yes), else: unquote(no)
          end

        {nil, false} ->
          st do
            sync(var!(f))
            var!(f) = @in_dict
            if truthy?(ev(test)), do: unquote(yes), else: unquote(no)
          end

        {quick, _} ->
          st do
            case ev(quick) do
              true ->
                unquote(yes)

              false ->
                unquote(no)

              @slow ->
                sync(var!(f))
                var!(f) = @in_dict
                if truthy?(ev(test)), do: unquote(yes), else: unquote(no)

              value ->
                if truthy?(value), do: unquote(yes), else: unquote(no)
            end
          end
      end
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
    # `:closures`, or `:beam` for the spike in `Glebe.Compile.Beam`. With
    # `:beam`, `:fuel_in` is `:reg` (the default) or `:pdict`.
    backend = Keyword.get(opts, :backend, Application.get_env(:glebe, :backend, :closures))
    fuel_in = Keyword.get(opts, :fuel_in, Application.get_env(:glebe, :fuel_in, :reg))

    suffix =
      if(backend == :beam, do: "/beam-#{fuel_in}", else: "") <>
        if metered?, do: "", else: "/unmetered"

    checked =
      if suffix == "",
        do: checked,
        else: Map.new(checked, fn {path, m} -> {path, %{m | hash: m.hash <> suffix}} end)

    layouts = Map.new(checked, fn {path, module} -> {path, layout(module)} end)

    mode =
      cond do
        backend == :closures -> :closures
        not metered? -> :none
        true -> fuel_in
      end

    Map.new(checked, fn {path, _} -> {path, module(layouts[path], layouts, metered?, mode)} end)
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

  defp module(layout, layouts, metered?, mode) do
    module = layout.module

    entries =
      if mode == :closures do
        Enum.map(layout.sources, fn {source, owner, actor} ->
          ctx = %{
            layouts: layouts,
            layout: layout,
            hash: module.hash,
            actor: actor && layout.actors[actor],
            boxed: boxed(owner),
            metered?: metered?
          }

          entry(source, owner, ctx)
        end)
      else
        Glebe.Compile.Beam.entries(layout, layouts, mode)
      end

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
    ctx = Map.merge(ctx, %{slots: slots, try?: false, loop?: false, fors: 0})

    # A body that ends without `return` returns nil.
    finish =
      st do
        sync(f)
        nil
      end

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

    %Entry{name: name, arity: length(params), call: start(length(params), spilled, code, cost)}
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

  # Returns the entry's `call` function (see `Glebe.Code.Entry`) for
  # `arity` parameters and `spilled` locals kept in the tuple. It charges
  # `cost`, then runs `code`. Parameter `i` is in argument `i`, so the
  # common arities spread the argument list with one match.
  for n <- 0..Shape.regs() do
    args = Macro.generate_arguments(n, __MODULE__)
    unused = List.duplicate(nil, Shape.regs() - n)

    defp start(unquote(n), spilled, code, cost) do
      over = if spilled > 0, do: :erlang.make_tuple(spilled, nil)

      fn unquote(args), captures ->
        code.(
          enter(cost),
          unquote_splicing(args),
          unquote_splicing(unused),
          over,
          captures
        )
      end
    end
  end

  defp start(_arity, spilled, code, cost) do
    fn args, captures ->
      {first, rest} = Enum.split(args, Shape.regs())
      init = rest |> Enum.with_index(1) |> Enum.map(fn {value, i} -> {i, value} end)
      over = :erlang.make_tuple(spilled, nil, init)
      apply(code, [enter(cost) | first] ++ [over, captures])
    end
  end

  # Returns the fuel count for a call's first closure, after charging
  # `cost`. When a call starts, the count is in the process dictionary.
  @compile {:inline, enter: 1}
  defp enter(0), do: @in_dict

  defp enter(cost) do
    left = :erlang.get(@left) - cost

    if left < 0 do
      :erlang.put(@left, left)
      Turn.refill()
      @in_dict
    else
      left
    end
  end

  # Returns `{slots, spilled}`: a map from each local id the entry uses to
  # its slot (see `Glebe.Compile.Shape`), and how many slots are in the
  # tuple. Each `for` also gets a slot, under `{:for, depth}`, for the
  # elements it hasn't reached yet, unless its variable does the counting
  # (see `counts?/2`).
  defp slots(params, captures, body, boxed) do
    weights = weigh(body, 1, {0, boxed}, Map.new(captures, &{&1, 1}))

    # Parameter `i` takes argument `i`. The locals used most, counting a
    # use in a loop as 8 uses, take the arguments left over.
    {in_regs, late} = Enum.split(params, Shape.regs())

    others =
      weights
      |> Map.drop(params)
      |> Enum.sort_by(fn {id, weight} -> {-weight, id} end)
      |> Enum.map(&elem(&1, 0))

    {more, rest} = Enum.split(others, Shape.regs() - length(in_regs))
    in_over = late ++ rest

    slots =
      Map.merge(
        (in_regs ++ more) |> Enum.with_index() |> Map.new(fn {id, j} -> {id, {:reg, j}} end),
        in_over |> Enum.with_index(1) |> Map.new(fn {id, i} -> {id, {:over, i}} end)
      )

    {slots, length(in_over)}
  end

  # Adds `weight` to `acc` for each use of a local in `tree`. A lambda
  # uses only the locals it captures; its body is another entry.
  defp weigh({:fn, _, ids, _body, captures}, weight, _fors, acc)
       when is_list(ids) and is_list(captures),
       do: Enum.reduce(captures, acc, &used(&2, &1, weight))

  defp weigh({:local, _, id}, weight, _fors, acc) when is_integer(id), do: used(acc, id, weight)

  defp weigh({:let, _, ids, expr}, weight, fors, acc) when is_list(ids),
    do: weigh(expr, weight, fors, Enum.reduce(ids, acc, &used(&2, &1, weight)))

  defp weigh({:while, _, cond, body}, weight, fors, acc),
    do: weigh([cond, body], weight * 8, fors, acc)

  defp weigh({:for, _, ids, iterable, body} = node, weight, {depth, boxed} = fors, acc)
       when is_list(ids) do
    acc = weigh(iterable, weight, fors, acc)
    hidden = if counts?(node, boxed), do: ids, else: [{:for, depth} | ids]
    acc = Enum.reduce(hidden, acc, &used(&2, &1, weight * 8))
    weigh(body, weight * 8, {depth + 1, boxed}, acc)
  end

  defp weigh({:try, _, body, catch_id, catch_body, finally_body}, weight, fors, acc) do
    acc = if catch_id, do: used(acc, catch_id, weight), else: acc
    weigh([body, catch_body, finally_body], weight, fors, acc)
  end

  defp weigh(tree, weight, fors, acc) when is_tuple(tree),
    do: weigh(Tuple.to_list(tree), weight, fors, acc)

  defp weigh(tree, weight, fors, acc) when is_list(tree),
    do: Enum.reduce(tree, acc, &weigh(&1, weight, fors, &2))

  defp weigh(_leaf, _weight, _fors, acc), do: acc

  defp used(acc, id, weight), do: Map.update(acc, id, weight, &(&1 + weight))

  defp boxed?(id, ctx), do: MapSet.member?(ctx.boxed, id)

  # Returns the ids that need a box: those a lambda captures, and those
  # assigned anywhere inside a `try`.
  def boxed(%Function{boxed: boxed, body: body}) do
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
  # statement, and returns the statement's closure.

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
    {code, _cost} =
      stmts
      |> runs()
      |> Enum.reverse()
      |> Enum.reduce({next, 0}, fn run, after_run ->
        {run(run, after_run, ctx), paid(run_cost(run), ctx)}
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

  # Returns the closure for the run `stmts`, unpaid. `after_run` is the
  # target for what runs after it.
  defp run(stmts, {code, cost} = after_run, ctx) do
    next = charge(cost, code, ctx)

    stmts
    |> Enum.reverse()
    |> Enum.reduce(next, fn stmt, next ->
      # Only a run's last statement is compound, so what follows it is
      # `after_run`.
      if compound?(stmt),
        do: compound(stmt, next, after_run, ctx),
        else: simple(stmt, next, ctx)
    end)
  end

  # Returns what a statement's run pays for it in advance.
  def prepaid_cost({:if, _, [{cond, _} | _], _}), do: count(cond)
  def prepaid_cost({:for, _, _, iterable, _}), do: count(iterable)
  def prepaid_cost({:while, _, cond, _}), do: count(cond)
  def prepaid_cost({:try, _, _, _, _, _}), do: 0
  def prepaid_cost(stmt), do: cost(stmt)

  def compound?(stmt), do: elem(stmt, 0) in @compounds

  # Returns `cost` as the code charges it: nothing when it isn't metered.
  defp paid(cost, %{metered?: true}), do: cost
  defp paid(_cost, _ctx), do: 0

  # Returns a closure that charges `cost`, then runs `next`.
  defp charge(cost, next, %{metered?: true}) when cost > 0,
    do: st(do: go(next, pay(f, cost)))

  defp charge(_cost, next, _ctx), do: next

  defp simple({:let, _, [id], expr}, next, ctx), do: store(id, true, expr, next, ctx)

  defp simple({:let, _, ids, expr}, next, ctx) do
    value = expr(expr, ctx)
    unpack = unpack(ids, next, ctx)

    st do
      sync(f)
      go(unpack, @in_dict, k, ev(value))
    end
  end

  defp simple({:assign, _, :=, {:local, _, id}, expr}, next, ctx),
    do: store(id, false, expr, next, ctx)

  defp simple({:assign, pos, op, {:local, _, id} = target, expr}, next, ctx) do
    node = {:binop, pos, operator(op), target, expr}

    if boxed?(id, ctx) do
      value = expr(expr, ctx)
      combine = combine(op)
      # Where `quick` gives a value, `expr` changed nothing, so it doesn't
      # matter that `quick` reads the local before it and the general code
      # after it.
      quick = quick(node, ctx) || never()

      by_slot ctx.slots[id] do
        st do
          {:obj, box} = get_slot()

          case ev(quick) do
            @slow ->
              sync(f)
              assigned = ev(value)

              if Heap.box_set(box, combine.(Heap.box_get(box), assigned)),
                do: Turn.charge_stored()

              go(next, @in_dict)

            new when is_leaf(new) ->
              Heap.box_set(box, new)
              go(next, f)

            new ->
              sync(f)
              if Heap.box_set(box, new), do: Turn.charge_stored()
              go(next, @in_dict)
          end
        end
      end
    else
      store(id, false, node, next, ctx)
    end
  end

  defp simple({:assign, pos, op, {:field, _, _, index} = target, expr}, next, ctx) do
    value = expr(expr, ctx)
    update = update(op)
    node = if op == :=, do: expr, else: {:binop, pos, operator(op), target, expr}

    case quick(node, ctx) do
      nil ->
        st do
          sync(f)
          Turn.set_field(index, update.(fn -> Turn.field(index) end, ev(value)))
          go(next, @in_dict)
        end

      quick ->
        st do
          case ev(quick) do
            @slow ->
              sync(f)
              Turn.set_field(index, update.(fn -> Turn.field(index) end, ev(value)))
              go(next, @in_dict)

            new ->
              Turn.set_field(index, new)
              go(next, f)
          end
        end
    end
  end

  defp simple({:assign, _, op, {:index, _, target, index}, expr}, next, ctx) do
    container = expr(target, ctx)
    key = expr(index, ctx)
    value = expr(expr, ctx)

    write =
      if op == := do
        &set/3
      else
        combine = combine(op)
        fn c, i, v -> set(c, i, combine.(get(c, i), v)) end
      end

    case quick_write(op, target, index, expr, ctx) do
      nil ->
        st do
          sync(f)
          c = ev(container)
          i = ev(key)
          write.(c, i, ev(value))
          go(next, @in_dict)
        end

      quick ->
        st do
          case ev(quick) do
            @slow ->
              sync(f)
              c = ev(container)
              i = ev(key)
              write.(c, i, ev(value))
              go(next, @in_dict)

            _ ->
              go(next, f)
          end
        end
    end
  end

  defp simple({:return, _, nil}, _next, %{try?: false}) do
    st do
      sync(f)
      nil
    end
  end

  defp simple({:return, _, expr}, _next, %{try?: false} = ctx) do
    value = expr(expr, ctx)

    st do
      sync(f)
      ev(value)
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
    value = expr(expr, ctx)

    st do
      sync(f)
      {:return, ev(value)}
    end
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
    value = expr(expr, ctx)

    st do
      sync(f)
      error = ev(value)
      check_error!(error)
      throw({:glebe_raise, error})
    end
  end

  # An expression used as a statement, such as a call.
  defp simple({:call, _, {:builtin, _, "List", "push"}, [list, item]} = node, next, ctx) do
    value = expr(node, ctx)

    with list when list != nil <- quick(list, ctx),
         item when item != nil <- quick(item, ctx) do
      st do
        case quick_push(ev(list), ev(item)) do
          @slow ->
            sync(f)
            ev(value)
            go(next, @in_dict)

          _ ->
            go(next, f)
        end
      end
    else
      nil -> statement(value, next)
    end
  end

  defp simple(expr, next, ctx), do: statement(expr(expr, ctx), next)

  defp statement(value, next) do
    st do
      sync(f)
      ev(value)
      go(next, @in_dict)
    end
  end

  # Returns the closure that gives the local `id` the value of `node`.
  # `declare?` says the local is new, so a boxed one gets a new box.
  defp store(id, declare?, node, next, ctx) do
    value = expr(node, ctx)
    quick = quick(node, ctx)

    cond do
      not boxed?(id, ctx) and quick == nil ->
        by_slot ctx.slots[id] do
          st do
            sync(f)
            put_slot(ev(value))
            go(next, @in_dict)
          end
        end

      not boxed?(id, ctx) ->
        by_slot ctx.slots[id] do
          st do
            case ev(quick) do
              @slow ->
                sync(f)
                put_slot(ev(value))
                go(next, @in_dict)

              new ->
                put_slot(new)
                go(next, f)
            end
          end
        end

      declare? ->
        by_slot ctx.slots[id] do
          st do
            sync(f)
            new = ev(value)
            put_slot(Turn.alloc(Heap.new_box(new)))
            go(next, @in_dict)
          end
        end

      true ->
        quick = quick || never()

        by_slot ctx.slots[id] do
          st do
            {:obj, box} = get_slot()

            case ev(quick) do
              @slow ->
                sync(f)
                if Heap.box_set(box, ev(value)), do: Turn.charge_stored()
                go(next, @in_dict)

              new when is_leaf(new) ->
                Heap.box_set(box, new)
                go(next, f)

              new ->
                sync(f)
                if Heap.box_set(box, new), do: Turn.charge_stored()
                go(next, @in_dict)
            end
          end
        end
    end
  end

  # Returns a closure that takes a value as its extra argument, puts it in
  # the newly declared local `id`, and runs `next`.
  defp declare(id, next, ctx) do
    if boxed?(id, ctx) do
      by_slot ctx.slots[id] do
        st value do
          sync(f)
          put_slot(Turn.alloc(Heap.new_box(value)))
          go(next, @in_dict)
        end
      end
    else
      by_slot ctx.slots[id] do
        st value do
          put_slot(value)
          go(next, f)
        end
      end
    end
  end

  # Returns a closure that takes a tuple or list as its extra argument,
  # declares `ids` from its elements, of which there must be exactly that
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
        go(elem(k, 4), pay(f, cost))
      else
        go(elem(k, 1), f, elem(k, 2))
      end

    body = body(body, head, %{ctx | loop?: true})
    st(do: go(head, f, {head, next, k, nil, body}))
  end

  defp compound({:for, _, ids, iterable, body} = node, next, _after_run, ctx) do
    # The run that ends with this for has paid for the iterable.
    items = expr(iterable, ctx)
    quick = quick(iterable, ctx) || never()
    inner = %{ctx | loop?: true, fors: ctx.fors + 1}
    # Charge 1 per iteration.
    cost = paid(1 + first_cost(body), ctx)

    if counts?(node, ctx.boxed) do
      [id] = ids

      # The loop variable holds the integer of the iteration before.
      step =
        by_slot ctx.slots[id] do
          st do
            case get_slot() + 1 do
              i when i <= elem(k, 3) ->
                put_slot(i)
                go(elem(k, 4), pay(f, cost))

              _ ->
                go(elem(k, 1), f, elem(k, 2))
            end
          end
        end

      body = body(body, step, inner)

      by_slot ctx.slots[id] do
        st do
          case ev(quick) do
            {:range, _, _, _} = all ->
              {from, last} = iteration(all)
              put_slot(from - 1)
              go(step, f, {step, next, k, last, body})

            _ ->
              sync(f)
              {from, last} = iteration(ev(items))
              put_slot(from - 1)
              go(step, @in_dict, {step, next, k, last, body})
          end
        end
      end
    else
      # The slot holds the next integer of a range, or the elements of
      # anything else that the loop hasn't reached. In `k`, a range has a
      # last integer and anything else has nil there, and the body's place
      # holds the closure that takes an element and binds it.
      slot = ctx.slots[{:for, ctx.fors}]

      step =
        by_slot slot do
          st do
            case get_slot() do
              [item | items] ->
                put_slot(items)
                go(elem(k, 4), pay(f, cost), k, item)

              i when is_integer(i) and i <= elem(k, 3) ->
                put_slot(i + 1)
                go(elem(k, 4), pay(f, cost), k, i)

              _ ->
                go(elem(k, 1), f, elem(k, 2))
            end
          end
        end

      body = body(body, step, inner)

      bind =
        case ids do
          [id] -> declare(id, body, ctx)
          ids -> unpack(ids, body, ctx)
        end

      by_slot slot do
        st do
          case ev(quick) do
            {:range, _, _, _} = all ->
              {from, last} = iteration(all)
              put_slot(from)
              go(step, f, {step, next, k, last, bind})

            _ ->
              sync(f)

              case iteration(ev(items)) do
                {from, last} ->
                  put_slot(from)
                  go(step, @in_dict, {step, next, k, last, bind})

                all ->
                  put_slot(all)
                  go(step, @in_dict, {step, next, k, nil, bind})
              end
          end
        end
      end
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
    handler = catch_body && declare(catch_id, block(catch_body, done, inner), ctx)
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
        {:return, value} -> if in_try?, do: outcome, else: value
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
      go(yes, pay(f, yes_cost))
    else
      go(no, pay(f, no_cost))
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

  def check_error!({:obj, id} = error) do
    if Heap.kind(id) != :map or not is_binary(fetch(id, "kind")) do
      raise_error(
        :type,
        ~s(raise takes a map with a "kind" string, not #{Ops.show(error, limit: 200)})
      )
    end
  end

  def check_error!(error) do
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
  # `{from, last}` for a range's integers.
  def iteration({:obj, id}) do
    case Heap.kind(id) do
      :list -> Heap.list_items(id)
      :map -> id |> Heap.map_entries() |> Enum.map(&elem(&1, 0))
    end
  end

  def iteration({:tup, elements, _}), do: Tuple.to_list(elements)
  def iteration({:range, from, to, true}), do: {from, to}
  def iteration({:range, from, to, false}), do: {from, to - 1}

  def iteration(value) do
    raise_error(
      :type,
      "for takes a list, map, tuple or range, not #{Ops.describe(value)}"
    )
  end

  def elements({:tup, elements, _}), do: Tuple.to_list(elements)

  def elements({:obj, id} = value) do
    if Heap.kind(id) == :list,
      do: Heap.list_items(id),
      else: raise_error(:type, "can't unpack #{Ops.describe(value)}")
  end

  def elements(value), do: raise_error(:type, "can't unpack #{Ops.describe(value)}")

  # ---------------------------------------------------------------------
  # Assignment

  # Returns a function that takes a reader for the current value and the
  # assigned value, and returns the value to store.
  defp update(:=), do: fn _read, value -> value end

  defp update(op) do
    combine = combine(op)
    fn read, value -> combine.(read.(), value) end
  end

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
  def add(a, b) when is_integer(a) and is_integer(b), do: small(a + b)

  def add(a, b) when is_binary(a) and is_binary(b) do
    Cost.charge("+", byte_size(a) + byte_size(b))
    a <> b
  end

  def add(a, b), do: Ops.binary(:+, a, b)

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

  defp expr({:lit, _, value}, _ctx), do: ex(do: value)

  defp expr({:sym, _, name}, _ctx) do
    value = {:sym, name}
    ex(do: value)
  end

  defp expr({:local, _, id}, ctx) do
    if boxed?(id, ctx) do
      by_slot ctx.slots[id] do
        ex do
          {:obj, box} = get_slot()
          Heap.box_get(box)
        end
      end
    else
      slot(id, ctx)
    end
  end

  defp expr({:field, _, _, index}, _ctx), do: ex(do: Turn.field(index))
  defp expr({:this, _}, _ctx), do: ex(do: Turn.this())

  defp expr({:const, _, path, name}, ctx) do
    layout = ctx.layouts[path]
    index = layout.constants[name]
    hash = layout.module.hash
    key = Code.key(hash)

    # A constant whose value is a scalar is the same every time, so use it
    # directly. Build any other (a tuple, range or lambda) on each read.
    case value_node(layout, index) do
      {:lit, _, _} = node -> expr(node, ctx)
      {:sym, _, _} = node -> expr(node, ctx)
      _ -> ex(do: Code.call(key, hash, index, []))
    end
  end

  defp expr({:fn_ref, _, path, name}, ctx) do
    layout = ctx.layouts[path]
    value = {:fn, layout.module.hash, layout.functions[name], {:tup, {}, 0}}
    ex(do: value)
  end

  defp expr({:def_ref, _, path, name}, ctx) do
    layout = ctx.layouts[path]
    value = {:def, layout.module.hash, layout.actors[name].index}
    ex(do: value)
  end

  defp expr({:helper, _, name}, ctx) do
    value = {:fn, ctx.hash, ctx.actor.helpers[name], {:tup, {}, 0}}
    ex(do: value)
  end

  defp expr({:builtin, _, module, name}, _ctx) do
    value = {:builtin, module, name}
    ex(do: value)
  end

  defp expr({:tuple, _, items}, ctx) do
    # Build tuples of up to three elements without a list, since pairs
    # are common.
    case Enum.map(items, &expr(&1, ctx)) do
      [x] -> ex(do: Ops.tuple_of({ev(x)}))
      [x, y] -> ex(do: Ops.tuple_of({ev(x), ev(y)}))
      [x, y, z] -> ex(do: Ops.tuple_of({ev(x), ev(y), ev(z)}))
      items -> ex(do: Ops.tuple(ev_all(items)))
    end
  end

  defp expr({:list, _, items}, ctx) do
    items = Enum.map(items, &expr(&1, ctx))

    ex do
      values = ev_all(items)
      Turn.alloc(Heap.new_list(values))
    end
  end

  defp expr({:map, _, pairs}, ctx) do
    # Evaluate each key, then its value.
    parts = Enum.flat_map(pairs, fn {key, value} -> [expr(key, ctx), expr(value, ctx)] end)

    ex do
      values = parts |> ev_all() |> Enum.chunk_every(2) |> Enum.map(&List.to_tuple/1)
      Turn.alloc(Heap.new_map(values, &Cost.charge_key/1))
    end
  end

  defp expr({:range, _, from, to, inclusive?}, ctx) do
    binary operand(from, ctx), operand(to, ctx) do
      unless is_integer(a) and is_integer(b) do
        raise_error(:type, "a range's ends must be integers")
      end

      {:range, a, b, inclusive?}
    end
  end

  defp expr({:binop, _, :&&, left, right}, ctx) do
    left = expr(left, ctx)
    right = expr(right, ctx)

    ex do
      a = ev(left)
      if truthy?(a), do: ev(right), else: a
    end
  end

  defp expr({:binop, _, :||, left, right}, ctx) do
    left = expr(left, ctx)
    right = expr(right, ctx)

    ex do
      a = ev(left)
      if truthy?(a), do: a, else: ev(right)
    end
  end

  defp expr({:binop, _, :is, left, right}, ctx) do
    binary operand(left, ctx), operand(right, ctx) do
      identical?(a, b)
    end
  end

  defp expr({:binop, _, op, left, right}, ctx) when op in [:==, :!=] do
    want = op == :==

    case {scalar(left), scalar(right)} do
      {nil, nil} when want ->
        binary operand(left, ctx), operand(right, ctx) do
          equal?(a, b)
        end

      {nil, nil} ->
        binary operand(left, ctx), operand(right, ctx) do
          not equal?(a, b)
        end

      {nil, constant} ->
        eq_constant(operand(left, ctx), constant, want)

      {constant, _} ->
        eq_constant(operand(right, ctx), constant, want)
    end
  end

  for {op, accept} <- [<: [:lt], <=: [:lt, :eq], >: [:gt], >=: [:gt, :eq]] do
    defp expr({:binop, _, unquote(op), left, right}, ctx) do
      binary operand(left, ctx), operand(right, ctx) do
        if is_number(a) and is_number(b),
          do: unquote(op)(a, b),
          else: Ops.compare(unquote(op), a, b, &Cost.charge_compare/1) in unquote(accept)
      end
    end
  end

  defp expr({:binop, _, :+, left, right}, ctx) do
    binary operand(left, ctx), operand(right, ctx) do
      add(a, b)
    end
  end

  defp expr({:binop, _, :-, left, right}, ctx) do
    binary operand(left, ctx), operand(right, ctx) do
      if is_integer(a) and is_integer(b),
        do: small(a - b),
        else: Ops.binary(:-, a, b)
    end
  end

  defp expr({:binop, _, :*, left, right}, ctx) do
    binary operand(left, ctx), operand(right, ctx) do
      if is_integer(a) and is_integer(b),
        do: small(a * b),
        else: Ops.binary(:*, a, b)
    end
  end

  defp expr({:binop, _, :%, left, right}, ctx) do
    # A floored modulo of integers is no larger than the divisor, so it
    # needs no check against the cap.
    binary operand(left, ctx), operand(right, ctx) do
      if is_integer(a) and is_integer(b) and b != 0,
        do: Integer.mod(a, b),
        else: Ops.binary(:%, a, b)
    end
  end

  defp expr({:binop, _, op, left, right}, ctx) do
    binary operand(left, ctx), operand(right, ctx) do
      Ops.binary(op, a, b)
    end
  end

  defp expr({:unop, _, op, operand}, ctx) do
    unary operand(operand, ctx) do
      Ops.unary(op, a)
    end
  end

  defp expr({:index, _, target, index}, ctx) do
    binary operand(target, ctx), operand(index, ctx) do
      get(a, b)
    end
  end

  defp expr({:call, _, {:builtin, _, module, name} = callee, args}, ctx)
       when length(args) in 1..3 do
    # Call a built-in that has a function of its own directly.
    case {Glebe.Builtins.Impl.direct(module, name, length(args)), args} do
      {nil, _} ->
        call(callee, args, ctx)

      {fun, [x]} ->
        unary operand(x, ctx) do
          fun.(a)
        end

      {fun, [x, y]} ->
        binary operand(x, ctx), operand(y, ctx) do
          fun.(a, b)
        end

      {fun, [x, y, z]} ->
        x = expr(x, ctx)
        y = expr(y, ctx)
        z = expr(z, ctx)
        ex(do: fun.(ev(x), ev(y), ev(z)))
    end
  end

  defp expr({:call, _, callee, args}, ctx), do: call(callee, args, ctx)

  defp expr({:fn, pos, _, _, captures}, ctx) do
    hash = ctx.hash
    index = ctx.layout.lambdas[pos]

    # A captured local is boxed, so its slot holds the box.
    boxes = Enum.map(captures, &slot(&1, ctx))
    ex(do: {:fn, hash, index, Ops.tuple(ev_all(boxes))})
  end

  # Returns the closure that reads the slot of the local `id`.
  defp slot(id, ctx) do
    by_slot ctx.slots[id] do
      ex(do: get_slot())
    end
  end

  # Returns the closure for a call of `callee` with the argument nodes
  # `args`. The arguments are evaluated before a callee that isn't known
  # until the call.
  defp call(callee, args, ctx) do
    args = Enum.map(args, &expr(&1, ctx))

    case callee(callee, ctx) do
      {:known, fun} ->
        # Build the argument lists of up to four arguments without a walk
        # over the closures.
        case args do
          [] -> ex(do: fun.([]))
          [w] -> ex(do: fun.([ev(w)]))
          [w, x] -> ex(do: fun.([ev(w), ev(x)]))
          [w, x, y] -> ex(do: fun.([ev(w), ev(x), ev(y)]))
          [w, x, y, z] -> ex(do: fun.([ev(w), ev(x), ev(y), ev(z)]))
          args -> ex(do: fun.(ev_all(args)))
        end

      {:value, value} ->
        ex do
          values = ev_all(args)
          Code.apply_value(ev(value), values)
        end
    end
  end

  # Returns `{:known, fun}`, with a function from the argument values to
  # the result, or `{:value, closure}` for a callee that is an expression.
  defp callee({:fn_ref, _, path, name}, ctx) do
    layout = ctx.layouts[path]
    hash = layout.module.hash
    key = Code.key(hash)
    index = layout.functions[name]
    {:known, fn args -> Code.call(key, hash, index, args) end}
  end

  defp callee({:helper, _, name}, ctx) do
    hash = ctx.hash
    key = Code.key(hash)
    index = ctx.actor.helpers[name]
    {:known, fn args -> Code.call(key, hash, index, args) end}
  end

  defp callee({:builtin, _, module, name}, _ctx),
    do: {:known, fn args -> Glebe.Builtins.Impl.call(module, name, args) end}

  defp callee(expr, ctx), do: {:value, expr(expr, ctx)}

  def value_node(layout, index) do
    {%Function{body: [{:return, _, node}]}, _, _} = Enum.at(layout.sources, index)
    node
  end

  # Returns an integer result, checking it against the cap only when it is
  # a bignum, as `Ops.int/1` does.
  defp small(n) when n > @small_max or n < -@small_max, do: Ops.int(n)
  defp small(n), do: n

  def equal?(a, b) when is_number(a) and is_number(b), do: a == b
  def equal?(a, b), do: Ops.equal?(a, b, &Cost.charge_compare/1)

  # Returns the value of `node` when it is a literal or symbol that is `==`
  # only to the same Erlang term, or a number, which is `==` to the numbers
  # Erlang's `==` accepts. Strings of 256 bytes or more cost fuel to
  # compare, so they don't count. Returns nil for anything else.
  def scalar({:lit, _, value}) when is_number(value) or is_boolean(value), do: {value}
  def scalar({:lit, _, nil}), do: {nil}
  def scalar({:lit, _, s}) when is_binary(s) and byte_size(s) < 256, do: {s}
  def scalar({:sym, _, name}), do: {{:sym, name}}
  def scalar(_node), do: nil

  # Compares with a constant from `scalar/1`. A number compares by value
  # with any number and is unequal to anything else, and Erlang's `==`
  # does the same.
  defp eq_constant(operand, {constant}, true) do
    unary operand do
      a == constant
    end
  end

  defp eq_constant(operand, {constant}, false) do
    unary operand do
      a != constant
    end
  end

  # Returns how `unary/2` and `binary/3` read `node`: `{:reg, j}` for
  # a local that isn't boxed and has an argument of its own, `{:const,
  # value}` for a literal or symbol, or `{:expr, closure}`.
  defp operand({:local, _, id} = node, ctx) do
    case {boxed?(id, ctx), ctx.slots[id]} do
      {false, {:reg, _} = slot} -> slot
      _ -> {:expr, expr(node, ctx)}
    end
  end

  defp operand({:lit, _, value}, _ctx), do: {:const, value}
  defp operand({:sym, _, name}, _ctx), do: {:const, {:sym, name}}
  defp operand(node, ctx), do: {:expr, expr(node, ctx)}

  # Returns whether `node` always gives `true` or `false`, so a condition
  # can skip `truthy?/1`.
  def boolean?({:binop, _, op, _, _}) when op in [:==, :!=, :<, :<=, :>, :>=, :is], do: true
  def boolean?({:unop, _, :!, _}), do: true
  def boolean?(_node), do: false

  def truthy?(true), do: true
  def truthy?(false), do: false
  def truthy?(nil), do: false
  def truthy?(value), do: Ops.truthy?(value)

  # ---------------------------------------------------------------------
  # Expressions without a cost
  #
  # `quick/2` returns a second closure for an expression: one that gives
  # the expression's value when working it out charges no fuel, raises
  # nothing and changes nothing, and `@slow` otherwise. A statement tries
  # it first, because it can run with the fuel count in a variable. After
  # `@slow` the statement runs the closure from `expr/2`, which starts
  # again from the expression's first operand. `quick/2` returns nil for
  # an expression that has no such closure, such as a call of a function.

  defp quick({:lit, _, _} = node, ctx), do: expr(node, ctx)
  defp quick({:sym, _, _} = node, ctx), do: expr(node, ctx)
  defp quick({:local, _, _} = node, ctx), do: expr(node, ctx)
  defp quick({:field, _, _, _} = node, ctx), do: expr(node, ctx)

  defp quick({:const, _, path, name} = node, ctx) do
    layout = ctx.layouts[path]

    case value_node(layout, layout.constants[name]) do
      {:lit, _, _} -> expr(node, ctx)
      {:sym, _, _} -> expr(node, ctx)
      _ -> nil
    end
  end

  defp quick({:range, _, from, to, inclusive?}, ctx) do
    with {left, right} <- quick_operands(from, to, ctx) do
      binary left, right do
        if is_integer(a) and is_integer(b), do: {:range, a, b, inclusive?}, else: @slow
      end
    end
  end

  defp quick({:binop, _, op, left, right}, ctx) when op in [:&&, :||] do
    stop_on = op == :||

    with left when left != nil <- quick(left, ctx),
         right when right != nil <- quick(right, ctx) do
      ex do
        case ev(left) do
          @slow -> @slow
          a -> if truthy?(a) == stop_on, do: a, else: ev(right)
        end
      end
    end
  end

  defp quick({:binop, _, op, left, right}, ctx) when op in [:==, :!=] do
    want = op == :==

    case {scalar(left), scalar(right)} do
      {nil, nil} ->
        with {left, right} <- quick_operands(left, right, ctx) do
          if want do
            binary left, right do
              if is_number(a) and is_number(b), do: a == b, else: @slow
            end
          else
            binary left, right do
              if is_number(a) and is_number(b), do: a != b, else: @slow
            end
          end
        end

      {nil, constant} ->
        quick_eq(left, constant, want, ctx)

      {constant, _} ->
        quick_eq(right, constant, want, ctx)
    end
  end

  for op <- [:<, :<=, :>, :>=] do
    defp quick({:binop, _, unquote(op), left, right}, ctx) do
      with {left, right} <- quick_operands(left, right, ctx) do
        binary left, right do
          if is_number(a) and is_number(b), do: unquote(op)(a, b), else: @slow
        end
      end
    end
  end

  # An integer result outside the range `small/1` passes has a cap to
  # check, which can raise.
  for op <- [:+, :-, :*] do
    defp quick({:binop, _, unquote(op), left, right}, ctx) do
      with {left, right} <- quick_operands(left, right, ctx) do
        binary left, right do
          if is_integer(a) and is_integer(b) do
            case unquote(op)(a, b) do
              n when n > @small_max or n < -@small_max -> @slow
              n -> n
            end
          else
            @slow
          end
        end
      end
    end
  end

  defp quick({:binop, _, :%, left, right}, ctx) do
    with {left, right} <- quick_operands(left, right, ctx) do
      binary left, right do
        if is_integer(a) and is_integer(b) and b != 0, do: Integer.mod(a, b), else: @slow
      end
    end
  end

  defp quick({:unop, _, :!, operand}, ctx) do
    with operand when operand != nil <- quick_operand(operand, ctx) do
      unary operand do
        if a == @slow, do: @slow, else: not truthy?(a)
      end
    end
  end

  defp quick({:unop, _, :-, operand}, ctx) do
    with operand when operand != nil <- quick_operand(operand, ctx) do
      unary operand do
        if is_number(a), do: -a, else: @slow
      end
    end
  end

  defp quick({:index, _, target, index}, ctx) do
    with {left, right} <- quick_operands(target, index, ctx) do
      binary left, right do
        quick_get(a, b)
      end
    end
  end

  defp quick({:call, _, {:builtin, _, module, name}, [x]}, ctx) do
    with fun when fun != nil <- quick_builtin(module, name, 1),
         operand when operand != nil <- quick_operand(x, ctx) do
      unary operand do
        fun.(a)
      end
    end
  end

  defp quick({:call, _, {:builtin, _, module, name}, [x, y]}, ctx) do
    with fun when fun != nil <- quick_builtin(module, name, 2),
         {left, right} <- quick_operands(x, y, ctx) do
      binary left, right do
        fun.(a, b)
      end
    end
  end

  defp quick({:call, _, {:builtin, _, "Map", "get"}, [map, key, default]}, ctx) do
    with map when map != nil <- quick(map, ctx),
         key when key != nil <- quick(key, ctx),
         default when default != nil <- quick(default, ctx) do
      ex do
        with {:obj, id} <- ev(map),
             key when key != @slow <- ev(key),
             default when default != @slow <- ev(default) do
          Heap.try_map_get(id, key, default, @slow)
        else
          _ -> @slow
        end
      end
    end
  end

  defp quick(_node, _ctx), do: nil

  # Returns a closure that always gives `@slow`, to stand in where an
  # expression has no closure from `quick/2`.
  defp never, do: ex(do: @slow)

  # Returns what `operand/2` returns, with a closure from `quick/2`, or nil.
  defp quick_operand({:local, _, id} = node, ctx) do
    case {boxed?(id, ctx), ctx.slots[id]} do
      {false, {:reg, _} = slot} -> slot
      _ -> {:expr, quick(node, ctx)}
    end
  end

  defp quick_operand({:lit, _, value}, _ctx), do: {:const, value}
  defp quick_operand({:sym, _, name}, _ctx), do: {:const, {:sym, name}}

  defp quick_operand(node, ctx) do
    case quick(node, ctx) do
      nil -> nil
      closure -> {:expr, closure}
    end
  end

  defp quick_operands(left, right, ctx) do
    with left when left != nil <- quick_operand(left, ctx),
         right when right != nil <- quick_operand(right, ctx),
         do: {left, right}
  end

  defp quick_eq(node, {constant}, want, ctx) do
    with operand when operand != nil <- quick_operand(node, ctx) do
      if want do
        unary operand do
          if a == @slow, do: @slow, else: a == constant
        end
      else
        unary operand do
          if a == @slow, do: @slow, else: a != constant
        end
      end
    end
  end

  # Returns the closure that does an assignment to an element when that
  # has no cost, or nil.
  defp quick_write(op, target, index, expr, ctx) do
    with container when container != nil <- quick(target, ctx),
         key when key != nil <- quick(index, ctx),
         value when value != nil <- quick(expr, ctx),
         combine when combine != nil <- quick_combine(op) do
      ex do
        c = ev(container)
        i = ev(key)
        quick_set(c, i, combine.(c, i, ev(value)))
      end
    end
  end

  # Returns a function from a container, a key and the assigned value to
  # the value an assignment operator stores, or to `@slow`.
  defp quick_combine(:=), do: fn _c, _i, v -> v end

  defp quick_combine(:"+="),
    do: fn c, i, v -> quick_small(quick_get(c, i), v, &Kernel.+/2) end

  defp quick_combine(:"-="),
    do: fn c, i, v -> quick_small(quick_get(c, i), v, &Kernel.-/2) end

  defp quick_combine(_op), do: nil

  defp quick_small(a, b, fun) when is_integer(a) and is_integer(b) do
    case fun.(a, b) do
      n when n > @small_max or n < -@small_max -> @slow
      n -> n
    end
  end

  defp quick_small(_a, _b, _fun), do: @slow

  defp quick_get({:bytes, data}, i) when is_integer(i) and i >= 0 and i < byte_size(data),
    do: :binary.at(data, i)

  defp quick_get({:tup, elements, _}, i)
       when is_integer(i) and i >= 0 and i < tuple_size(elements),
       do: elem(elements, i)

  defp quick_get({:obj, id}, key) when key != @slow, do: Heap.try_get(id, key, @slow)
  defp quick_get(_container, _key), do: @slow

  defp quick_set({:obj, id}, key, value) when key != @slow and value != @slow,
    do: if(Heap.try_set(id, key, value), do: :ok, else: @slow)

  defp quick_set(_container, _key, _value), do: @slow

  defp quick_push({:obj, id}, value) when is_leaf(value) and value != @slow do
    case Heap.list_push(id, value) do
      :error -> @slow
      _ -> :ok
    end
  end

  defp quick_push(_list, _value), do: @slow

  # Returns a function that gives what the built-in gives when that has
  # no cost, and `@slow` otherwise, or nil.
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

  defp quick_builtin("Map", "get", 2) do
    fn
      {:obj, id}, key when key != @slow -> Heap.try_map_get(id, key, nil, @slow)
      _, _ -> @slow
    end
  end

  defp quick_builtin("Map", "has", 2) do
    fn
      {:obj, id}, key when key != @slow ->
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
  def count({:fn, _, ids, _, captures}) when is_list(ids) and is_list(captures), do: 1

  def count(tree) when is_tuple(tree) and tuple_size(tree) >= 2 do
    own = if is_atom(elem(tree, 0)) and expression?(elem(tree, 0)), do: 1, else: 0
    own + (tree |> Tuple.to_list() |> Enum.drop(1) |> Enum.map(&count/1) |> Enum.sum())
  end

  def count(tree) when is_list(tree), do: tree |> Enum.map(&count/1) |> Enum.sum()
  def count(_), do: 0

  @expressions ~w(lit sym local field this const fn_ref def_ref helper builtin tuple list map
                  range binop unop index call)a

  defp expression?(kind), do: kind in @expressions
end
