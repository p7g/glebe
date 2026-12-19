defmodule Glebe.Compile do
  @moduledoc """
  Compiles checked modules into Elixir closures.

  Every function, constant, field initializer, helper, handler, migration
  and lambda becomes a `Glebe.Code.Entry`. Its body is a closure that
  takes a frame, a tuple with one slot per local id, and returns one of:

      {:ok, frame}         the statements ran to the end
      {:return, value}     a `return` ran
      {:break, frame}      a `break` ran
      {:continue, frame}   a `continue` ran

  An expression compiles to a closure from a frame to a value. The heap,
  fields and fuel are not passed around; they live in the process running
  the turn (see `Glebe.Turn`). Language errors are thrown, as
  `Glebe.Error` describes, and `raise` throws `{:glebe_raise, value}`.

  A local that a lambda captures, or that a `try` assigns, lives in a box
  on the heap, and its slot holds the box. A lambda shares the box with
  the scope that declared the local, and a box keeps an assignment made in
  a `try` body that later raises, which a frame passed along by value
  would lose.

  Each statement charges fuel for its own expression nodes before it runs,
  1 per node, and each call charges 1. A loop charges its condition, or 1
  per iteration of a `for`, each time around.
  """

  import Glebe.Error, only: [raise_error: 2]
  alias Glebe.{Code, Cost, Heap, Ops, Turn}
  alias Glebe.Code.Entry
  alias Glebe.Check.Function

  @left Turn.left_key()
  # The largest integer the 64-bit BEAM holds without a bignum.
  @small_max Bitwise.bsl(1, 59) - 1

  # Expands to a closure from a frame to `body`, with `a` and `b` bound to
  # the values of the expression nodes `left` and `right`, in that order.
  # Read a local that isn't boxed, or a constant, inline: most operands
  # are one or the other, and each saves a closure call.
  defmacrop operands(left, right, ctx, do: body) do
    a = Macro.var(:a, nil)
    b = Macro.var(:b, nil)

    read = fn
      :local, slot -> quote(do: elem(frame, unquote(slot)))
      :const, value -> value
      :expr, fun -> quote(do: unquote(fun).(frame))
    end

    clauses =
      for l <- [:local, :const, :expr], r <- [:local, :const, :expr] do
        x = Macro.var(:x, __MODULE__)
        y = Macro.var(:y, __MODULE__)

        quote do
          {{unquote(l), unquote(x)}, {unquote(r), unquote(y)}} ->
            fn frame ->
              _ = frame
              unquote(a) = unquote(read.(l, x))
              unquote(b) = unquote(read.(r, y))
              unquote(body)
            end
        end
      end

    quote do
      case {operand(unquote(left), unquote(ctx)), operand(unquote(right), unquote(ctx))} do
        unquote(List.flatten(clauses))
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

    checked =
      if metered?,
        do: checked,
        else: Map.new(checked, fn {path, m} -> {path, %{m | hash: m.hash <> "/unmetered"}} end)

    layouts = Map.new(checked, fn {path, module} -> {path, layout(module)} end)
    Map.new(checked, fn {path, _} -> {path, module(layouts[path], layouts, metered?)} end)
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

  defp module(layout, layouts, metered?) do
    module = layout.module

    entries =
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

  defp entry(%Function{} = fun, owner, ctx) do
    %Entry{
      name: fun.name,
      arity: length(fun.params),
      start: start(frame_size(owner), fun.params, [], ctx.boxed),
      body: block(fun.body, ctx, 1)
    }
  end

  defp entry({:fn, _pos, ids, body, captures}, owner, ctx) do
    %Entry{
      name: "fn",
      arity: length(ids),
      start: start(frame_size(owner), ids, captures, ctx.boxed),
      body: block(body, ctx, 1)
    }
  end

  # Returns the entry's `start` function (see `Glebe.Code.Entry`). Build
  # the frame with one `make_tuple/3` from precomputed positions, and
  # special-case up to four plain parameters with no captures, which most
  # calls have.
  defp start(size, params, captures, boxed) do
    positions = Enum.map(params, &(&1 + 1))
    plain? = captures == [] and not Enum.any?(params, &MapSet.member?(boxed, &1))

    case {plain?, positions} do
      {true, []} ->
        frame = :erlang.make_tuple(size, nil)
        fn [], _captures -> frame end

      {true, [p]} ->
        fn [a], _captures -> :erlang.make_tuple(size, nil, [{p, a}]) end

      {true, [p, q]} ->
        fn [a, b], _captures -> :erlang.make_tuple(size, nil, [{p, a}, {q, b}]) end

      {true, [p, q, r]} ->
        fn [a, b, c], _captures -> :erlang.make_tuple(size, nil, [{p, a}, {q, b}, {r, c}]) end

      {true, [p, q, r, t]} ->
        fn [a, b, c, d], _captures ->
          :erlang.make_tuple(size, nil, [{p, a}, {q, b}, {r, c}, {t, d}])
        end

      _ ->
        slots = captures |> Enum.with_index() |> Enum.map(fn {id, i} -> {id + 1, i} end)
        spec = Enum.map(params, &{&1 + 1, MapSet.member?(boxed, &1)})

        fn args, {:tup, boxes, _} ->
          :erlang.make_tuple(size, nil, start_init(spec, args, capture_init(slots, boxes, [])))
        end
    end
  end

  # Returns the `make_tuple/3` pairs for captured boxes, added to `acc`.
  defp capture_init([{slot, i} | slots], boxes, acc),
    do: capture_init(slots, boxes, [{slot, elem(boxes, i)} | acc])

  defp capture_init([], _boxes, acc), do: acc

  # Returns the `make_tuple/3` pairs for arguments, added to `acc`. A boxed
  # parameter gets a new box.
  defp start_init([{slot, false} | spec], [value | args], acc),
    do: start_init(spec, args, [{slot, value} | acc])

  defp start_init([{slot, true} | spec], [value | args], acc),
    do: start_init(spec, args, [{slot, Turn.alloc(&Heap.new_box(&1, value))} | acc])

  defp start_init([], [], acc), do: acc

  # Lambdas share their owner's ids, so they use frames of its size.
  defp frame_size(%Function{locals: locals}) when map_size(locals) == 0, do: 0
  defp frame_size(%Function{locals: locals}), do: Enum.max(Map.keys(locals)) + 1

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

  @compounds [:if, :while, :for, :try]

  # Charge each straight-line run once, before its first statement, for
  # all of it. A run is a sequence of simple statements, followed by the
  # part of an if, while, for or try that always runs when it is reached:
  # an if's first condition, a while's first check of its condition, and a
  # for's iterable. The rest of a compound statement charges for itself as
  # it runs. A run that ends early by `return`, `break`, `continue` or an
  # error has paid for the statements it skipped, as the spec allows.
  #
  # `entry` is a cost paid every time the block starts, such as a call's
  # or a loop iteration's. It joins the first run's charge.
  defp block(stmts, ctx, entry \\ 0) do
    {runs, last} =
      Enum.reduce(stmts, {[], []}, fn stmt, {runs, current} ->
        if compound?(stmt),
          do: {[Enum.reverse([stmt | current]) | runs], []},
          else: {runs, [stmt | current]}
      end)

    runs = Enum.reverse(if last == [], do: runs, else: [Enum.reverse(last) | runs])

    case runs do
      [] ->
        metered(sequence([]), entry, ctx)

      [first | rest] ->
        sequence([run(first, entry, ctx) | Enum.map(rest, &run(&1, 0, ctx))])
    end
  end

  defp run(stmts, extra, ctx) do
    cost = stmts |> Enum.map(&prepaid_cost/1) |> Enum.sum()

    closures =
      Enum.map(stmts, fn stmt ->
        if compound?(stmt), do: compound(stmt, ctx), else: simple(stmt, ctx)
      end)

    case closures do
      [first, _ | _] when ctx.metered? and cost + extra > 0 ->
        # Charge in the closure that runs the first statement, rather than
        # in a closure around the sequence, to save a call per run.
        rest = sequence(tl(closures))
        cost = cost + extra

        fn frame ->
          left = :erlang.get(@left) - cost
          :erlang.put(@left, left)
          if left < 0, do: Turn.refill()

          case first.(frame) do
            {:ok, frame} -> rest.(frame)
            other -> other
          end
        end

      _ ->
        metered(sequence(closures), cost + extra, ctx)
    end
  end

  # Returns what a statement's run pays for it in advance.
  defp prepaid_cost({:if, _, [{cond, _} | _], _}), do: count(cond)
  defp prepaid_cost({:for, _, _, iterable, _}), do: count(iterable)
  defp prepaid_cost({:while, _, cond, _}), do: count(cond)
  defp prepaid_cost({:try, _, _, _, _, _}), do: 0
  defp prepaid_cost(stmt), do: cost(stmt)

  defp compound?(stmt), do: elem(stmt, 0) in @compounds

  # Returns a closure that runs `closures` in order, stopping at the first
  # that doesn't end with `{:ok, frame}`.
  defp sequence([]), do: fn frame -> {:ok, frame} end
  defp sequence([only]), do: only

  defp sequence([first | rest]) do
    rest = sequence(rest)

    fn frame ->
      case first.(frame) do
        {:ok, frame} -> rest.(frame)
        other -> other
      end
    end
  end

  # Returns `fun`, a closure that takes a frame, charging `cost` before it
  # runs.
  defp metered(fun, _cost, %{metered?: false}), do: fun
  defp metered(fun, 0, _ctx), do: fun

  defp metered(fun, cost, _ctx) do
    # Count down as `Turn.charge/1` does, without the call.
    fn frame ->
      left = :erlang.get(@left) - cost
      :erlang.put(@left, left)
      if left < 0, do: Turn.refill()
      fun.(frame)
    end
  end

  defp simple({:let, _, [id], expr}, ctx) do
    value = expr(expr, ctx)

    if MapSet.member?(ctx.boxed, id) do
      bind = bind(id, ctx)
      fn frame -> {:ok, bind.(frame, value.(frame))} end
    else
      fn frame -> {:ok, put_elem(frame, id, value.(frame))} end
    end
  end

  defp simple({:let, _, ids, expr}, ctx) do
    value = expr(expr, ctx)
    unpack = unpack(ids, ctx)
    fn frame -> {:ok, unpack.(frame, value.(frame))} end
  end

  defp simple({:assign, _, op, target, expr}, ctx), do: assign(op, target, expr(expr, ctx), ctx)

  defp simple({:return, _, nil}, _ctx), do: fn _frame -> {:return, nil} end

  defp simple({:return, _, expr}, ctx) do
    value = expr(expr, ctx)
    fn frame -> {:return, value.(frame)} end
  end

  defp simple({:break, _}, _ctx), do: fn frame -> {:break, frame} end
  defp simple({:continue, _}, _ctx), do: fn frame -> {:continue, frame} end

  defp simple({:raise, _, expr}, ctx) do
    value = expr(expr, ctx)

    fn frame ->
      error = value.(frame)
      check_error!(error)
      throw({:glebe_raise, error})
    end
  end

  # An expression used as a statement, such as a call.
  defp simple(expr, ctx) do
    value = expr(expr, ctx)

    fn frame ->
      value.(frame)
      {:ok, frame}
    end
  end

  defp compound({:if, _, clauses, else_body}, ctx) do
    otherwise = if else_body, do: block(else_body, ctx), else: fn frame -> {:ok, frame} end

    clauses
    |> Enum.with_index()
    |> Enum.reverse()
    |> Enum.reduce(otherwise, fn {{cond, body}, i}, next ->
      # The run that ends with this if has paid for the first condition.
      test = if i == 0, do: expr(cond, ctx), else: metered(expr(cond, ctx), count(cond), ctx)
      body = block(body, ctx)

      if boolean?(cond) do
        fn frame -> if test.(frame), do: body.(frame), else: next.(frame) end
      else
        fn frame -> if truthy?(test.(frame)), do: body.(frame), else: next.(frame) end
      end
    end)
  end

  defp compound({:while, _, cond, body}, ctx) do
    # The run that ends with this while has paid for the first check of
    # the condition. Each iteration pays for the check after it when its
    # body starts, so every check is paid without a charge of its own; one
    # that ends with `break` has paid for a check it skips.
    test = expr(cond, ctx)
    test = if boolean?(cond), do: test, else: fn frame -> truthy?(test.(frame)) end
    body = block(body, ctx, count(cond))

    loop = fn loop, frame ->
      if test.(frame) do
        case body.(frame) do
          {:ok, frame} -> loop.(loop, frame)
          {:continue, frame} -> loop.(loop, frame)
          {:break, frame} -> {:ok, frame}
          return -> return
        end
      else
        {:ok, frame}
      end
    end

    fn frame -> loop.(loop, frame) end
  end

  defp compound({:for, _, ids, iterable, body}, ctx) do
    # The run that ends with this for has paid for the iterable.
    items = expr(iterable, ctx)
    # Charge 1 per iteration.
    body = block(body, ctx, 1)

    bind =
      case ids do
        [id] -> bind(id, ctx)
        ids -> unpack(ids, ctx)
      end

    fn frame ->
      case iteration(items.(frame)) do
        {:bytes, data} -> for_bytes(data, frame, bind, body)
        {from, last} -> for_range(from, last, frame, bind, body)
        items -> for_list(items, frame, bind, body)
      end
    end
  end

  defp compound({:try, _, body, catch_id, catch_body, finally_body}, ctx) do
    body = block(body, ctx)
    handler = catch_body && {bind(catch_id, ctx), block(catch_body, ctx)}
    finally = finally_body && block(finally_body, ctx)

    fn frame ->
      outcome =
        case {attempt(fn -> body.(frame) end), handler} do
          {{:thrown, thrown}, {bind, handle}} ->
            attempt(fn -> handle.(bind.(frame, error_value(thrown))) end)

          {outcome, _} ->
            outcome
        end

      finish(outcome, finally, frame)
    end
  end

  # Runs `fun` and returns its result, or `{:thrown, thrown}` for an
  # error the program can catch. Running out of fuel is thrown as an atom
  # and passes through, so no `catch` or `finally` runs for it.
  defp attempt(fun) do
    fun.()
  catch
    {:glebe_raise, _} = thrown -> {:thrown, thrown}
    {:glebe_error, _, _} = thrown -> {:thrown, thrown}
  end

  defp finish({:thrown, thrown}, nil, _frame), do: throw(thrown)
  defp finish(outcome, nil, _frame), do: outcome

  # Run `finally` with the frame the try ended with. After a throw or a
  # `return` that is the frame from before the try; the locals the try
  # assigned are boxed, so it still sees their new values.
  defp finish(outcome, finally, frame) do
    frame =
      case outcome do
        {kind, frame} when kind in [:ok, :break, :continue] -> frame
        _ -> frame
      end

    case finally.(frame) do
      {:ok, frame} ->
        case outcome do
          {:thrown, thrown} -> throw(thrown)
          {:return, _} -> outcome
          {kind, _} -> {kind, frame}
        end

      # A `return`, `break` or `continue` in `finally` replaces what the
      # try was doing, as in Python.
      other ->
        other
    end
  end

  defp error_value({:glebe_raise, value}), do: value

  defp error_value({:glebe_error, kind, message}),
    do: Turn.alloc(&Heap.new_map(&1, [{"kind", Atom.to_string(kind)}, {"message", message}]))

  defp check_error!({:obj, id} = error) do
    heap = Turn.heap()

    if Heap.kind(heap, id) != :map or not is_binary(fetch(heap, id, "kind")) do
      raise_error(
        :type,
        ~s(raise takes a map with a "kind" string, not #{Ops.show(error, heap, limit: 200)})
      )
    end
  end

  defp check_error!(error) do
    raise_error(
      :type,
      ~s(raise takes a map with a "kind" string, not #{Ops.describe(error, Turn.heap())})
    )
  end

  defp fetch(heap, id, key) do
    case Heap.map_fetch(heap, id, key) do
      {:ok, value} -> value
      :error -> nil
    end
  end

  # Returns the elements a `for` loops over: a list's elements and a map's
  # keys as they were when the loop started, a tuple's elements, a range's
  # integers, or a bytes value's bytes as integers.
  defp iteration({:obj, id}) do
    heap = Turn.heap()

    case Heap.kind(heap, id) do
      :list -> Heap.list_items(heap, id)
      :map -> heap |> Heap.map_entries(id) |> Enum.map(&elem(&1, 0))
    end
  end

  defp iteration({:tup, elements, _}), do: Tuple.to_list(elements)
  defp iteration({:range, from, to, true}), do: {from, to}
  defp iteration({:range, from, to, false}), do: {from, to - 1}
  defp iteration({:bytes, _} = bytes), do: bytes

  defp iteration(value) do
    raise_error(
      :type,
      "for takes a list, map, tuple, range or bytes, not #{Ops.describe(value, Turn.heap())}"
    )
  end

  # Runs a `for` body once for each of `items`, binding each with `bind`.
  defp for_list([item | items], frame, bind, body) do
    case body.(bind.(frame, item)) do
      {:ok, frame} -> for_list(items, frame, bind, body)
      {:continue, frame} -> for_list(items, frame, bind, body)
      {:break, frame} -> {:ok, frame}
      return -> return
    end
  end

  defp for_list([], frame, _bind, _body), do: {:ok, frame}

  # Runs a `for` body once for each integer from `i` to `last`.
  defp for_range(i, last, frame, bind, body) when i <= last do
    case body.(bind.(frame, i)) do
      {:ok, frame} -> for_range(i + 1, last, frame, bind, body)
      {:continue, frame} -> for_range(i + 1, last, frame, bind, body)
      {:break, frame} -> {:ok, frame}
      return -> return
    end
  end

  defp for_range(_i, _last, frame, _bind, _body), do: {:ok, frame}

  # Runs a `for` body once for each byte of `data`. Matching the binary
  # walks it without building a list of its bytes.
  defp for_bytes(<<byte, rest::binary>>, frame, bind, body) do
    case body.(bind.(frame, byte)) do
      {:ok, frame} -> for_bytes(rest, frame, bind, body)
      {:continue, frame} -> for_bytes(rest, frame, bind, body)
      {:break, frame} -> {:ok, frame}
      return -> return
    end
  end

  defp for_bytes(<<>>, frame, _bind, _body), do: {:ok, frame}

  # Returns a function that puts `value` in a newly declared local.
  defp bind(id, ctx) do
    if MapSet.member?(ctx.boxed, id) do
      fn frame, value -> put_elem(frame, id, Turn.alloc(&Heap.new_box(&1, value))) end
    else
      fn frame, value -> put_elem(frame, id, value) end
    end
  end

  # Returns a function that declares `ids` from the elements of a tuple or
  # list with exactly that many.
  defp unpack(ids, ctx) do
    binds = Enum.map(ids, &bind(&1, ctx))
    n = length(ids)

    fn frame, value ->
      items = elements(value)

      if length(items) != n do
        raise_error(:type, "can't unpack #{length(items)} values into #{n} names")
      end

      Enum.zip(binds, items)
      |> Enum.reduce(frame, fn {bind, item}, frame -> bind.(frame, item) end)
    end
  end

  defp elements({:tup, elements, _}), do: Tuple.to_list(elements)

  defp elements({:obj, id} = value) do
    heap = Turn.heap()

    if Heap.kind(heap, id) == :list,
      do: Heap.list_items(heap, id),
      else: raise_error(:type, "can't unpack #{Ops.describe(value, heap)}")
  end

  defp elements(value), do: raise_error(:type, "can't unpack #{Ops.describe(value, Turn.heap())}")

  # ---------------------------------------------------------------------
  # Assignment

  defp assign(op, {:local, _, id}, value, ctx) do
    if op in [:=, :"+="] and not MapSet.member?(ctx.boxed, id),
      do: assign_plain(op, id, value),
      else: assign_local(op, id, value, ctx)
  end

  defp assign(op, {:field, _, _, index}, value, _ctx) do
    update = update(op)

    fn frame ->
      Turn.set_field(index, update.(fn -> Turn.field(index) end, value.(frame)))
      {:ok, frame}
    end
  end

  defp assign(:=, {:index, _, target, index}, value, ctx) do
    container = expr(target, ctx)
    key = expr(index, ctx)

    fn frame ->
      c = container.(frame)
      k = key.(frame)
      set(c, k, value.(frame))
      {:ok, frame}
    end
  end

  defp assign(op, {:index, _, target, index}, value, ctx) do
    container = expr(target, ctx)
    key = expr(index, ctx)
    combine = combine(op)

    fn frame ->
      c = container.(frame)
      k = key.(frame)
      v = value.(frame)
      set(c, k, combine.(get(c, k), v))
      {:ok, frame}
    end
  end

  defp assign_local(op, id, value, ctx) do
    read = local(id, ctx)

    write =
      if MapSet.member?(ctx.boxed, id) do
        fn frame, v ->
          {:obj, box} = elem(frame, id)
          Turn.put_heap(Heap.box_set(Turn.heap(), box, v))
          frame
        end
      else
        fn frame, v -> put_elem(frame, id, v) end
      end

    update = update(op)
    fn frame -> {:ok, write.(frame, update.(fn -> read.(frame) end, value.(frame)))} end
  end

  # Assign to a local that isn't boxed without the closures
  # `assign_local/4` uses.
  defp assign_plain(:=, id, value), do: fn frame -> {:ok, put_elem(frame, id, value.(frame))} end

  defp assign_plain(:"+=", id, value),
    do: fn frame -> {:ok, put_elem(frame, id, add(elem(frame, id), value.(frame)))} end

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
  defp combine(:"-="), do: fn a, b -> Ops.binary(:-, a, b, Turn.heap()) end
  defp combine(:"*="), do: fn a, b -> Ops.binary(:*, a, b, Turn.heap()) end
  defp combine(:"/="), do: fn a, b -> Ops.binary(:/, a, b, Turn.heap()) end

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

  defp add(a, b), do: Ops.binary(:+, a, b, Turn.heap())

  # Returns whether `a is b`: the same object for lists and maps, and the
  # same value for anything else.
  defp identical?({:obj, a}, {:obj, b}), do: a == b
  defp identical?(a, b), do: Ops.same?(a, b, &Cost.charge_compare/1)

  defp get({:obj, id}, key), do: Heap.get(Turn.heap(), id, key, &Cost.charge_key/1)

  defp get({:tup, elements, _}, key),
    do: elem(elements, Heap.index!(key, tuple_size(elements), "tuple"))

  defp get({:bytes, data}, key), do: :binary.at(data, Heap.index!(key, byte_size(data), "bytes"))
  defp get(container, _key), do: not_indexable(container)

  defp set({:obj, id}, key, value),
    do: Turn.put_heap(Heap.set(Turn.heap(), id, key, value, &Cost.charge_key/1))

  defp set({:tup, _, _}, _key, _value), do: raise_error(:type, "a tuple can't change")
  defp set({:bytes, _}, _key, _value), do: raise_error(:type, "bytes can't change")
  defp set(container, _key, _value), do: not_indexable(container)

  defp not_indexable(value),
    do: raise_error(:type, "#{Ops.describe(value, Turn.heap())} can't be indexed")

  # ---------------------------------------------------------------------
  # Expressions

  defp expr({:lit, _, value}, _ctx), do: fn _frame -> value end
  defp expr({:sym, _, name}, _ctx), do: fn _frame -> {:sym, name} end
  defp expr({:local, _, id}, ctx), do: local(id, ctx)
  defp expr({:field, _, _, index}, _ctx), do: fn _frame -> Turn.field(index) end
  defp expr({:this, _}, _ctx), do: fn _frame -> Turn.this() end

  defp expr({:const, _, path, name}, ctx) do
    layout = ctx.layouts[path]
    index = layout.constants[name]

    # A constant whose value is a scalar is the same every time, so use it
    # directly. Build any other (a tuple, range or lambda) on each read.
    case value_node(layout, index) do
      {:lit, _, value} -> fn _frame -> value end
      {:sym, _, sym} -> fn _frame -> {:sym, sym} end
      _ -> fn _frame -> Code.call(layout.module.hash, index, []) end
    end
  end

  defp expr({:fn_ref, _, path, name}, ctx) do
    layout = ctx.layouts[path]
    value = {:fn, layout.module.hash, layout.functions[name], {:tup, {}, 0}}
    fn _frame -> value end
  end

  defp expr({:def_ref, _, path, name}, ctx) do
    layout = ctx.layouts[path]
    value = {:def, layout.module.hash, layout.actors[name].index}
    fn _frame -> value end
  end

  defp expr({:helper, _, name}, ctx) do
    value = {:fn, ctx.hash, ctx.actor.helpers[name], {:tup, {}, 0}}
    fn _frame -> value end
  end

  defp expr({:builtin, _, module, name}, _ctx) do
    value = {:builtin, module, name}
    fn _frame -> value end
  end

  defp expr({:tuple, _, items}, ctx) do
    items = Enum.map(items, &expr(&1, ctx))
    # Build tuples of up to three elements without a list, since pairs
    # are common.
    case items do
      [a] -> fn frame -> Ops.tuple_of({a.(frame)}) end
      [a, b] -> fn frame -> Ops.tuple_of({a.(frame), b.(frame)}) end
      [a, b, c] -> fn frame -> Ops.tuple_of({a.(frame), b.(frame), c.(frame)}) end
      _ -> fn frame -> Ops.tuple(Enum.map(items, & &1.(frame))) end
    end
  end

  defp expr({:list, _, items}, ctx) do
    items = Enum.map(items, &expr(&1, ctx))

    fn frame ->
      values = Enum.map(items, & &1.(frame))
      Turn.alloc(&Heap.new_list(&1, values))
    end
  end

  defp expr({:map, _, pairs}, ctx) do
    pairs = Enum.map(pairs, fn {k, v} -> {expr(k, ctx), expr(v, ctx)} end)

    fn frame ->
      values = Enum.map(pairs, fn {k, v} -> {k.(frame), v.(frame)} end)
      Turn.alloc(fn heap -> Heap.new_map(heap, values, &Cost.charge_key/1) end)
    end
  end

  defp expr({:range, _, from, to, inclusive?}, ctx) do
    from = expr(from, ctx)
    to = expr(to, ctx)

    fn frame ->
      a = from.(frame)
      b = to.(frame)

      unless is_integer(a) and is_integer(b) do
        raise_error(:type, "a range's ends must be integers")
      end

      {:range, a, b, inclusive?}
    end
  end

  defp expr({:binop, _, op, left, right}, ctx) when op in [:&&, :||] do
    left = expr(left, ctx)
    right = expr(right, ctx)

    fn frame ->
      a = left.(frame)
      if Ops.short_circuits?(op, a, Turn.heap()), do: a, else: right.(frame)
    end
  end

  defp expr({:binop, _, :is, left, right}, ctx) do
    left = expr(left, ctx)
    right = expr(right, ctx)
    fn frame -> identical?(left.(frame), right.(frame)) end
  end

  defp expr({:binop, _, op, left, right}, ctx) when op in [:==, :!=] do
    want = op == :==

    case {scalar(left), scalar(right)} do
      {nil, nil} when want ->
        operands left, right, ctx do
          equal?(a, b)
        end

      {nil, nil} ->
        operands left, right, ctx do
          not equal?(a, b)
        end

      {nil, constant} ->
        eq_constant(left, constant, want, ctx)

      {constant, _} ->
        eq_constant(right, constant, want, ctx)
    end
  end

  for {op, accept} <- [<: [:lt], <=: [:lt, :eq], >: [:gt], >=: [:gt, :eq]] do
    defp expr({:binop, _, unquote(op), left, right}, ctx) do
      operands left, right, ctx do
        if is_number(a) and is_number(b),
          do: unquote(op)(a, b),
          else:
            Ops.compare(unquote(op), a, b, Turn.heap(), &Cost.charge_compare/1) in unquote(accept)
      end
    end
  end

  defp expr({:binop, _, :+, left, right}, ctx) do
    operands left, right, ctx do
      add(a, b)
    end
  end

  defp expr({:binop, _, :-, left, right}, ctx) do
    operands left, right, ctx do
      if is_integer(a) and is_integer(b),
        do: small(a - b),
        else: Ops.binary(:-, a, b, Turn.heap())
    end
  end

  defp expr({:binop, _, :*, left, right}, ctx) do
    operands left, right, ctx do
      if is_integer(a) and is_integer(b),
        do: small(a * b),
        else: Ops.binary(:*, a, b, Turn.heap())
    end
  end

  defp expr({:binop, _, :%, left, right}, ctx) do
    # A floored modulo of integers is no larger than the divisor, so it
    # needs no check against the cap.
    operands left, right, ctx do
      if is_integer(a) and is_integer(b) and b != 0,
        do: Integer.mod(a, b),
        else: Ops.binary(:%, a, b, Turn.heap())
    end
  end

  defp expr({:binop, _, op, left, right}, ctx) do
    left = expr(left, ctx)
    right = expr(right, ctx)

    fn frame ->
      a = left.(frame)
      b = right.(frame)
      Ops.binary(op, a, b, Turn.heap())
    end
  end

  defp expr({:unop, _, op, operand}, ctx) do
    operand = expr(operand, ctx)
    fn frame -> Ops.unary(op, operand.(frame), Turn.heap()) end
  end

  defp expr({:index, _, target, index}, ctx) do
    operands target, index, ctx do
      get(a, b)
    end
  end

  defp expr({:call, _, {:builtin, _, module, name} = callee, args}, ctx)
       when length(args) <= 3 do
    # Call the built-in's own function, without an argument list.
    case {Glebe.Builtins.Impl.direct(module, name, length(args)), args} do
      {nil, _} ->
        call(callee, args, ctx)

      {f, []} ->
        fn _frame -> f.() end

      {f, [x]} ->
        x = expr(x, ctx)
        fn frame -> f.(x.(frame)) end

      {f, [x, y]} ->
        operands x, y, ctx do
          f.(a, b)
        end

      {f, [x, y, z]} ->
        x = expr(x, ctx)
        y = expr(y, ctx)
        z = expr(z, ctx)
        fn frame -> f.(x.(frame), y.(frame), z.(frame)) end
    end
  end

  defp expr({:call, _, callee, args}, ctx), do: call(callee, args, ctx)

  defp expr({:fn, pos, _, _, captures}, ctx) do
    hash = ctx.hash
    index = ctx.layout.lambdas[pos]
    fn frame -> {:fn, hash, index, Ops.tuple(Enum.map(captures, &elem(frame, &1)))} end
  end

  # Returns the closure for a call of `callee` with the argument nodes
  # `args`.
  defp call(callee, args, ctx) do
    call = callee(callee, ctx)

    # Build the argument lists of up to four arguments without
    # `Enum.map/2`.
    case Enum.map(args, &expr(&1, ctx)) do
      [] -> fn frame -> call.(frame, []) end
      [a] -> fn frame -> call.(frame, [a.(frame)]) end
      [a, b] -> fn frame -> call.(frame, [a.(frame), b.(frame)]) end
      [a, b, c] -> fn frame -> call.(frame, [a.(frame), b.(frame), c.(frame)]) end
      [a, b, c, d] -> fn frame -> call.(frame, [a.(frame), b.(frame), c.(frame), d.(frame)]) end
      args -> fn frame -> call.(frame, Enum.map(args, & &1.(frame))) end
    end
  end

  # Returns a function from a frame and the argument values to the result.
  defp callee({:fn_ref, _, path, name}, ctx) do
    layout = ctx.layouts[path]
    hash = layout.module.hash
    index = layout.functions[name]
    fn _frame, args -> Code.call(hash, index, args) end
  end

  defp callee({:helper, _, name}, ctx) do
    hash = ctx.hash
    index = ctx.actor.helpers[name]
    fn _frame, args -> Code.call(hash, index, args) end
  end

  defp callee({:builtin, _, module, name}, _ctx),
    do: fn _frame, args -> Glebe.Builtins.Impl.call(module, name, args) end

  defp callee(expr, ctx) do
    value = expr(expr, ctx)
    fn frame, args -> Code.apply_value(value.(frame), args) end
  end

  defp local(id, ctx) do
    if MapSet.member?(ctx.boxed, id) do
      fn frame ->
        {:obj, box} = elem(frame, id)
        Heap.box_get(Turn.heap(), box)
      end
    else
      fn frame -> elem(frame, id) end
    end
  end

  defp value_node(layout, index) do
    {%Function{body: [{:return, _, node}]}, _, _} = Enum.at(layout.sources, index)
    node
  end

  # Returns an integer result, checking it against the cap only when it is
  # a bignum, as `Ops.int/1` does.
  defp small(n) when n > @small_max or n < -@small_max, do: Ops.int(n)
  defp small(n), do: n

  defp equal?(a, b) when is_number(a) and is_number(b), do: a == b
  defp equal?(a, b), do: Ops.equal?(a, b, Turn.heap(), &Cost.charge_compare/1)

  # Returns the value of `node` when it is a literal or symbol that is `==`
  # only to the same Erlang term, or a number, which is `==` to the numbers
  # Erlang's `==` accepts. Strings of 256 bytes or more cost fuel to
  # compare, so they don't count. Returns nil for anything else.
  defp scalar({:lit, _, value}) when is_number(value) or is_boolean(value), do: {value}
  defp scalar({:lit, _, nil}), do: {nil}
  defp scalar({:lit, _, s}) when is_binary(s) and byte_size(s) < 256, do: {s}
  defp scalar({:sym, _, name}), do: {{:sym, name}}
  defp scalar(_node), do: nil

  # Compares with a constant from `scalar/1`. A number compares by value
  # with any number and is unequal to anything else, and Erlang's `==`
  # does the same.
  defp eq_constant(node, {constant}, want, ctx) do
    case {operand(node, ctx), want} do
      {{:local, id}, true} -> fn frame -> elem(frame, id) == constant end
      {{:local, id}, false} -> fn frame -> elem(frame, id) != constant end
      {_, true} -> eq_closure(expr(node, ctx), constant)
      {_, false} -> ne_closure(expr(node, ctx), constant)
    end
  end

  defp eq_closure(operand, constant), do: fn frame -> operand.(frame) == constant end
  defp ne_closure(operand, constant), do: fn frame -> operand.(frame) != constant end

  # Returns how `operands/4` reads `node`: `{:local, slot}` for a local
  # that isn't boxed, `{:const, value}` for a literal or symbol, or
  # `{:expr, closure}`.
  defp operand({:local, _, id} = node, ctx) do
    if MapSet.member?(ctx.boxed, id), do: {:expr, expr(node, ctx)}, else: {:local, id}
  end

  defp operand({:lit, _, value}, _ctx), do: {:const, value}
  defp operand({:sym, _, name}, _ctx), do: {:const, {:sym, name}}
  defp operand(node, ctx), do: {:expr, expr(node, ctx)}

  # Returns whether `node` always gives `true` or `false`, so a condition
  # can skip `truthy?/1`.
  defp boolean?({:binop, _, op, _, _}) when op in [:==, :!=, :<, :<=, :>, :>=, :is], do: true
  defp boolean?({:unop, _, :!, _}), do: true
  defp boolean?(_node), do: false

  defp truthy?(true), do: true
  defp truthy?(false), do: false
  defp truthy?(nil), do: false
  defp truthy?(value), do: Ops.truthy?(value, Turn.heap())

  # ---------------------------------------------------------------------
  # Fuel

  # Returns what a simple statement charges: 1 for itself and 1 per
  # expression node it evaluates.
  defp cost(node), do: 1 + count(node)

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
