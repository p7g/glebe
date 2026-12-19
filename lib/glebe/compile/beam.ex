defmodule Glebe.Compile.Beam do
  @moduledoc """
  A spike: compiles a checked module to a BEAM module instead of closures.

  `Glebe.Compile.run/2` uses it with `backend: :beam`. Each entry `i` of
  the module becomes two Erlang functions. `x<i>(Args, Captures)` is what
  `Glebe.Code.Entry` calls. `e<i>` holds the code, and calls within the
  module go straight to it.

  A local is an Erlang variable, and each assignment makes a new one. A
  loop, and the code after an `if` or a loop, is a function of its own
  that takes every local in scope, and control moves by tail calls. A
  `return` is the value of the function. Locals that need a box (see
  `Glebe.Compile`) hold the box, as they do in a frame.

  An operator's common case is inline: integer arithmetic, comparing
  numbers, indexing bytes. Anything else calls `Glebe.Compile.Rt` or the
  function the closure compiler uses, so the two back ends agree.

  Fuel is charged at the same points and in the same amounts as the
  closure compiler charges it. Where the count lives depends on `mode`:

    * `:pdict` - in the process dictionary, as in closures.
    * `:reg` - in a variable. Each `e<i>` takes the count as its last
      argument and returns `{value, count}`. The code writes the count to
      the process dictionary before any call that can charge or throw, and
      reads it back after, so the dictionary is exact whenever other code
      looks.
    * `:none` - nowhere; the code charges nothing.

  Not handled: module names are atoms and are never reused, and
  `Glebe.Collector` doesn't unload the BEAM module when it erases a
  version.
  """

  alias Glebe.{Compile, Ops, Turn}
  alias Glebe.Check.Function
  alias Glebe.Code.Entry

  @rt Glebe.Compile.Rt
  @left Turn.left_key()
  @small_max Bitwise.bsl(1, 59) - 1
  @slow :"$glebe_slow"

  @doc """
  Returns the entries of the module `layout` describes, compiling and
  loading its BEAM module unless one is loaded already.
  """
  def entries(layout, layouts, mode) do
    name = module_name(layout.module.hash)
    if not :erlang.module_loaded(name), do: load(name, layout, layouts, mode)
    # `Glebe.Compile.Rt.call_value/2` finds the module of a function value
    # here.
    :persistent_term.put({__MODULE__, layout.module.hash}, name)

    layout.sources
    |> Enum.with_index()
    |> Enum.map(fn {{source, _owner, _actor}, i} ->
      run = :erlang.make_fun(name, :"x#{i}", 2)

      {entry_name, arity} =
        case source do
          %Function{name: n, params: params} -> {n, length(params)}
          {:fn, _, ids, _, _} -> {"fn", length(ids)}
        end

      %Entry{
        name: entry_name,
        arity: arity,
        start: fn args, captures -> {args, captures} end,
        body: fn {args, captures} -> {:return, run.(args, captures)} end
      }
    end)
  end

  @doc "Returns the name of the BEAM module for the version `hash`."
  def module_name(hash) do
    digest = :crypto.hash(:sha256, hash) |> binary_part(0, 10) |> Base.encode16(case: :lower)
    String.to_atom("glebe_beam_" <> digest)
  end

  defp load(name, layout, layouts, mode) do
    # Two loads of one name would make the first one old code, and a third
    # would kill the processes still running it.
    :global.trans({{__MODULE__, name}, self()}, fn ->
      if not :erlang.module_loaded(name) do
        {forms_us, forms} = :timer.tc(fn -> forms(name, layout, layouts, mode) end)
        {compile_us, binary} = :timer.tc(fn -> compile(forms) end)

        {load_us, {:module, ^name}} =
          :timer.tc(fn -> :code.load_binary(name, ~c"glebe", binary) end)

        # bench/compile_time.exs asks for the time of each step.
        if Application.get_env(:glebe, :beam_stats) do
          send(
            self(),
            {:glebe_beam_stats, name, forms_us, compile_us, load_us, byte_size(binary)}
          )
        end
      end
    end)
  end

  @doc "Compiles `forms`, as `forms/4` returns them, to a BEAM binary."
  def compile(forms) do
    options = [:binary, :return_errors | Application.get_env(:glebe, :beam_options, [])]
    {:ok, _name, binary} = :compile.forms(forms, options)
    binary
  end

  @doc "Returns the Erlang abstract forms of the BEAM module `name` for `layout`."
  def forms(name, layout, layouts, mode) do
    module = layout.module

    st = %{
      n: 0,
      funs: [],
      env: %{},
      fuel: nil,
      mode: mode,
      flow: %{loop: nil, ret: :plain},
      ctx: nil
    }

    st =
      layout.sources
      |> Enum.with_index()
      |> Enum.reduce(st, fn {{source, owner, actor}, i}, st ->
        ctx = %{
          layouts: layouts,
          layout: layout,
          hash: module.hash,
          actor: actor && layout.actors[actor],
          boxed: Compile.boxed(owner)
        }

        entry(source, i, %{st | ctx: ctx})
      end)

    st = %{st | ctx: %{layouts: layouts, layout: layout, hash: module.hash}}
    {dispatch, dispatch_exports} = dispatchers(layout.sources, st)
    fuel = if mode == :reg, do: 1, else: 0

    exports =
      for {{source, _owner, _actor}, i} <- Enum.with_index(layout.sources),
          export <- [{:"x#{i}", 2} | shared(source, i, fuel)],
          do: export

    [
      {:attribute, 0, :module, name},
      {:attribute, 0, :export, exports ++ dispatch_exports}
      | Enum.reverse(st.funs) ++ dispatch
    ]
  end

  # A top-level function is exported as `y<i>`, for calls from the modules
  # that import it. A lambda is only called as a value.
  defp shared(%Function{params: params}, i, fuel), do: [{:"y#{i}", length(params) + fuel}]
  defp shared(_lambda, _i, _fuel), do: []

  # Returns the functions that call an entry of this module by index, for
  # calls of function values: `d`, which takes and returns the fuel count
  # as the entries do, and the exported `dx/3`, which keeps it in the
  # process dictionary. Both take the index, the argument list and the
  # captures. An index or argument count no clause matches goes to
  # `Glebe.Code.apply_value/2`, which raises the error.
  defp dispatchers(sources, st) do
    reg? = st.mode == :reg
    fuel = if reg?, do: [var(:F)], else: []

    clauses =
      for {{source, _owner, _actor}, i} <- Enum.with_index(sources) do
        {arity, captures} =
          case source do
            %Function{params: params} -> {length(params), 0}
            {:fn, _, ids, _, captures} -> {length(ids), length(captures)}
          end

        args = for j <- 0..(arity - 1)//1, do: var(:"A#{j}")
        caps = for j <- 0..(captures - 1)//1, do: var(:"C#{j}")
        caps_pattern = if caps == [], do: any(), else: tuple([atom(:tup), tuple(caps), any()])

        clause([int(i), list(args), caps_pattern] ++ fuel, [], [
          local(:"e#{i}", args ++ caps ++ fuel)
        ])
      end

    value = tuple([atom(:fn), lit(st.ctx.hash), var(:I), var(:Caps)])
    generic = remote(Glebe.Code, :apply_value, [value, var(:Args)])

    fallback =
      if reg? do
        [put_left(var(:F)), match(var(:R), generic), tuple([var(:R), get_left()])]
      else
        [generic]
      end

    d =
      {:function, 0, :d, 3 + length(fuel),
       clauses ++ [clause([var(:I), var(:Args), var(:Caps)] ++ fuel, [], fallback)]}

    call = local(:d, [var(:I), var(:Args), var(:Caps)] ++ if(reg?, do: [get_left()], else: []))

    dx_body =
      if reg? do
        [match(tuple([var(:R), var(:F)]), call), put_left(var(:F)), var(:R)]
      else
        [call]
      end

    dx = function(:dx, [var(:I), var(:Args), var(:Caps)], dx_body)
    {[d, dx], [{:dx, 3}]}
  end

  # ---------------------------------------------------------------------
  # Abstract format

  defp var(name), do: {:var, 0, name}
  defp atom(a), do: {:atom, 0, a}
  defp int(n), do: {:integer, 0, n}
  defp lit(term), do: :erl_parse.abstract(term)
  defp tuple(items), do: {:tuple, 0, items}
  defp match(pattern, e), do: {:match, 0, pattern, e}
  defp remote(m, f, args), do: {:call, 0, {:remote, 0, atom(m), atom(f)}, args}
  defp local(f, args), do: {:call, 0, atom(f), args}
  defp op(o, a, b), do: {:op, 0, o, a, b}
  defp case_(e, clauses), do: {:case, 0, e, clauses}
  defp clause(patterns, guards, body), do: {:clause, 0, patterns, guards, body}
  defp guard(test, a), do: {:call, 0, atom(test), [a]}
  defp any, do: var(:_)

  defp list([]), do: {nil, 0}
  defp list([head | tail]), do: {:cons, 0, head, list(tail)}

  defp function(name, params, body),
    do: {:function, 0, name, length(params), [clause(params, [], body)]}

  # `if guards -> yes; true -> no end`, with `guards` a list of tests that
  # must all hold.
  defp if_([], yes, _no), do: {:block, 0, yes}

  defp if_(guards, yes, no),
    do: case_(atom(true), [clause([any()], [guards], yes), clause([any()], [], no)])

  defp get_left, do: remote(:erlang, :get, [atom(@left)])
  defp put_left(value), do: remote(:erlang, :put, [atom(@left), value])

  # ---------------------------------------------------------------------
  # State

  defp fresh(st), do: {var(:"V#{st.n}"), %{st | n: st.n + 1}}

  defp fresh_n(st, n) do
    Enum.map_reduce(List.duplicate(nil, n), st, fn _, st -> fresh(st) end)
  end

  defp fresh_fun(st, prefix), do: {:"#{prefix}#{st.n}", %{st | n: st.n + 1}}

  # Returns `to` with the counters and functions of `from`, which was
  # derived from it.
  defp carry(from, to), do: %{to | n: from.n, funs: from.funs}

  defp boxed?(st, id), do: MapSet.member?(st.ctx.boxed, id)

  defp keys(env), do: env |> Map.keys() |> Enum.sort()

  defp bindv(st, e) do
    {v, st} = fresh(st)
    {[match(v, e)], v, st}
  end

  # ---------------------------------------------------------------------
  # Continuations
  #
  # What runs after a statement is one of:
  #
  #   {:fun, f}             `f.(st)` returns its forms, generated in place
  #   {:jump, name, ids}    a call of the function `name` with the locals
  #                         `ids` and the fuel count
  #   {:outcome, tag}       the atom `tag`, inside a try (see `compound/3`)

  # Returns a `{:fun, f}` continuation that runs `f` with the loop and
  # return context of `st`, wherever it ends up being generated.
  defp kfun(st, f) do
    flow = st.flow
    {:fun, fn st -> f.(%{st | flow: flow}) end}
  end

  defp apply_k({:fun, f}, st), do: f.(st)

  defp apply_k({:jump, name, ids}, st),
    do: {[local(name, Enum.map(ids, &Map.fetch!(st.env, &1)) ++ fuel_arg(st))], st}

  defp apply_k({:outcome, tag}, st), do: {put_fuel(st) ++ [atom(tag)], st}

  # Turns a `{:fun, f}` continuation into a function, so several branches
  # can reach it without copying its code.
  defp reify({:fun, f}, st) do
    ids = keys(st.env)
    {name, st} = fresh_fun(st, "j")
    {{:jump, name, ids}, define(st, name, ids, f)}
  end

  defp reify(k, st), do: {k, st}

  # Adds the function `name`, which takes the locals `ids` and the fuel
  # count and runs the forms `f` returns.
  defp define(st, name, ids, f) do
    {params, inner} = fresh_n(st, length(ids))
    {fuel, inner} = if st.mode == :reg, do: fresh(inner), else: {nil, inner}
    inner = %{inner | env: Map.new(Enum.zip(ids, params)), fuel: fuel}
    {forms, inner} = f.(inner)
    fun = function(name, params ++ List.wrap(fuel), forms)
    carry(%{inner | funs: [fun | inner.funs]}, st)
  end

  # ---------------------------------------------------------------------
  # Fuel

  defp fuel_arg(%{mode: :reg} = st), do: [st.fuel]
  defp fuel_arg(_st), do: []

  defp put_fuel(%{mode: :reg} = st), do: [put_left(st.fuel)]
  defp put_fuel(_st), do: []

  defp get_fuel(%{mode: :reg} = st) do
    {f, st} = fresh(st)
    {[match(f, get_left())], %{st | fuel: f}}
  end

  defp get_fuel(st), do: {[], st}

  defp charge(st, 0), do: {[], st}
  defp charge(%{mode: :none} = st, _cost), do: {[], st}

  defp charge(%{mode: :pdict} = st, cost) do
    {l, st} = fresh(st)

    forms = [
      match(l, op(:-, get_left(), int(cost))),
      put_left(l),
      if_([op(:<, l, int(0))], [remote(Turn, :refill, [])], [atom(:ok)])
    ]

    {forms, st}
  end

  defp charge(%{mode: :reg} = st, cost) do
    {f, next} = fresh(st)
    {l, next} = fresh(next)

    form =
      match(
        f,
        case_(op(:-, st.fuel, int(cost)), [
          clause([l], [[op(:<, l, int(0))]], [remote(@rt, :refill, [l])]),
          clause([l], [], [l])
        ])
      )

    {[form], %{next | fuel: f}}
  end

  # Calls `m:f(args)`. Unless `kind` is `:pure`, the call can charge or
  # throw, so the process dictionary holds the fuel count around it.
  defp callout(st, m, f, args, kind \\ :charges) do
    {v, st} = fresh(st)
    call = match(v, remote(m, f, args))

    if st.mode == :reg and kind == :charges do
      before = put_fuel(st)
      {reload, st} = get_fuel(st)
      {before ++ [call] ++ reload, v, st}
    else
      {[call], v, st}
    end
  end

  # Returns `{forms, value, st}` for an operation with an inline fast path
  # and the slow path `m:f(args)`. `build.(wrap, slow)` returns the
  # expression: `wrap.(e)` is the last expression of a branch that took the
  # fast path with result `e`, and `slow.(1)` and `slow.(2)` are two copies
  # of the slow path, each the body of a branch.
  defp fastslow(st, {m, f, args}, build) do
    {v, st} = fresh(st)
    {r1, st} = fresh(st)
    {r2, st} = fresh(st)
    call = remote(m, f, args)

    if st.mode == :reg do
      fuel = st.fuel
      {f2, st} = fresh(st)

      slow = fn i ->
        [
          put_left(fuel),
          match(elem({r1, r2}, i - 1), call),
          tuple([elem({r1, r2}, i - 1), get_left()])
        ]
      end

      e = build.(fn e -> tuple([e, fuel]) end, slow)
      {[match(tuple([v, f2]), e)], v, %{st | fuel: f2}}
    else
      e = build.(fn e -> e end, fn _ -> [call] end)
      {[match(v, e)], v, st}
    end
  end

  # An operation whose fast path is `fast`, a call that returns the slow
  # atom when it can't do the work.
  defp sentinel(st, fast, slow) do
    {x, st} = fresh(st)

    fastslow(st, slow, fn wrap, slow ->
      case_(fast, [clause([atom(@slow)], [], slow.(1)), clause([x], [], [wrap.(x)])])
    end)
  end

  # ---------------------------------------------------------------------
  # Entries

  defp entry(source, i, st) do
    {params, captures, body} =
      case source do
        %Function{params: params, body: body} -> {params, [], body}
        {:fn, _, ids, body, captures} -> {ids, captures, body}
      end

    args = for j <- 0..(length(params) - 1)//1, do: var(:"A#{j}")
    caps = for j <- 0..(length(captures) - 1)//1, do: var(:"C#{j}")
    inner = :"e#{i}"
    caps_pattern = if caps == [], do: any(), else: tuple([atom(:tup), tuple(caps), any()])

    wrapper_body =
      if st.mode == :reg do
        [
          match(tuple([var(:R), var(:F)]), local(inner, args ++ caps ++ [get_left()])),
          put_left(var(:F)),
          var(:R)
        ]
      else
        [local(inner, args ++ caps)]
      end

    wrapper = function(:"x#{i}", [list(args), caps_pattern], wrapper_body)

    {fuel, st} = if st.mode == :reg, do: fresh(st), else: {nil, st}

    st = %{
      st
      | env: Map.new(Enum.zip(captures, caps)),
        fuel: fuel,
        flow: %{loop: nil, ret: :plain}
    }

    {prologue, st} = bind_all(Enum.zip(params, args), st)
    {forms, st} = block(body, st, 1, kfun(st, fn st -> ret(st, atom(nil)) end))
    fun = function(inner, args ++ caps ++ List.wrap(fuel), prologue ++ forms)

    # Export a function under another name instead of exporting `e<i>`,
    # because the Erlang compiler infers argument types only for functions
    # that aren't exported.
    shared =
      case source do
        %Function{} ->
          params = args ++ if(st.mode == :reg, do: [var(:F)], else: [])
          [function(:"y#{i}", params, [local(inner, params)])]

        _ ->
          []
      end

    %{st | funs: [fun, wrapper | shared ++ st.funs]}
  end

  # Puts `value` in the newly declared local `id`.
  defp bind(id, value, st) do
    if boxed?(st, id) do
      {forms, box, st} = callout(st, @rt, :new_box, [value])
      {forms, %{st | env: Map.put(st.env, id, box)}}
    else
      {[], %{st | env: Map.put(st.env, id, value)}}
    end
  end

  defp bind_all(pairs, st) do
    Enum.reduce(pairs, {[], st}, fn {id, value}, {forms, st} ->
      {more, st} = bind(id, value, st)
      {forms ++ more, st}
    end)
  end

  defp ret(st, value) do
    case {st.flow.ret, st.mode} do
      {:plain, :reg} -> {[tuple([value, st.fuel])], st}
      {:plain, _} -> {[value], st}
      {:outcome, _} -> {put_fuel(st) ++ [tuple([atom(:return), value])], st}
    end
  end

  # ---------------------------------------------------------------------
  # Statements

  # Returns the forms that run `stmts` and then `k`, charging as
  # `Glebe.Compile` does: once per straight-line run, with `entry` added
  # to the first.
  defp block(stmts, st, entry, k) do
    {runs, last} =
      Enum.reduce(stmts, {[], []}, fn stmt, {runs, current} ->
        if Compile.compound?(stmt),
          do: {[Enum.reverse([stmt | current]) | runs], []},
          else: {runs, [stmt | current]}
      end)

    runs = Enum.reverse(if last == [], do: runs, else: [Enum.reverse(last) | runs])

    items =
      case runs do
        [] -> [{:charge, entry}]
        [first | rest] -> run(first, entry) ++ Enum.flat_map(rest, &run(&1, 0))
      end

    seq(items, st, k)
  end

  defp run(stmts, extra) do
    cost = stmts |> Enum.map(&Compile.prepaid_cost/1) |> Enum.sum()
    [{:charge, cost + extra} | Enum.map(stmts, &{:stmt, &1})]
  end

  defp seq([], st, k), do: apply_k(k, st)

  defp seq([{:charge, cost} | rest], st, k) do
    {forms, st} = charge(st, cost)
    {more, st} = seq(rest, st, k)
    {forms ++ more, st}
  end

  defp seq([{:stmt, stmt} | rest], st, k) do
    cond do
      elem(stmt, 0) in [:return, :break, :continue, :raise] ->
        # The statements after it never run.
        last(stmt, st)

      Compile.compound?(stmt) ->
        k = if rest == [], do: k, else: kfun(st, fn st -> seq(rest, st, k) end)
        compound(stmt, st, k)

      true ->
        {forms, st} = simple(stmt, st)
        {more, st} = seq(rest, st, k)
        {forms ++ more, st}
    end
  end

  defp last({:return, _, nil}, st), do: ret(st, atom(nil))

  defp last({:return, _, e}, st) do
    {pre, v, st} = expr(e, st)
    {forms, st} = ret(st, v)
    {pre ++ forms, st}
  end

  defp last({:break, _}, st), do: apply_k(st.flow.loop.break, st)
  defp last({:continue, _}, st), do: apply_k(st.flow.loop.continue, st)

  defp last({:raise, _, e}, st) do
    {pre, v, st} = expr(e, st)
    {pre ++ put_fuel(st) ++ [remote(@rt, :raise_value, [v])], st}
  end

  defp simple({:let, _, [id], e}, st) do
    {pre, v, st} = expr(e, st)
    {forms, st} = bind(id, v, st)
    {pre ++ forms, st}
  end

  defp simple({:let, _, ids, e}, st) do
    {pre, v, st} = expr(e, st)
    {forms, st} = unpack(ids, v, st)
    {pre ++ forms, st}
  end

  defp simple({:assign, _, op, target, e}, st), do: assign(op, target, e, st)

  defp simple(e, st) do
    {pre, _v, st} = expr(e, st)
    {pre, st}
  end

  defp unpack(ids, value, st) do
    {call, items, st} = callout(st, @rt, :unpack, [value, int(length(ids))])
    {vars, st} = fresh_n(st, length(ids))
    {forms, st} = bind_all(Enum.zip(ids, vars), st)
    {call ++ [match(list(vars), items)] ++ forms, st}
  end

  defp assign(op, {:local, _, id}, e, st) do
    {pre, v, st} = expr(e, st)

    if boxed?(st, id) do
      box = Map.fetch!(st.env, id)

      {forms, new, st} =
        if op == := do
          {[], v, st}
        else
          {read, current, st} = callout(st, @rt, :box_get, [box], :pure)
          {forms, new, st} = combine(op, current, v, st)
          {read ++ forms, new, st}
        end

      {write, _, st} =
        sentinel(st, remote(@rt, :fast_box_set, [box, new]), {@rt, :box_set, [box, new]})

      {pre ++ forms ++ write, st}
    else
      {forms, new, st} =
        if op == :=, do: {[], v, st}, else: combine(op, Map.fetch!(st.env, id), v, st)

      {pre ++ forms, %{st | env: Map.put(st.env, id, new)}}
    end
  end

  defp assign(op, {:field, _, _, index}, e, st) do
    {pre, v, st} = expr(e, st)

    {forms, new, st} =
      if op == := do
        {[], v, st}
      else
        {read, current, st} = callout(st, Turn, :field, [int(index)], :pure)
        {forms, new, st} = combine(op, current, v, st)
        {read ++ forms, new, st}
      end

    {write, _, st} = callout(st, Turn, :set_field, [int(index), new], :pure)
    {pre ++ forms ++ write, st}
  end

  defp assign(op, {:index, _, target, index}, e, st) do
    {pre, [c, k, v], st} = exprs([target, index, e], st)

    {forms, new, st} =
      if op == := do
        {[], v, st}
      else
        {read, current, st} = index(c, k, st)
        {forms, new, st} = combine(op, current, v, st)
        {read ++ forms, new, st}
      end

    {write, _, st} =
      sentinel(st, remote(@rt, :fast_set, [c, k, new]), {@rt, :set, [c, k, new]})

    {pre ++ forms ++ write, st}
  end

  defp combine(:"+=", a, b, st), do: arithmetic(:+, a, b, st)
  defp combine(:"-=", a, b, st), do: arithmetic(:-, a, b, st)
  defp combine(:"*=", a, b, st), do: arithmetic(:*, a, b, st)
  defp combine(:"/=", a, b, st), do: callout(st, @rt, :binary, [atom(:/), a, b])

  # Returns `{forms, boolean, st}` for whether `value`, the value of
  # `node`, counts as true.
  defp truth(node, value, st) do
    if Compile.boolean?(node) do
      {[], value, st}
    else
      bindv(
        st,
        case_(value, [
          clause([atom(true)], [], [atom(true)]),
          clause([atom(false)], [], [atom(false)]),
          clause([atom(nil)], [], [atom(false)]),
          clause([any()], [], [remote(@rt, :truthy, [value])])
        ])
      )
    end
  end

  defp compound({:if, _, clauses, else_body}, st, k) do
    {k, st} = reify(k, st)
    if_clauses(clauses, 0, else_body, st, k)
  end

  defp compound({:while, _, cond, body}, st, k) do
    {k, st} = reify(k, st)
    ids = keys(st.env)
    {name, st} = fresh_fun(st, "w")
    again = {:jump, name, ids}
    flow = %{st.flow | loop: %{break: k, continue: again}}

    st =
      define(st, name, ids, fn st ->
        {pre, v, st} = expr(cond, st)
        {test, b, st} = truth(cond, v, st)
        # Each iteration pays for the check after it when its body starts.
        {body_forms, st_body} = block(body, %{st | flow: flow}, Compile.count(cond), again)
        {after_forms, st_after} = apply_k(k, carry(st_body, st))

        form =
          case_(b, [clause([atom(true)], [], body_forms), clause([atom(false)], [], after_forms)])

        {pre ++ test ++ [form], st_after}
      end)

    apply_k(again, st)
  end

  defp compound({:for, _, bind_ids, {:range, _, from, to, inclusive?}, body}, st, k) do
    {k, st} = reify(k, st)
    {pre, [a, b], st} = exprs([from, to], st)
    {n, st} = fresh_fun(st, "")
    iter = {:iter, n}
    last = {:last, n}
    ids = [iter, last | keys(st.env)]
    {name, st} = fresh_fun(st, "r")
    again = {:jump, name, ids}
    flow = %{st.flow | loop: %{break: k, continue: again}}

    st =
      define(st, name, ids, fn st ->
        i = Map.fetch!(st.env, iter)
        {next, st} = fresh(st)
        body_st = %{st | env: Map.put(st.env, iter, next), flow: flow}
        {bind, body_st} = bind_loop(bind_ids, i, body_st)
        {body_forms, st_body} = block(body, body_st, 1, again)
        {after_forms, st_after} = apply_k(k, carry(st_body, st))

        form =
          if_(
            [op(:"=<", i, Map.fetch!(st.env, last))],
            [match(next, op(:+, i, int(1)))] ++ bind ++ body_forms,
            after_forms
          )

        {[form], st_after}
      end)

    # A range's ends must be integers, as building the range checks.
    check =
      if_(
        [guard(:is_integer, a), guard(:is_integer, b)],
        [atom(:ok)],
        put_fuel(st) ++ [remote(@rt, :range, [a, b, atom(inclusive?)])]
      )

    {end_forms, stop, st} = if inclusive?, do: {[], b, st}, else: bindv(st, op(:-, b, int(1)))
    env = st.env |> Map.put(iter, a) |> Map.put(last, stop)
    {call, _} = apply_k(again, %{st | env: env})
    {pre ++ [check] ++ end_forms ++ call, st}
  end

  defp compound({:for, _, bind_ids, iterable, body}, st, k) do
    {k, st} = reify(k, st)
    {pre, items, st} = expr(iterable, st)
    {iteration, it, st} = callout(st, Compile, :iteration, [items])
    {n, st} = fresh_fun(st, "")
    iter = {:iter, n}
    last = {:last, n}
    item = {:item, n}
    ids = [iter, last | keys(st.env)]
    {name, st} = fresh_fun(st, "l")
    {body_name, st} = fresh_fun(st, "b")
    again = {:jump, name, ids}
    enter = {:jump, body_name, [item | ids]}
    flow = %{st.flow | loop: %{break: k, continue: again}}

    # The loop function takes the elements left as a list, or the next
    # integer of a range and its last one.
    st =
      define(st, name, ids, fn st ->
        s = Map.fetch!(st.env, iter)
        {head, st} = fresh(st)
        {tail, st} = fresh(st)
        {next, st} = fresh(st)

        {from_list, _} =
          apply_k(enter, %{st | env: st.env |> Map.put(item, head) |> Map.put(iter, tail)})

        {from_range, _} =
          apply_k(enter, %{st | env: st.env |> Map.put(item, s) |> Map.put(iter, next)})

        {after_forms, st} = apply_k(k, st)

        form =
          case_(s, [
            clause([{:cons, 0, head, tail}], [], from_list),
            clause([{nil, 0}], [], after_forms),
            clause(
              [any()],
              [[guard(:is_integer, s), op(:"=<", s, Map.fetch!(st.env, last))]],
              [match(next, op(:+, s, int(1)))] ++ from_range
            ),
            clause([any()], [], after_forms)
          ])

        {[form], st}
      end)

    st =
      define(st, body_name, [item | ids], fn st ->
        value = Map.fetch!(st.env, item)
        body_st = %{st | env: Map.delete(st.env, item), flow: flow}
        {bind, body_st} = bind_loop(bind_ids, value, body_st)
        {body_forms, st_body} = block(body, body_st, 1, again)
        {bind ++ body_forms, carry(st_body, st)}
      end)

    {first, st} = fresh(st)
    {stop, st} = fresh(st)

    {range_call, _} =
      apply_k(again, %{st | env: st.env |> Map.put(iter, first) |> Map.put(last, stop)})

    {list_call, _} =
      apply_k(again, %{st | env: st.env |> Map.put(iter, it) |> Map.put(last, atom(nil))})

    form =
      case_(it, [
        clause([tuple([first, stop])], [], range_call),
        clause([any()], [], list_call)
      ])

    {pre ++ iteration ++ [form], st}
  end

  # A try runs its body, its catch body and its finally body each as an
  # expression that ends in an outcome: `ok`, `{return, Value}`, `break`
  # or `continue`. The locals a try assigns are boxed, so the locals in
  # scope are the same variables after it as before.
  defp compound({:try, _, body, catch_id, catch_body, finally_body}, st, k) do
    flow = st.flow

    inside = %{
      loop: flow.loop && %{break: {:outcome, :break}, continue: {:outcome, :continue}},
      ret: :outcome
    }

    {o1, st} = fresh(st)
    {thrown, st} = fresh(st)
    {body_forms, st_body} = block(body, %{st | flow: inside}, 0, {:outcome, :ok})
    st = carry(st_body, st)
    forms = [match(o1, try_(body_forms, thrown))]

    {forms, outcome, st} =
      if catch_body do
        {o2, st} = fresh(st)
        {thrown2, st} = fresh(st)
        # A variable bound in a catch clause can't be used after the try.
        {thrown, st} = fresh(st)
        {reload, handler} = get_fuel(%{st | flow: inside})
        {build, error, handler} = callout(handler, Compile, :error_value, [thrown])
        {bind, handler} = bind(catch_id, error, handler)
        {handler_forms, handler} = block(catch_body, handler, 0, {:outcome, :ok})

        form =
          match(
            o2,
            case_(o1, [
              clause([tuple([atom(:thrown), thrown])], [], [
                try_(reload ++ build ++ bind ++ handler_forms, thrown2)
              ]),
              clause([any()], [], [o1])
            ])
          )

        {forms ++ [form], o2, carry(handler, st)}
      else
        {forms, o1, st}
      end

    {forms, outcome, st} =
      if finally_body do
        {o3, st} = fresh(st)
        {other, st} = fresh(st)
        {reload, final} = get_fuel(%{st | flow: inside})
        {final_forms, final} = block(finally_body, final, 0, {:outcome, :ok})

        # A `return`, `break` or `continue` in `finally` replaces what the
        # try was doing.
        form =
          match(
            o3,
            case_({:block, 0, reload ++ final_forms}, [
              clause([atom(:ok)], [], [outcome]),
              clause([other], [], [other])
            ])
          )

        {forms ++ [form], o3, carry(final, st)}
      else
        {forms, outcome, st}
      end

    {reload, st} = get_fuel(st)
    {value, st} = fresh(st)
    {rethrown, st} = fresh(st)
    {ok_forms, st_ok} = apply_k(k, st)
    {return_forms, st_return} = ret(carry(st_ok, st), value)
    st = carry(st_return, st)

    loop_clauses =
      if flow.loop do
        {break_forms, _} = apply_k(flow.loop.break, st)
        {continue_forms, _} = apply_k(flow.loop.continue, st)
        [clause([atom(:break)], [], break_forms), clause([atom(:continue)], [], continue_forms)]
      else
        []
      end

    dispatch =
      case_(
        outcome,
        [
          clause([atom(:ok)], [], ok_forms),
          clause([tuple([atom(:return), value])], [], return_forms)
        ] ++
          loop_clauses ++
          [clause([tuple([atom(:thrown), rethrown])], [], [remote(:erlang, :throw, [rethrown])])]
      )

    {forms ++ reload ++ [dispatch], st}
  end

  # `try Body catch` an error the program can catch `-> {thrown, Thrown} end`.
  defp try_(body, thrown) do
    caught = fn pattern ->
      clause(
        [tuple([atom(:throw), match(pattern, thrown), any()])],
        [],
        [tuple([atom(:thrown), thrown])]
      )
    end

    {:try, 0, body, [],
     [
       caught.(tuple([atom(:glebe_raise), any()])),
       caught.(tuple([atom(:glebe_error), any(), any()]))
     ], []}
  end

  defp if_clauses([], _i, nil, st, k), do: apply_k(k, st)
  defp if_clauses([], _i, else_body, st, k), do: block(else_body, st, 0, k)

  defp if_clauses([{cond, body} | rest], i, else_body, st, k) do
    # The run that ends with this if has paid for the first condition.
    {paid, st} = if i == 0, do: {[], st}, else: charge(st, Compile.count(cond))
    {pre, v, st} = expr(cond, st)
    {test, b, st} = truth(cond, v, st)
    {then_forms, st_then} = block(body, st, 0, k)
    {else_forms, st_else} = if_clauses(rest, i + 1, else_body, carry(st_then, st), k)

    form = case_(b, [clause([atom(true)], [], then_forms), clause([atom(false)], [], else_forms)])
    {paid ++ pre ++ test ++ [form], carry(st_else, st)}
  end

  defp bind_loop([id], value, st), do: bind(id, value, st)
  defp bind_loop(ids, value, st), do: unpack(ids, value, st)

  # ---------------------------------------------------------------------
  # Expressions
  #
  # `expr/2` returns `{forms, value, st}`: the forms to run first, and a
  # variable or literal that holds the value after them.

  defp exprs(nodes, st) do
    {parts, st} =
      Enum.map_reduce(nodes, st, fn node, st ->
        {pre, v, st} = expr(node, st)
        {{pre, v}, st}
      end)

    {Enum.flat_map(parts, &elem(&1, 0)), Enum.map(parts, &elem(&1, 1)), st}
  end

  defp expr({:lit, _, value}, st), do: {[], lit(value), st}
  defp expr({:sym, _, name}, st), do: {[], lit({:sym, name}), st}

  defp expr({:local, _, id}, st) do
    v = Map.fetch!(st.env, id)
    if boxed?(st, id), do: callout(st, @rt, :box_get, [v], :pure), else: {[], v, st}
  end

  defp expr({:field, _, _, index}, st), do: callout(st, Turn, :field, [int(index)], :pure)
  defp expr({:this, _}, st), do: callout(st, Turn, :this, [], :pure)

  defp expr({:const, _, path, name}, st) do
    layout = st.ctx.layouts[path]
    index = layout.constants[name]

    case Compile.value_node(layout, index) do
      {:lit, _, value} -> {[], lit(value), st}
      {:sym, _, sym} -> {[], lit({:sym, sym}), st}
      _ -> callout(st, @rt, :call_entry, [lit(layout.module.hash), int(index), list([])])
    end
  end

  defp expr({:fn_ref, _, path, name}, st) do
    layout = st.ctx.layouts[path]
    {[], lit({:fn, layout.module.hash, layout.functions[name], {:tup, {}, 0}}), st}
  end

  defp expr({:def_ref, _, path, name}, st) do
    layout = st.ctx.layouts[path]
    {[], lit({:def, layout.module.hash, layout.actors[name].index}), st}
  end

  defp expr({:helper, _, name}, st),
    do: {[], lit({:fn, st.ctx.hash, st.ctx.actor.helpers[name], {:tup, {}, 0}}), st}

  defp expr({:builtin, _, module, name}, st), do: {[], lit({:builtin, module, name}), st}

  defp expr({:tuple, _, items}, st) do
    {pre, vals, st} = exprs(items, st)
    n = length(vals)

    {forms, v, st} =
      if n in 1..3 do
        # A tuple of values that aren't tuples or functions has its own
        # length as its size, and can't pass the cap.
        fastslow(st, {Ops, :tuple, [list(vals)]}, fn wrap, slow ->
          if_(
            Enum.flat_map(vals, &leaf_guard/1),
            [wrap.(tuple([atom(:tup), tuple(vals), int(n)]))],
            slow.(1)
          )
        end)
      else
        callout(st, Ops, :tuple, [list(vals)])
      end

    {pre ++ forms, v, st}
  end

  defp expr({:list, _, items}, st) do
    {pre, vals, st} = exprs(items, st)
    {forms, v, st} = callout(st, @rt, :new_list, [list(vals)])
    {pre ++ forms, v, st}
  end

  defp expr({:map, _, pairs}, st) do
    {pre, vals, st} = exprs(Enum.flat_map(pairs, fn {k, v} -> [k, v] end), st)
    entries = vals |> Enum.chunk_every(2) |> Enum.map(&tuple/1)
    {forms, v, st} = callout(st, @rt, :new_map, [list(entries)])
    {pre ++ forms, v, st}
  end

  defp expr({:range, _, from, to, inclusive?}, st) do
    {pre, [a, b], st} = exprs([from, to], st)

    {forms, v, st} =
      fastslow(st, {@rt, :range, [a, b, atom(inclusive?)]}, fn wrap, slow ->
        if_(
          [guard(:is_integer, a), guard(:is_integer, b)],
          [wrap.(tuple([atom(:range), a, b, atom(inclusive?)]))],
          slow.(1)
        )
      end)

    {pre ++ forms, v, st}
  end

  defp expr({:binop, _, op, left, right}, st) when op in [:&&, :||] do
    {pre, a, st} = expr(left, st)
    {test, b, st} = truth(left, a, st)
    {right_forms, r, st_right} = expr(right, st)
    {v, next} = fresh(carry(st_right, st))
    # `&&` returns its left operand when that counts as false, `||` when
    # it counts as true.
    short = op == :||

    if st_right.fuel == st.fuel do
      form =
        match(
          v,
          case_(b, [
            clause([atom(short)], [], [a]),
            clause([atom(not short)], [], right_forms ++ [r])
          ])
        )

      {pre ++ test ++ [form], v, next}
    else
      {fuel, next} = fresh(next)

      form =
        match(
          tuple([v, fuel]),
          case_(b, [
            clause([atom(short)], [], [tuple([a, st.fuel])]),
            clause([atom(not short)], [], right_forms ++ [tuple([r, st_right.fuel])])
          ])
        )

      {pre ++ test ++ [form], v, %{next | fuel: fuel}}
    end
  end

  defp expr({:binop, _, :is, left, right}, st) do
    {pre, [a, b], st} = exprs([left, right], st)
    {forms, v, st} = callout(st, Compile, :identical?, [a, b])
    {pre ++ forms, v, st}
  end

  defp expr({:binop, _, op, left, right}, st) when op in [:==, :!=] do
    {erl, slow_name} = if op == :==, do: {:==, :equal}, else: {:"/=", :not_equal}

    case {Compile.scalar(left), Compile.scalar(right)} do
      {nil, nil} ->
        {pre, [a, b], st} = exprs([left, right], st)

        {forms, v, st} =
          fastslow(st, {@rt, slow_name, [a, b]}, fn wrap, slow ->
            if_([guard(:is_number, a), guard(:is_number, b)], [wrap.(op(erl, a, b))], slow.(1))
          end)

        {pre ++ forms, v, st}

      {nil, {constant}} ->
        {pre, a, st} = expr(left, st)
        {forms, v, st} = bindv(st, op(erl, a, lit(constant)))
        {pre ++ forms, v, st}

      {{constant}, _} ->
        {pre, b, st} = expr(right, st)
        {forms, v, st} = bindv(st, op(erl, b, lit(constant)))
        {pre ++ forms, v, st}
    end
  end

  defp expr({:binop, _, op, left, right}, st) when op in [:<, :<=, :>, :>=] do
    {pre, [a, b], st} = exprs([left, right], st)
    erl = if op == :<=, do: :"=<", else: op

    {forms, v, st} =
      fastslow(st, {@rt, :compare, [atom(op), a, b]}, fn wrap, slow ->
        if_([guard(:is_number, a), guard(:is_number, b)], [wrap.(op(erl, a, b))], slow.(1))
      end)

    {pre ++ forms, v, st}
  end

  defp expr({:binop, _, op, left, right}, st) when op in [:+, :-, :*, :%] do
    {pre, [a, b], st} = exprs([left, right], st)
    {forms, v, st} = arithmetic(op, a, b, st)
    {pre ++ forms, v, st}
  end

  defp expr({:binop, _, op, left, right}, st) do
    {pre, [a, b], st} = exprs([left, right], st)
    {forms, v, st} = callout(st, @rt, :binary, [atom(op), a, b])
    {pre ++ forms, v, st}
  end

  defp expr({:unop, _, :!, operand}, st) do
    {pre, a, st} = expr(operand, st)

    {forms, v, st} =
      fastslow(st, {@rt, :unary, [atom(:!), a]}, fn wrap, slow ->
        if_([guard(:is_boolean, a)], [wrap.({:op, 0, :not, a})], slow.(1))
      end)

    {pre ++ forms, v, st}
  end

  defp expr({:unop, _, op, operand}, st) do
    {pre, a, st} = expr(operand, st)
    {forms, v, st} = callout(st, @rt, :unary, [atom(op), a])
    {pre ++ forms, v, st}
  end

  defp expr({:index, _, target, key}, st) do
    {pre, [c, k], st} = exprs([target, key], st)
    {forms, v, st} = index(c, k, st)
    {pre ++ forms, v, st}
  end

  defp expr({:call, _, {:builtin, _, module, name}, args}, st) do
    {pre, vals, st} = exprs(args, st)
    {forms, v, st} = builtin(module, name, vals, st)
    {pre ++ forms, v, st}
  end

  defp expr({:call, _, {:fn_ref, _, path, name}, args}, st) do
    layout = st.ctx.layouts[path]
    {pre, vals, st} = exprs(args, st)
    {forms, v, st} = call(layout.module.hash, layout.functions[name], vals, st)
    {pre ++ forms, v, st}
  end

  defp expr({:call, _, {:helper, _, name}, args}, st) do
    {pre, vals, st} = exprs(args, st)
    {forms, v, st} = call(st.ctx.hash, st.ctx.actor.helpers[name], vals, st)
    {pre ++ forms, v, st}
  end

  defp expr({:call, _, callee, args}, st) do
    # The arguments are evaluated before the function, as in closures.
    {pre, vals, st} = exprs(args, st)
    {callee_forms, f, st} = expr(callee, st)
    {i, st} = fresh(st)
    {caps, st} = fresh(st)
    {h, st} = fresh(st)

    # Call a function of this module through `d`, which keeps the fuel
    # count in a variable, and any other value through the runtime.
    {forms, v, st} =
      fastslow(st, {@rt, :call_value, [f, list(vals)]}, fn _wrap, slow ->
        case_(f, [
          clause(
            [tuple([atom(:fn), h, i, caps])],
            [[op(:"=:=", h, lit(st.ctx.hash))]],
            [local(:d, [i, list(vals), caps] ++ fuel_arg(st))]
          ),
          clause([any()], [], slow.(1))
        ])
      end)

    {pre ++ callee_forms ++ forms, v, st}
  end

  defp expr({:fn, pos, _, _, captures}, st) do
    boxes = Enum.map(captures, &Map.fetch!(st.env, &1))

    bindv(
      st,
      tuple([
        atom(:fn),
        lit(st.ctx.hash),
        int(st.ctx.layout.lambdas[pos]),
        tuple([atom(:tup), tuple(boxes), int(length(boxes))])
      ])
    )
  end

  # Calls entry `index` of the module `hash`: directly when it is this
  # module, passing the fuel count, and through `Glebe.Code` otherwise.
  defp call(hash, index, vals, st) do
    cond do
      st.mode == :reg ->
        {v, st} = fresh(st)
        {fuel, next} = fresh(st)
        form = match(tuple([v, fuel]), entry_call(hash, index, vals ++ [st.fuel], st))
        {[form], v, %{next | fuel: fuel}}

      true ->
        bindv(st, entry_call(hash, index, vals, st))
    end
  end

  # Every module of one compile run uses the same back end and fuel
  # mode, so a function of another module takes the same arguments under
  # its exported name.
  defp entry_call(hash, index, args, st) do
    if hash == st.ctx.hash,
      do: local(:"e#{index}", args),
      else: remote(module_name(hash), :"y#{index}", args)
  end

  defp index(c, k, st) do
    {bin, st} = fresh(st)
    {x, st} = fresh(st)

    fastslow(st, {Compile, :get, [c, k]}, fn wrap, slow ->
      case_(c, [
        clause(
          [tuple([atom(:bytes), bin])],
          [[guard(:is_integer, k), op(:>=, k, int(0)), op(:<, k, guard(:byte_size, bin))]],
          [wrap.(remote(:binary, :at, [bin, k]))]
        ),
        clause([any()], [], [
          case_(remote(@rt, :fast_get, [c, k]), [
            clause([atom(@slow)], [], slow.(1)),
            clause([x], [], [wrap.(x)])
          ])
        ])
      ])
    end)
  end

  defp arithmetic(op, a, b, st) when op in [:+, :-, :*] do
    {t, st} = fresh(st)

    slow =
      case op do
        :+ -> {Compile, :add, [a, b]}
        :- -> {@rt, :sub, [a, b]}
        :* -> {@rt, :mul, [a, b]}
      end

    # Take the fast path only for a result that isn't a bignum, as
    # `small/1` does in `Glebe.Compile`.
    fastslow(st, slow, fn wrap, slow ->
      if_(
        [guard(:is_integer, a), guard(:is_integer, b)],
        [
          match(t, op(op, a, b)),
          if_(
            [op(:"=<", t, int(@small_max)), op(:>=, t, int(-@small_max))],
            [wrap.(t)],
            slow.(1)
          )
        ],
        slow.(2)
      )
    end)
  end

  defp arithmetic(:%, a, b, st) do
    {r, st} = fresh(st)
    {m, st} = fresh(st)

    # A floored modulo: the result has the sign of the divisor.
    adjust =
      case_(op(:rem, a, b), [
        clause(
          [r],
          [[op(:<, r, int(0)), op(:>, b, int(0))], [op(:>, r, int(0)), op(:<, b, int(0))]],
          [op(:+, r, b)]
        ),
        clause([r], [], [r])
      ])

    fastslow(st, {@rt, :mod, [a, b]}, fn wrap, slow ->
      if_(
        [guard(:is_integer, a), guard(:is_integer, b), op(:"=/=", b, int(0))],
        [match(m, adjust), wrap.(m)],
        slow.(1)
      )
    end)
  end

  defp builtin("Bytes", "len", [a], st) do
    {bin, st} = fresh(st)

    fastslow(st, generic("Bytes", "len", [a]), fn wrap, slow ->
      case_(a, [
        clause([tuple([atom(:bytes), bin])], [], [wrap.(guard(:byte_size, bin))]),
        clause([any()], [], slow.(1))
      ])
    end)
  end

  defp builtin("Int", name, [a, b], st) when name in ["and", "or", "xor"] do
    erl = %{"and" => :band, "or" => :bor, "xor" => :bxor}[name]

    fastslow(st, generic("Int", name, [a, b]), fn wrap, slow ->
      if_([guard(:is_integer, a), guard(:is_integer, b)], [wrap.(op(erl, a, b))], slow.(1))
    end)
  end

  defp builtin("Int", "div", [a, b], st) do
    {q, st} = fresh(st)

    # A floored division: round toward negative infinity.
    adjust =
      case_(op(:div, a, b), [
        clause(
          [q],
          [
            [op(:"=/=", op(:rem, a, b), int(0)), op(:<, a, int(0)), op(:>, b, int(0))],
            [op(:"=/=", op(:rem, a, b), int(0)), op(:>, a, int(0)), op(:<, b, int(0))]
          ],
          [op(:-, q, int(1))]
        ),
        clause([q], [], [q])
      ])

    fastslow(st, generic("Int", "div", [a, b]), fn wrap, slow ->
      if_(
        [guard(:is_integer, a), guard(:is_integer, b), op(:"=/=", b, int(0))],
        [wrap.(adjust)],
        slow.(1)
      )
    end)
  end

  defp builtin("List", "push", [l, v], st),
    do: sentinel(st, remote(@rt, :fast_push, [l, v]), generic("List", "push", [l, v]))

  defp builtin("List", "len", [l], st),
    do: sentinel(st, remote(@rt, :fast_len, [l]), generic("List", "len", [l]))

  defp builtin("Map", "get", [m, k], st),
    do: sentinel(st, remote(@rt, :fast_map_get, [m, k, atom(nil)]), generic("Map", "get", [m, k]))

  defp builtin("Map", "get", [m, k, d], st),
    do: sentinel(st, remote(@rt, :fast_map_get, [m, k, d]), generic("Map", "get", [m, k, d]))

  defp builtin(module, name, vals, st) do
    {m, f, args} = generic(module, name, vals)
    callout(st, m, f, args)
  end

  defp generic(module, name, vals), do: {@rt, :call_builtin, [lit(module), lit(name), list(vals)]}

  # Returns the guard tests that hold when `value` is neither a tuple
  # value nor a function value.
  defp leaf_guard({:var, _, _} = v) do
    [
      {:op, 0, :orelse, {:op, 0, :not, guard(:is_tuple, v)},
       {:op, 0, :andalso, op(:"=/=", remote(:erlang, :element, [int(1), v]), atom(:tup)),
        op(:"=/=", remote(:erlang, :element, [int(1), v]), atom(:fn))}}
    ]
  end

  defp leaf_guard(_literal), do: []
end
