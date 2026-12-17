defmodule Experiments.Check do
  @moduledoc """
  Checks source against one variant's rules without running it.

  The check finds syntax errors, names that aren't defined, calls with the
  wrong number of arguments, forms that belong to another variant, and
  function bodies that don't return what they compute. Each issue has a
  category, so attempts can be compared across variants.
  """

  alias Experiments.{Builtins, Syntax}
  alias Experiments.Syntax.Forms

  @value_kinds [
    :var,
    :lit,
    :binop,
    :unop,
    :index,
    :map,
    :list,
    :tuple,
    :sym,
    :msg,
    :range,
    :brace
  ]

  # `actor_state` and `actor_locals` are set while checking an actor in a
  # variant whose state is written `@x` or `self.x`: the state its body
  # assigns, and the names its body sees that its handlers don't.
  defstruct [
    :variant,
    :context,
    :importable,
    actor_state: nil,
    actor_locals: MapSet.new(),
    issues: [],
    forms: %{}
  ]

  @doc """
  Parses and checks `source` written in `variant`.

  Options:

    * `:context` - `:module` (the default), where only imports and
      definitions may appear at top level, or `:eval`.
    * `:names` - names already in scope, such as capabilities.
    * `:modules` - modules `source` may import: a map from import path to a
      map from function name to arity spec (see `Experiments.Builtins`).

  Returns `%{issues: issues, forms: forms}`. Each issue is a map with
  `:line`, `:category` and `:message`, in source order. `forms` maps each
  group of interchangeable forms to how often `source` uses each form (see
  `Experiments.Syntax.Forms`), plus `:let` and `:message` from the check.
  """
  def run(source, variant, opts \\ []) do
    syntax_forms = Forms.count(source, variant.style)

    case Syntax.parse(source, variant.style) do
      {:error, %{line: line, message: message}} ->
        %{issues: [%{line: line, category: :syntax, message: message}], forms: syntax_forms}

      {:ok, body} ->
        st = %__MODULE__{
          variant: variant,
          context: Keyword.get(opts, :context, :module),
          importable: Keyword.get(opts, :modules, %{})
        }

        {_scopes, st} = body(body, [%{}, base_scope(variant, opts)], st, :top)

        issues = st.issues |> Enum.reverse() |> Enum.sort_by(& &1.line)
        %{issues: issues, forms: Map.merge(syntax_forms, st.forms)}
    end
  end

  defp base_scope(variant, opts) do
    globals = Map.new(Builtins.functions(), fn {name, spec} -> {name, {:global, spec}} end)
    modules = Map.new(Builtins.modules(variant), fn {name, fns} -> {name, {:module, fns}} end)
    names = Map.new(Keyword.get(opts, :names, []), &{&1, :var})
    globals |> Map.merge(modules) |> Map.merge(names)
  end

  ## Statements

  defp body(stmts, scopes, st, where) do
    scopes = if where in [:top, :actor], do: hoist(stmts, scopes), else: scopes
    Enum.reduce(stmts, {scopes, st}, fn s, {scopes, st} -> stmt(s, scopes, st, where) end)
  end

  # Runs `stmts` in a new scope and returns only the state, since names
  # declared inside don't outlive the block.
  defp block(st, stmts, scopes, where \\ :fn) do
    {_scopes, st} = body(stmts, [%{} | scopes], st, where)
    st
  end

  # Functions and actors defined at top level or in an actor can be used
  # before their definition.
  defp hoist(stmts, scopes) do
    Enum.reduce(stmts, scopes, fn
      {:fn_def, _, name, params, _}, scopes -> declare(scopes, [name], {:fn, [length(params)]})
      {:actor, _, name, _, _}, scopes -> declare(scopes, [name], :actor)
      _, scopes -> scopes
    end)
  end

  defp stmt(s, scopes, %{context: :module} = st, :top)
       when elem(s, 0) not in [:let, :assign, :multi_assign, :fn_def, :actor, :import, :comment] do
    st =
      issue(st, elem(s, 1), :top_level_statement, "a module holds only imports and definitions")

    stmt(s, scopes, %{st | context: :eval}, :top)
    |> then(fn {sc, st} -> {sc, %{st | context: :module}} end)
  end

  # An actor's body runs when the actor is spawned, so it may hold any
  # statement except `return`.
  defp stmt({:return, line, _} = s, scopes, st, :actor) do
    st = issue(st, line, :actor_body, "an actor's body can't return")
    stmt(s, scopes, st, :fn)
  end

  defp stmt(s, scopes, st, :actor) when elem(s, 0) not in [:let, :fn_def, :on, :comment],
    do: stmt(s, scopes, st, :fn)

  defp stmt({:let, line, names, e}, scopes, st, where) do
    st = st |> expr(e, scopes) |> form(:let, "let")

    st =
      if where == :top and st.variant.state == :this and not literal?(e),
        do: issue(st, line, :module_constant, "a module's constants must be literals"),
        else: st

    {declare(scopes, names, :var), st}
  end

  defp stmt({:multi_assign, _, names, e}, scopes, st, _where) do
    st = expr(st, e, scopes)
    new = Enum.reject(names, &lookup(scopes, &1))
    st = if new == [], do: st, else: form(st, :let, "bare assignment")
    {declare(scopes, new, :var), st}
  end

  defp stmt({:assign, line, op, target, e}, scopes, st, _where) do
    st = expr(st, e, scopes)

    case target do
      {:ivar, l, name} ->
        {scopes, state_ref(st, l, name, :ivars)}

      {:dot, l, {:var, _, "self"}, name} ->
        {scopes, state_ref(st, l, name, :self)}

      {:dot, l, {:var, _, "this"}, name} ->
        {scopes, state_ref(st, l, name, :this)}

      {:var, _, name} ->
        cond do
          lookup(scopes, name) != nil ->
            {scopes, st}

          st.variant.state == :this and MapSet.member?(st.actor_locals, name) ->
            {scopes, issue(st, line, :handler_scope, "#{name} is a field; write this.#{name}")}

          op == := ->
            {declare(scopes, [name], :var), form(st, :let, "bare assignment")}

          true ->
            {scopes, issue(st, line, :unknown_name, "#{name} is not defined")}
        end

      {:index, _, x, i} ->
        {scopes, st |> expr(x, scopes) |> expr(i, scopes)}

      {:dot, l, _, name} ->
        {scopes, issue(st, l, :field_access, "can't assign to .#{name}: maps use m[\"#{name}\"]")}

      _ ->
        {scopes, issue(st, line, :invalid_target, "can't assign to this expression")}
    end
  end

  defp stmt({:if, _, _, _} = node, scopes, st, _where), do: {scopes, expr(st, node, scopes)}

  defp stmt({:while, _, cond_expr, b}, scopes, st, _where) do
    {scopes, st |> expr(cond_expr, scopes) |> block(b, scopes)}
  end

  defp stmt({:for, _, names, iterable, b}, scopes, st, _where) do
    st = expr(st, iterable, scopes)
    {scopes, block(st, b, declare([%{} | scopes], names, :var))}
  end

  defp stmt({:return, _, nil}, scopes, st, _where), do: {scopes, st}
  defp stmt({:return, _, e}, scopes, st, _where), do: {scopes, expr(st, e, scopes)}
  defp stmt({:raise, _, e}, scopes, st, _where), do: {scopes, expr(st, e, scopes)}
  defp stmt({kind, _}, scopes, st, _where) when kind in [:break, :continue], do: {scopes, st}
  defp stmt({:comment, _, _}, scopes, st, _where), do: {scopes, st}

  defp stmt({:try, _, b, var, handler, finally}, scopes, st, _where) do
    st = block(st, b, scopes)

    st =
      if handler, do: block(st, handler, declare([%{} | scopes], List.wrap(var), :var)), else: st

    st = if finally, do: block(st, finally, scopes), else: st
    {scopes, st}
  end

  defp stmt({:fn_def, line, name, params, b}, scopes, st, _where) do
    scopes = declare(scopes, [name], {:fn, [length(params)]})
    {scopes, function(st, line, "#{name}", params, b, scopes)}
  end

  # With state written `@x` or `self.x`, the body sees the parameters and
  # its own locals, and functions and handlers see neither.
  # With fields declared in the body and written `this.x`, the body holds
  # only field declarations, functions and handlers, and runs no code.
  defp stmt({:actor, line, name, params, b}, scopes, %{variant: %{state: :this}} = st, _where) do
    scopes = declare(scopes, [name], :actor)
    inner = [%{} | scopes] |> declare(["this"], :var) |> then(&hoist(b, &1))

    st =
      if params == [],
        do: st,
        else:
          issue(
            st,
            line,
            :actor_body,
            "an actor takes no parameters; pass setup values to a handler such as initialize"
          )

    fields = for {:assign, _, :=, {:var, _, n}, _} <- b, do: n
    saved = {st.actor_state, st.actor_locals}
    st = %{st | actor_state: MapSet.new(fields), actor_locals: MapSet.new(fields)}

    st =
      Enum.reduce(b, st, fn
        {kind, _, _, _, _} = s, st when kind in [:fn_def, :on] ->
          {_, st} = stmt(s, inner, st, :actor)
          st

        {:comment, _, _}, st ->
          st

        {:assign, l, :=, {:var, _, _}, e}, st ->
          if literal?(e),
            do: st,
            else: issue(st, l, :actor_body, "a field's initial value must be a literal")

        {:let, l, _, _}, st ->
          issue(st, l, :actor_body, "declare a field as name = value, without let")

        s, st ->
          issue(
            st,
            elem(s, 1),
            :actor_body,
            "an actor's body only declares fields, functions and handlers"
          )
      end)

    {state, locals} = saved
    {scopes, %{st | actor_state: state, actor_locals: locals}}
  end

  defp stmt({:actor, _, name, params, b}, scopes, %{variant: %{state: written}} = st, _where)
       when written in [:ivars, :self] do
    scopes = declare(scopes, [name], :actor)
    outer = [%{} | scopes] |> declare(["self"], :var) |> then(&hoist(b, &1))
    inner = declare([%{} | outer], params, :var)

    saved = {st.actor_state, st.actor_locals}
    locals = for {kind, _, names, _} <- b, kind in [:let, :multi_assign], n <- names, do: n
    locals = locals ++ for({:assign, _, :=, {:var, _, n}, _} <- b, do: n)

    st = %{
      st
      | actor_state: assigned_state(b, written),
        actor_locals: MapSet.new(params ++ locals)
    }

    {_inner, st} =
      Enum.reduce(b, {inner, st}, fn s, {sc, st} ->
        if elem(s, 0) in [:fn_def, :on] do
          {_, st} = stmt(s, outer, st, :actor)
          {sc, st}
        else
          stmt(s, sc, st, :actor)
        end
      end)

    {state, locals} = saved
    {scopes, %{st | actor_state: state, actor_locals: locals}}
  end

  defp stmt({:actor, _, name, params, b}, scopes, st, _where) do
    scopes = declare(scopes, [name], :actor)
    inner = [%{} | scopes] |> declare(["self" | params], :var) |> then(&hoist(b, &1))

    # The body's statements run in order, so each sees only the state
    # declared before it. Functions and handlers run later, so they see all
    # of the state, whatever its order.
    state = for {:let, _, names, _} <- b, n <- names, do: n

    {_inner, st} =
      Enum.reduce(b, {inner, st}, fn s, {sc, st} ->
        if elem(s, 0) in [:fn_def, :on] do
          {_, st} = stmt(s, declare(sc, state, :var), st, :actor)
          {sc, st}
        else
          stmt(s, sc, st, :actor)
        end
      end)

    {scopes, st}
  end

  defp stmt({:on, line, name, params, b}, scopes, st, where) do
    st =
      if where == :actor,
        do: st,
        else: issue(st, line, :handler_outside_actor, "handler #{name} is outside an actor")

    {scopes, function(st, line, "handler #{name}", params, b, scopes)}
  end

  defp stmt({:import, line, path, alias_name}, scopes, st, where) do
    st =
      if where == :top, do: st, else: issue(st, line, :import_position, "imports go at top level")

    case Map.fetch(st.importable, path) do
      {:ok, exports} ->
        {declare(scopes, [alias_name || default_alias(path)], {:module, exports}), st}

      :error ->
        {scopes, issue(st, line, :unknown_import, "no module \"#{path}\"")}
    end
  end

  defp stmt(e, scopes, st, _where), do: {scopes, expr(st, e, scopes)}

  @doc """
  Returns what a module whose top level is `body` exports: a map from name
  to an arity spec for each function, `:actor` for each actor definition,
  and `:const` for each constant.
  """
  def exports(body) do
    for stmt <- body, reduce: %{} do
      acc ->
        case stmt do
          {:fn_def, _, name, params, _} ->
            Map.put(acc, name, [length(params)])

          {:actor, _, name, _, _} ->
            Map.put(acc, name, :actor)

          {kind, _, names, _} when kind in [:let, :multi_assign] ->
            Enum.reduce(names, acc, &Map.put(&2, &1, :const))

          {:assign, _, :=, {:var, _, name}, _} ->
            Map.put(acc, name, :const)

          _ ->
            acc
        end
    end
  end

  # Returns the names of the state an actor's body `b` assigns, written
  # `@x` (`:ivars`) or `self.x` (`:self`). Assignments inside functions,
  # handlers and lambdas don't count, since they don't run at spawn.
  defp assigned_state(b, written) do
    b |> collect_state(written) |> MapSet.new()
  end

  defp collect_state(list, written) when is_list(list),
    do: Enum.flat_map(list, &collect_state(&1, written))

  defp collect_state({kind, _, _, _, _}, _written) when kind in [:fn_def, :on], do: []
  defp collect_state({:fn, _, _, _}, _written), do: []
  defp collect_state({:assign, _, _, {:ivar, _, n}, _}, :ivars), do: [n]
  defp collect_state({:assign, _, _, {:dot, _, {:var, _, "self"}, n}, _}, :self), do: [n]

  defp collect_state(tuple, written) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> collect_state(written)

  defp collect_state(_other, _written), do: []

  # Checks a use of actor state written `@name` (`written` is `:ivars`) or
  # `self.name` (`:self`).
  defp state_ref(st, line, name, written) do
    shown =
      case written do
        :ivars -> "@#{name}"
        :self -> "self.#{name}"
        :this -> "this.#{name}"
      end

    cond do
      st.variant.state != written ->
        issue(st, line, :state_syntax, "#{shown}: " <> state_hint(st.variant, name))

      st.actor_state == nil ->
        issue(st, line, :state_outside_actor, "#{shown} is only valid inside an actor")

      MapSet.member?(st.actor_state, name) ->
        st

      true ->
        what = if written == :this, do: "declared", else: "assigned"
        issue(st, line, :unknown_state, "#{shown} is never #{what} in the actor's body")
    end
  end

  defp state_hint(%{state: :let}, _name),
    do: "actor state is declared with let in the actor's body"

  defp state_hint(%{state: :ivars}, name), do: "actor state is written @#{name}"
  defp state_hint(%{state: :self}, name), do: "actor state is written self.#{name}"
  defp state_hint(%{state: :this}, name), do: "actor state is written this.#{name}"

  # Returns whether `e` is a literal: a constant, or a list, tuple or map of
  # literals.
  defp literal?({kind, _, _}) when kind in [:lit, :sym], do: true
  defp literal?({:unop, _, :-, {:lit, _, n}}) when is_number(n), do: true
  defp literal?({kind, _, items}) when kind in [:list, :tuple], do: Enum.all?(items, &literal?/1)

  defp literal?({:map, _, pairs}),
    do: Enum.all?(pairs, fn {k, v} -> literal?(k) and literal?(v) end)

  defp literal?(_e), do: false

  # Returns the name `import "path"` binds: the last segment in CamelCase,
  # so "mail/task_list" binds TaskList.
  defp default_alias(path) do
    path |> String.split("/") |> List.last() |> Macro.camelize()
  end

  defp function(st, line, what, params, b, scopes) do
    st = block(st, b, declare([%{} | scopes], params, :var))
    if st.variant.style == :braces, do: return_check(st, line, what, b), else: st
  end

  # In the braces style a body returns only through `return`. Report bodies
  # that return a value on some paths and fall off the end on others, and
  # bodies that end in a bare value, which a model used to implicit returns
  # writes expecting it to be returned.
  defp return_check(st, line, what, b) do
    b = code(b)

    cond do
      returns_value?(b) and falls_through?(b) ->
        issue(st, line, :missing_return, "some paths through #{what} end without `return`")

      not returns_value?(b) and b != [] and elem(List.last(b), 0) in @value_kinds ->
        issue(
          st,
          line,
          :implicit_return,
          "#{what} ends in a value it doesn't return; this style needs `return`"
        )

      true ->
        st
    end
  end

  defp code(stmts), do: Enum.reject(stmts, &match?({:comment, _, _}, &1))

  defp returns_value?(stmts) when is_list(stmts), do: Enum.any?(stmts, &returns_value?/1)
  defp returns_value?({:return, _, e}), do: e != nil

  defp returns_value?({:if, _, clauses, else_body}),
    do: Enum.any?(clauses, fn {_, b} -> returns_value?(b) end) or returns_value?(else_body || [])

  defp returns_value?({:while, _, _, b}), do: returns_value?(b)
  defp returns_value?({:for, _, _, _, b}), do: returns_value?(b)

  defp returns_value?({:try, _, b, _, h, f}),
    do: Enum.any?([b, h || [], f || []], &returns_value?/1)

  defp returns_value?(_), do: false

  defp falls_through?(stmts) do
    case List.last(code(stmts)) do
      nil ->
        true

      {kind, _, _} when kind in [:return, :raise] ->
        false

      {:if, _, clauses, else_body} when else_body != nil ->
        Enum.any?(clauses, fn {_, b} -> falls_through?(b) end) or falls_through?(else_body)

      {:while, _, {:lit, _, true}, _} ->
        false

      {:try, _, b, _, h, _} ->
        falls_through?(b) or (h != nil and falls_through?(h))

      _ ->
        true
    end
  end

  ## Expressions

  defp expr(st, {:lit, line, v}, _scopes) when is_binary(v) do
    if String.contains?(v, ["\#{", "${"]),
      do: issue(st, line, :string_interpolation, "strings have no interpolation"),
      else: st
  end

  defp expr(st, {kind, _, _}, _scopes) when kind in [:lit, :sym], do: st

  defp expr(st, {:var, line, name}, scopes) do
    cond do
      lookup(scopes, name) != nil ->
        st

      MapSet.member?(st.actor_locals, name) and st.variant.state == :this ->
        issue(st, line, :handler_scope, "#{name} is a field; write this.#{name}")

      MapSet.member?(st.actor_locals, name) ->
        shown = if st.variant.state == :ivars, do: "@#{name}", else: "self.#{name}"

        issue(
          st,
          line,
          :handler_scope,
          "#{name} belongs to the actor's body; to use it here, keep it as #{shown}"
        )

      true ->
        issue(st, line, :unknown_name, "#{name} is not defined")
    end
  end

  defp expr(st, {:ivar, line, name}, _scopes), do: state_ref(st, line, name, :ivars)

  defp expr(st, {:dot, line, {:var, _, "self"}, name}, _scopes),
    do: state_ref(st, line, name, :self)

  defp expr(st, {:dot, line, {:var, _, "this"}, name}, _scopes),
    do: state_ref(st, line, name, :this)

  defp expr(st, {:tuple, line, items}, scopes) do
    st = exprs(st, items, scopes)

    if st.variant.tuples == :braces,
      do: issue(st, line, :tuple_literal, "tuples are written {a, b} in this variant"),
      else: st
  end

  defp expr(st, {:list, _, items}, scopes), do: exprs(st, items, scopes)

  defp expr(st, {:map, line, entries}, scopes) do
    st = Enum.reduce(entries, st, fn {k, v}, st -> st |> expr(k, scopes) |> expr(v, scopes) end)

    if st.variant.style == :do_end and st.variant.tuples == :parens,
      do: issue(st, line, :map_literal, "maps are written {k: v} in this variant, not %{...}"),
      else: st
  end

  defp expr(st, {:brace, line, items}, scopes) do
    {pairs, plain} = Enum.split_with(items, &pair?/1)

    st =
      Enum.reduce(items, st, fn
        {k, v}, st when is_tuple(k) -> st |> expr(k, scopes) |> expr(v, scopes)
        e, st -> expr(st, e, scopes)
      end)

    cond do
      st.variant.tuples == :braces and pairs != [] ->
        issue(st, line, :map_literal, "maps are written %{k => v} in this variant")

      st.variant.tuples == :parens and plain != [] ->
        issue(
          st,
          line,
          :tuple_literal,
          "tuples are written (a, b) in this variant; { } holds maps"
        )

      true ->
        st
    end
  end

  defp expr(st, {:range, _, from, to, _}, scopes),
    do: st |> expr(from, scopes) |> expr(to, scopes)

  defp expr(st, {:binop, _, _, l, r}, scopes), do: st |> expr(l, scopes) |> expr(r, scopes)
  defp expr(st, {:unop, _, _, e}, scopes), do: expr(st, e, scopes)
  defp expr(st, {:index, _, x, i}, scopes), do: st |> expr(x, scopes) |> expr(i, scopes)

  defp expr(st, {:dot, line, {:var, _, m} = recv, name}, scopes) do
    case lookup(scopes, m) do
      {:module, exports} ->
        case Map.fetch(exports, name) do
          {:ok, kind} when kind in [:actor, :const] ->
            st

          {:ok, _spec} ->
            issue(st, line, :field_access, "#{m}.#{name} is a function; call it with (...)")

          :error ->
            issue(st, line, :unknown_function, "#{m} has no #{name}")
        end

      _ ->
        st = expr(st, recv, scopes)

        issue(
          st,
          line,
          :field_access,
          "#{m}.#{name} needs parentheses to call; maps use m[\"#{name}\"]"
        )
    end
  end

  defp expr(st, {:dot, line, recv, name}, scopes) do
    st = expr(st, recv, scopes)
    issue(st, line, :field_access, "x.#{name} needs parentheses to call; maps use m[\"#{name}\"]")
  end

  defp expr(st, {:msg, line, name, args}, scopes) do
    st = st |> exprs(args, scopes) |> form(:message, "shorthand")

    if st.variant.messages == :tuples,
      do: issue(st, line, :message_shorthand, "write (:#{name}, ...) instead of :#{name}(...)"),
      else: st
  end

  defp expr(st, {:fn, _line, params, {:arrow, e}}, scopes) do
    expr(st, e, declare([%{} | scopes], params, :var))
  end

  defp expr(st, {:fn, line, params, b}, scopes),
    do: function(st, line, "this function", params, b, scopes)

  defp expr(st, {:if, _, clauses, else_body}, scopes) do
    st =
      Enum.reduce(clauses, st, fn {c, b}, st -> st |> expr(c, scopes) |> block(b, scopes) end)

    if else_body, do: block(st, else_body, scopes), else: st
  end

  defp expr(st, {:call, line, {:var, _, name}, args}, scopes) do
    st = exprs(st, args, scopes)

    case lookup(scopes, name) do
      {:fn, spec} ->
        arity(st, line, name, spec, length(args))

      {:global, spec} ->
        st
        |> arity(line, name, spec, length(args))
        |> message_arg(name, args)
        |> spawn_args(line, name, args)

      :var ->
        st

      :actor ->
        issue(
          st,
          line,
          :call_actor,
          "#{name} is an actor definition; start one with spawn(#{name}, ...)"
        )

      {:module, _} ->
        issue(st, line, :call_module, "#{name} is a module, not a function")

      nil ->
        issue(
          st,
          line,
          :unknown_function,
          "#{name} is not defined" <> function_hint(st.variant, name)
        )
    end
  end

  defp expr(st, {:call, _, callee, args}, scopes),
    do: st |> expr(callee, scopes) |> exprs(args, scopes)

  defp expr(st, {:dot_call, line, recv, name, args}, scopes) do
    st = exprs(st, args, scopes)

    cond do
      module?(recv, scopes) ->
        {:var, _, m} = recv
        {:module, fns} = lookup(scopes, m)

        case Map.fetch(fns, name) do
          {:ok, :actor} ->
            issue(
              st,
              line,
              :call_actor,
              "#{m}.#{name} is an actor definition; start one with spawn(#{m}.#{name}, ...)"
            )

          {:ok, :const} ->
            st

          {:ok, spec} ->
            arity(st, line, "#{m}.#{name}", spec, length(args))

          :error ->
            issue(st, line, :unknown_function, "#{m} has no function #{name}")
        end

      unknown_module?(recv, scopes) ->
        {:var, _, m} = recv
        issue(st, line, :unknown_module, "#{m} is not defined" <> module_hint(st.variant, name))

      st.variant.calls == :methods ->
        st = expr(st, recv, scopes)

        case Map.fetch(Builtins.methods(st.variant), name) do
          {:ok, arities} ->
            arity(st, line, ".#{name}", arities, length(args))

          :error ->
            hint =
              if Map.has_key?(Builtins.functions(), name),
                do: "; it's a function: #{name}(...)",
                else: ""

            issue(st, line, :unknown_method, "no method #{name}" <> hint)
        end

      true ->
        st = expr(st, recv, scopes)

        hint =
          case Builtins.types_with(name) do
            [] -> ""
            types -> "; use " <> Enum.map_join(types, " or ", &"#{&1}.#{name}(x, ...)")
          end

        issue(st, line, :method_call, "this variant has no methods: .#{name}(...)" <> hint)
    end
  end

  defp exprs(st, items, scopes), do: Enum.reduce(items, st, &expr(&2, &1, scopes))

  defp pair?({k, _}) when is_tuple(k), do: true
  defp pair?(_), do: false

  defp module?({:var, _, name}, scopes), do: match?({:module, _}, lookup(scopes, name))
  defp module?(_, _), do: false

  defp unknown_module?({:var, _, <<first, _::binary>> = name}, scopes),
    do: first in ?A..?Z and lookup(scopes, name) == nil

  defp unknown_module?(_, _), do: false

  defp function_hint(%{calls: :methods} = variant, name) do
    if Map.has_key?(Builtins.methods(variant), name),
      do: "; it's a method: x.#{name}(...)",
      else: ""
  end

  defp function_hint(%{calls: :functions}, name) do
    case Builtins.types_with(name) do
      [] -> ""
      types -> "; use " <> Enum.map_join(types, " or ", &"#{&1}.#{name}(...)")
    end
  end

  defp module_hint(%{calls: :methods} = variant, name) do
    if Map.has_key?(Builtins.methods(variant), name),
      do: "; it's a method: x.#{name}(...)",
      else: ""
  end

  defp module_hint(_variant, _name), do: ""

  defp arity(st, line, name, spec, count) do
    if Builtins.arity_ok?(spec, count),
      do: st,
      else: issue(st, line, :arity, "#{name} takes #{describe_arity(spec)}, not #{count}")
  end

  defp describe_arity({:min, n}), do: "at least #{n} arguments"
  defp describe_arity([n]), do: "#{n} arguments"
  defp describe_arity(ns), do: Enum.join(ns, " or ") <> " arguments"

  # Checks the message passed to call or send.
  defp message_arg(st, name, [_ref, msg | _]) when name in ["call", "send"] do
    case msg do
      {:sym, line, n} ->
        issue(
          st,
          line,
          :bare_symbol_message,
          "a bare symbol isn't a message; write #{nullary(st.variant, n)}"
        )

      {kind, _, [{:sym, _, _} | _]} when kind in [:tuple, :brace] ->
        form(st, :message, "tuple")

      {kind, line, _} when kind in [:tuple, :brace, :list, :map] ->
        issue(st, line, :message_form, "a message is a tuple whose first element is a symbol")

      {:lit, line, s} when is_binary(s) ->
        issue(st, line, :message_form, "a string isn't a message; write (:#{s},)")

      _ ->
        st
    end
  end

  defp message_arg(st, _name, _args), do: st

  defp spawn_args(%{variant: %{state: :this}} = st, line, "spawn", [_def, _ | _]),
    do:
      issue(
        st,
        line,
        :spawn_args,
        "spawn takes only the definition; pass setup values to a handler such as initialize"
      )

  defp spawn_args(st, _line, _name, _args), do: st

  defp nullary(%{tuples: :braces}, n), do: "{:#{n}}"
  defp nullary(%{messages: :shorthand}, n), do: ":#{n}() or (:#{n},)"
  defp nullary(_variant, n), do: "(:#{n},)"

  ## Scopes and results

  defp lookup(scopes, name), do: Enum.find_value(scopes, &Map.get(&1, name))

  defp declare([top | rest], names, info),
    do: [Map.merge(top, Map.new(names, &{&1, info})) | rest]

  defp issue(st, line, category, message),
    do: %{st | issues: [%{line: line, category: category, message: message} | st.issues]}

  defp form(st, group, name) do
    forms = Map.update(st.forms, group, %{name => 1}, &Map.update(&1, name, 1, fn n -> n + 1 end))
    %{st | forms: forms}
  end
end
