defmodule Glebe.Check do
  @moduledoc """
  Checks a set of modules and resolves every name in them.

  The checker reports what the language rules out before code runs, and
  rewrites each function body so later passes never look a name up. It
  changes these nodes of the tree `Glebe.Syntax` describes:

      {:var, pos, name}               becomes one of, in this order
        {:local, pos, id}               a local variable or parameter
        {:field, pos, name, index}      a field of the current actor
        {:helper, pos, name}            a helper of the current actor
        {:const, pos, module, name}     a module's constant
        {:fn_ref, pos, module, name}    a module's function
        {:def_ref, pos, module, name}   a module's actor definition
        {:builtin, pos, nil, name}      a global function such as `spawn`
      {:qualified, pos, alias, name}  becomes a :const, :fn_ref or :def_ref
                                      node, or
        {:builtin, pos, module, name}   a built-in module's function
      {:field, pos, name}             becomes {:field, pos, name, index}, or
                                      {:helper, pos, name} when `name` is a
                                      helper of the current actor
      {:let, pos, names, expr}        becomes {:let, pos, ids, expr}
      {:for, pos, names, iter, body}  becomes {:for, pos, ids, iter, body}
      {:try, ...}                     holds the catch variable's id, or nil
      {:fn, pos, params, body}        becomes {:fn, pos, ids, body, captures},
                                      where captures are the sorted ids of
                                      outer locals the lambda uses

  `module` in these nodes is a module's path, not the alias it was
  imported under. Local ids are described in `Glebe.Check.Function`.
  """

  alias Glebe.{Builtins, Heap, Library, Ops, Syntax, Version}
  alias Glebe.Check.{Actor, Function, Module}

  # Names of constant expressions in error messages.
  @constant "a constant's value"
  @field "a field's initial value"

  @doc """
  Parses and checks `sources`, a map from each module's path to its
  source text. Every import must name a module in the map or in the
  standard library (`Glebe.Library`), whose imported modules are checked
  and returned too. No path in `sources` may be one that `Glebe.Docs`
  documents, such as a library module's or one a native actor declares.

  Returns `{:ok, modules}`, a map from path to `Glebe.Check.Module`, or
  `{:error, errors}`, where each error is a map with `:module`, `:line`,
  `:column` and `:message`, sorted by module and position.
  """
  def run(sources) when is_map(sources) do
    case reserved(Map.keys(sources)) do
      [] -> parse(sources)
      errors -> {:error, errors}
    end
  end

  @doc false
  # Returns an error for each of `paths` that `Glebe.Docs` documents,
  # sorted as `run/1` sorts them.
  def reserved(paths), do: paths |> Glebe.Docs.taken() |> sort()

  defp parse(sources) do
    sources
    |> Map.new(fn {path, source} -> {path, Syntax.parse_documented(source)} end)
    |> run_parsed()
  end

  @doc false
  # Checks modules already parsed: a map from path to what
  # `Glebe.Syntax.parse_documented/1` returned. Returns what `run/1`
  # returns. `Glebe.Eval` uses it to check a body it builds.
  def run_parsed(parsed) do
    parsed = with_library(parsed)

    syntax_errors =
      for {path, {:error, e}} <- parsed, do: Map.put(e, :module, path)

    if syntax_errors != [] do
      {:error, sort(syntax_errors)}
    else
      bodies = Map.new(parsed, fn {path, {:ok, body, _}} -> {path, body} end)
      docs = Map.new(parsed, fn {path, {:ok, _, docs}} -> {path, docs} end)
      check(bodies, docs)
    end
  end

  # Adds the standard library modules that `parsed` imports, and the ones
  # they import.
  defp with_library(parsed) do
    missing =
      for {_path, {:ok, body, _docs}} <- parsed,
          {:import, _, target, _} <- body,
          not Map.has_key?(parsed, target),
          Map.has_key?(Library.sources(), target),
          uniq: true,
          do: target

    if missing == [] do
      parsed
    else
      missing
      |> Map.new(&{&1, Syntax.parse_documented(Library.sources()[&1])})
      |> Map.merge(parsed)
      |> with_library()
    end
  end

  defp check(bodies, docs) do
    {tops, errors} =
      Enum.map_reduce(bodies, [], fn {path, body}, errors ->
        {top, errors} = collect(path, body, docs[path], Map.keys(bodies), errors)
        {{path, top}, errors}
      end)

    tops = Map.new(tops)
    {order, errors} = import_order(tops, errors)

    # Check each module after the ones it imports, so their constants are
    # computed by the time this one uses them.
    {modules, _exprs, errors} =
      Enum.reduce(order, {%{}, %{}, errors}, fn path, {modules, exprs, errors} ->
        {module, exprs, errors} = check_module(tops[path], tops, exprs, errors)
        {Map.put(modules, path, module), exprs, errors}
      end)

    if errors == [] do
      {:ok, hash_all(modules, bodies, docs, tops, order)}
    else
      {:error, sort(errors)}
    end
  end

  defp sort(errors), do: Enum.sort_by(errors, &{&1.module, &1.line, &1.column, &1.message})

  defp error(errors, module, {line, column}, message),
    do: [%{module: module, line: line, column: column, message: message} | errors]

  # ---------------------------------------------------------------------
  # Top level

  # Collects a module's top-level definitions. Each name maps to
  # `{kind, pos, data}`, where kind is :const, :fn, :actor or :module.
  defp collect(path, body, docs, paths, errors) do
    top = %{path: path, names: %{}, imports: %{}, statements: body, docs: docs}

    Enum.reduce(body, {top, errors}, fn stmt, {top, errors} ->
      case stmt do
        {:import, pos, target, alias} ->
          alias = alias || default_alias(target)

          errors =
            cond do
              target == path ->
                error(errors, path, pos, "a module can't import itself")

              target not in paths ->
                error(errors, path, pos, ~s(no module "#{target}" to import))

              not capitalized?(alias) ->
                error(errors, path, pos, "a module's name must be capitalized: #{alias}")

              Builtins.module?(alias) ->
                error(
                  errors,
                  path,
                  pos,
                  "#{alias} is a built-in module; import it under another name with `as`"
                )

              true ->
                errors
            end

          top = put_in(top.imports[alias], {pos, target})
          define(top, errors, alias, {:module, pos, target})

        {:let, pos, [name], expr} ->
          define(top, errors, name, {:const, pos, expr})

        {:let, pos, _names, _expr} ->
          {top, error(errors, path, pos, "a constant declares one name")}

        {:fn_def, pos, name, params, _body} ->
          define(top, errors, name, {:fn, pos, length(params)})

        {:actor, pos, name, members} ->
          define(top, errors, name, {:actor, pos, members})

        other ->
          {top,
           error(
             errors,
             path,
             elem(other, 1),
             "a module holds only imports, constants, functions and actor definitions"
           )}
      end
    end)
  end

  defp define(top, errors, name, {_kind, pos, _} = entry) do
    if Map.has_key?(top.names, name) do
      {top, error(errors, top.path, pos, "#{name} is already defined in this module")}
    else
      {put_in(top.names[name], entry), errors}
    end
  end

  defp default_alias(path), do: path |> String.split("/") |> List.last() |> String.capitalize()

  defp capitalized?(<<c, _::binary>>), do: c in ?A..?Z
  defp capitalized?(_), do: false

  # Returns the module paths with each module after the ones it imports,
  # and an error for each import that closes a cycle.
  defp import_order(tops, errors) do
    # A self-import is already reported, so leave it out of the graph.
    deps =
      Map.new(tops, fn {path, top} ->
        {path, for({_, {_, t}} <- top.imports, t != path, do: t)}
      end)

    {order, _done, errors} =
      Enum.reduce(Enum.sort(Map.keys(tops)), {[], MapSet.new(), errors}, fn path, acc ->
        visit(path, [], deps, tops, acc)
      end)

    {Enum.reverse(order), errors}
  end

  defp visit(path, stack, deps, tops, {order, done, errors} = acc) do
    cond do
      path in done or not Map.has_key?(tops, path) ->
        acc

      path in stack ->
        [importer | _] = stack

        {pos, _} =
          Enum.find_value(tops[importer].imports, fn {_, {pos, t}} -> t == path && {pos, t} end)

        cycle = Enum.reverse([path | stack]) |> Enum.drop_while(&(&1 != path))

        {order, done,
         error(errors, importer, pos, "imports form a cycle: #{Enum.join(cycle, " -> ")}")}

      true ->
        {order, done, errors} =
          Enum.reduce(deps[path], acc, &visit(&1, [path | stack], deps, tops, &2))

        if path in done,
          do: {order, done, errors},
          else: {[path | order], MapSet.put(done, path), errors}
    end
  end

  defp hash_all(modules, bodies, docs, tops, order) do
    Enum.reduce(order, modules, fn path, modules ->
      imported = for {_, {_, t}} <- tops[path].imports, do: {t, modules[t].hash}
      put_in(modules[path].hash, Version.hash(bodies[path], imported, docs[path]))
    end)
  end

  # ---------------------------------------------------------------------
  # Modules and definitions

  # `exprs` maps `{path, name}` to the computed expression of each constant
  # checked so far.
  defp check_module(top, tops, exprs, errors) do
    path = top.path

    module = %Module{
      name: path,
      imports: Map.new(top.imports, fn {alias, {_, target}} -> {alias, target} end)
    }

    ctx = %{top: top, tops: tops, actor: nil, migration?: false, initializer: nil}

    # Resolve every constant before computing any, since a constant may
    # name one defined after it.
    {constants, errors} =
      Enum.map_reduce(
        for({:let, pos, [name], expr} <- top.statements, do: {name, pos, expr}),
        errors,
        fn {name, pos, expr}, errors ->
          {constant, resolved?, errors} = resolve_value(name, pos, expr, @constant, ctx, errors)
          {{constant, resolved?}, errors}
        end
      )

    {order, errors} = constant_order(Enum.map(constants, &elem(&1, 0)), path, errors)

    by_name =
      Map.new(constants, fn {constant, resolved?} -> {constant.name, {constant, resolved?}} end)

    {computed, exprs, errors} =
      Enum.reduce(order, {%{}, exprs, errors}, fn name, {computed, exprs, errors} ->
        {constant, resolved?} = by_name[name]
        env = %{path: path, exprs: exprs}
        {constant, errors} = compute_value(constant, resolved?, @constant, env, errors)

        # Keep the expression even when computing it failed: it then still
        # holds an operator or a node that isn't a constant expression, so
        # a constant that uses it gets no value and no second error.
        %Function{body: [{:return, _, expr}]} = constant
        exprs = Map.put(exprs, {path, name}, expr)
        {Map.put(computed, name, constant), exprs, errors}
      end)

    module = %{module | constants: Enum.map(constants, fn {c, _} -> computed[c.name] end)}
    ctx = Map.put(ctx, :env, %{path: path, exprs: exprs})

    {module, errors} =
      Enum.reduce(top.statements, {module, errors}, fn stmt, {module, errors} ->
        module_member(stmt, module, ctx, errors)
      end)

    {module, exprs, errors}
  end

  defp module_member(stmt, module, ctx, errors) do
    case stmt do
      {:fn_def, pos, name, params, body} ->
        {fun, errors} = function(name, pos, params, body, ctx, errors)
        fun = %{fun | doc: ctx.top.docs[{:fn, name}]}
        {%{module | functions: module.functions ++ [fun]}, errors}

      {:actor, pos, name, members} ->
        {actor, errors} = actor(name, pos, members, ctx, errors)
        {%{module | actors: module.actors ++ [actor]}, errors}

      _ ->
        {module, errors}
    end
  end

  # Returns the module's constant names with each after the constants it
  # names, and an error for each cycle. Names inside a lambda don't count,
  # since the lambda reads them only when it is called.
  defp constant_order(constants, path, errors) do
    refs =
      Map.new(constants, fn %Function{name: name, body: [{:return, _, expr}]} ->
        {name, constant_refs(expr, path)}
      end)

    pos = Map.new(constants, &{&1.name, &1.pos})

    {order, _done, errors} =
      Enum.reduce(constants, {[], MapSet.new(), errors}, fn constant, acc ->
        visit_constant(constant.name, [], refs, pos, path, acc)
      end)

    {Enum.reverse(order), errors}
  end

  defp visit_constant(name, stack, refs, pos, path, {order, done, errors} = acc) do
    cond do
      name in done or not Map.has_key?(refs, name) ->
        acc

      name in stack ->
        cycle = Enum.reverse([name | stack]) |> Enum.drop_while(&(&1 != name))
        message = "constants refer to each other in a cycle: #{Enum.join(cycle, " -> ")}"
        {order, done, error(errors, path, pos[hd(stack)], message)}

      true ->
        {order, done, errors} =
          Enum.reduce(refs[name], acc, &visit_constant(&1, [name | stack], refs, pos, path, &2))

        if name in done,
          do: {order, done, errors},
          else: {[name | order], MapSet.put(done, name), errors}
    end
  end

  defp constant_refs({:const, _, path, name}, path), do: [name]

  defp constant_refs({kind, _, items}, path) when kind in [:tuple, :list],
    do: Enum.flat_map(items, &constant_refs(&1, path))

  defp constant_refs({:map, _, pairs}, path),
    do: Enum.flat_map(pairs, fn {k, v} -> constant_refs(k, path) ++ constant_refs(v, path) end)

  defp constant_refs({:range, _, from, to, _}, path),
    do: constant_refs(from, path) ++ constant_refs(to, path)

  defp constant_refs({:unop, _, _, operand}, path), do: constant_refs(operand, path)

  defp constant_refs({:binop, _, _, left, right}, path),
    do: constant_refs(left, path) ++ constant_refs(right, path)

  defp constant_refs(_, _path), do: []

  defp actor(name, pos, members, ctx, errors) do
    path = ctx.top.path

    {fields, {_seen, errors}} =
      Enum.map_reduce(members.fields, {MapSet.new(), errors}, fn
        {:field, pos, field, expr}, {seen, errors} ->
          errors =
            if field in seen,
              do: error(errors, path, pos, "field #{field} is declared twice"),
              else: errors

          {value, resolved?, errors} = resolve_value(field, pos, expr, @field, ctx, errors)
          {value, errors} = compute_value(value, resolved?, @field, ctx.env, errors)
          {value, {MapSet.put(seen, field), errors}}
      end)

    {version, errors} =
      case members.versions do
        [] ->
          {1, errors}

        [{:version, _, n}] when n >= 1 ->
          {n, errors}

        [{:version, pos, _}] ->
          {1, error(errors, path, pos, "a schema version must be 1 or more")}

        [_, {:version, pos, _} | _] ->
          {1, error(errors, path, pos, "an actor declares one schema version")}
      end

    errors = unique(members.functions, "helper", path, errors)
    errors = unique(members.handlers, "handler", path, errors)

    # A bare name reaches both fields and helpers, so one name can't be
    # both.
    field_names = MapSet.new(fields, & &1.name)

    errors =
      Enum.reduce(members.functions, errors, fn {:fn_def, pos, n, _, _}, errors ->
        if MapSet.member?(field_names, n),
          do: error(errors, path, pos, "#{n} is both a field and a helper of this actor"),
          else: errors
      end)

    actor_ctx = %{
      fields: fields |> Enum.with_index() |> Map.new(fn {field, i} -> {field.name, i} end),
      helpers:
        Map.new(members.functions, fn {:fn_def, _, n, params, _} -> {n, length(params)} end)
    }

    ctx = %{ctx | actor: actor_ctx}

    {helpers, errors} =
      Enum.map_reduce(members.functions, errors, fn {:fn_def, pos, n, params, body}, errors ->
        function(n, pos, params, body, ctx, errors)
      end)

    {handlers, errors} =
      Enum.map_reduce(members.handlers, errors, fn {:on, pos, n, params, body}, errors ->
        function(n, pos, params, body, ctx, errors)
      end)

    {migrations, {_seen, errors}} =
      Enum.map_reduce(members.migrations, {MapSet.new(), errors}, fn
        {:migrate, pos, from, params, body}, {seen, errors} ->
          errors =
            cond do
              members.versions == [] ->
                error(errors, path, pos, "an actor with a migration declares its schema version")

              from < 1 or from >= version ->
                error(
                  errors,
                  path,
                  pos,
                  "a migration starts from a version between 1 and #{version - 1}"
                )

              from in seen ->
                error(errors, path, pos, "two migrations start from version #{from}")

              true ->
                errors
            end

          {fun, errors} = function(from, pos, params, body, %{ctx | migration?: true}, errors)
          {fun, {MapSet.put(seen, from), errors}}
      end)

    docs = ctx.top.docs
    helpers = Enum.map(helpers, &%{&1 | doc: docs[{:helper, name, &1.name}]})
    handlers = Enum.map(handlers, &%{&1 | doc: docs[{:handler, name, &1.name}]})

    {%Actor{
       name: name,
       pos: pos,
       doc: docs[{:actor, name}],
       version: version,
       fields: fields,
       migrations: migrations,
       helpers: helpers,
       handlers: handlers
     }, errors}
  end

  defp unique(defs, what, path, errors) do
    {_, errors} =
      Enum.reduce(defs, {MapSet.new(), errors}, fn def, {seen, errors} ->
        name = elem(def, 2)

        if name in seen,
          do: {seen, error(errors, path, elem(def, 1), "#{what} #{name} is defined twice")},
          else: {MapSet.put(seen, name), errors}
      end)

    errors
  end

  # ---------------------------------------------------------------------
  # Constant expressions
  #
  # A constant's value and a field's initial value are constant
  # expressions, which the checker computes so that importing a module or
  # spawning an actor runs no code. One may hold literals, operators, names
  # of constants, functions and definitions, lambdas, and tuples, lists,
  # maps and ranges of these. Operators are computed here and replaced by
  # their results; the rest is kept as it is written. A constant may not
  # hold a list or map, since every reader shares its name and code could
  # change one; a field's initial value may, since each actor gets its own.

  # Resolves the names in a constant expression, and returns it as a
  # function of no parameters that returns the value, with whether it
  # resolved without errors. `what` names the expression in messages.
  defp resolve_value(name, pos, expr, what, ctx, errors) do
    st = new_state(%{ctx | initializer: what}, errors)
    {expr, st} = expr(expr, st)

    value = %Function{
      name: name,
      pos: pos,
      body: [{:return, pos, expr}],
      locals: st.locals,
      boxed: st.boxed
    }

    {value, st.errors == errors, st.errors}
  end

  # Checks that a resolved constant expression holds only what one may,
  # and computes its operators. An expression whose names didn't resolve
  # already has an error, so it gets no more.
  defp compute_value(value, false, _what, _env, errors), do: {value, errors}

  defp compute_value(%Function{body: [{:return, pos, expr}]} = value, true, what, env, errors) do
    path = env.path

    case not_constant(expr) || if(what == @constant, do: mutable(expr)) do
      {:mutable, at} ->
        message =
          "a constant can't hold a list or a map, which code could change; use a tuple, " <>
            "and copy it with List.from or Map.from_items where code needs a list or map"

        {value, error(errors, path, at, message)}

      nil ->
        case build(expr, env) do
          {:ok, expr} ->
            {%{value | body: [{:return, pos, expr}]}, errors}

          {:error, at, message} ->
            {value, error(errors, path, at, "#{what} #{message}")}
        end

      at ->
        message =
          "#{what} must be a constant expression: literals, operators, names of " <>
            "constants, functions and definitions, lambdas, and collections of these"

        {value, error(errors, path, at, message)}
    end
  end

  # Computes a constant expression's operators, then builds its value once,
  # so anything that would raise when the value is built at run time, such
  # as a list used as a map key, is an error now.
  # The lists and maps built here live only during the call, so erase them
  # after it.
  defp build(expr, env) do
    Heap.scratch(fn ->
      with {:ok, expr} <- compute(expr, env) do
        value_of(expr, env)
        {:ok, expr}
      end
    end)
  catch
    {:glebe_error, kind, message} -> {:error, elem(expr, 1), "raises `#{kind}`: #{message}"}
  end

  # Returns the position of the first node a constant expression can't
  # hold, or nil. A lambda's body runs only when it is called, so it is not
  # searched.
  defp not_constant({kind, _, _}) when kind in [:lit, :sym], do: nil
  defp not_constant({kind, _, _, _}) when kind in [:const, :fn_ref, :def_ref], do: nil
  defp not_constant({:fn, _, _, _, _}), do: nil

  defp not_constant({kind, _, items}) when kind in [:tuple, :list],
    do: Enum.find_value(items, &not_constant/1)

  defp not_constant({:map, _, pairs}),
    do: Enum.find_value(pairs, fn {k, v} -> not_constant(k) || not_constant(v) end)

  defp not_constant({:range, _, from, to, _}), do: not_constant(from) || not_constant(to)
  defp not_constant({:unop, _, _, operand}), do: not_constant(operand)

  defp not_constant({:binop, pos, op, left, right}),
    do: if(op == :is, do: pos, else: not_constant(left) || not_constant(right))

  defp not_constant(node), do: elem(node, 1)

  # Returns `{:mutable, pos}` with the position of the first list or map
  # in a constant expression, or nil. A lambda's body is code, not part of the value.
  defp mutable({kind, pos, _}) when kind in [:list, :map], do: {:mutable, pos}
  defp mutable({:tuple, _, items}), do: Enum.find_value(items, &mutable/1)
  defp mutable({:range, _, from, to, _}), do: mutable(from) || mutable(to)
  defp mutable({:unop, _, _, operand}), do: mutable(operand)
  defp mutable({:binop, _, _, left, right}), do: mutable(left) || mutable(right)
  defp mutable(_node), do: nil

  # Returns `{:ok, expr}` with each operator replaced by its result, or
  # `{:error, pos, message}`. An operand that depends on a constant in a
  # cycle has no value; the cycle is already reported, so the operator is
  # left as it is.
  defp compute({kind, pos, items}, env) when kind in [:tuple, :list] do
    with {:ok, items} <- compute_all(items, env), do: {:ok, {kind, pos, items}}
  end

  defp compute({:map, pos, pairs}, env) do
    with {:ok, flat} <- compute_all(Enum.flat_map(pairs, &Tuple.to_list/1), env) do
      {:ok, {:map, pos, flat |> Enum.chunk_every(2) |> Enum.map(&List.to_tuple/1)}}
    end
  end

  defp compute({:range, pos, from, to, inclusive?}, env) do
    with {:ok, from} <- compute(from, env),
         {:ok, to} <- compute(to, env) do
      node = {:range, pos, from, to, inclusive?}

      case {value_of(from, env), value_of(to, env)} do
        {{:ok, a}, {:ok, b}} when is_integer(a) and is_integer(b) -> {:ok, node}
        {:unknown, _} -> {:ok, node}
        {_, :unknown} -> {:ok, node}
        _ -> {:error, pos, "raises `type`: a range's ends must be integers"}
      end
    end
  end

  defp compute({:unop, pos, op, operand}, env) do
    with {:ok, operand} <- compute(operand, env) do
      operate({:unop, pos, op, operand}, [operand], env, fn [a] -> Ops.unary(op, a) end)
    end
  end

  # `&&` and `||` return the operand that decided the result, so the result
  # is that operand's node. Leave the right operand uncomputed when the left
  # one decides, as running code does.
  defp compute({:binop, pos, op, left, right}, env) when op in [:&&, :||] do
    with {:ok, left} <- compute(left, env) do
      case value_of(left, env) do
        {:ok, a} ->
          if Ops.short_circuits?(op, a), do: {:ok, left}, else: compute(right, env)

        :unknown ->
          with {:ok, right} <- compute(right, env), do: {:ok, {:binop, pos, op, left, right}}
      end
    end
  end

  defp compute({:binop, pos, op, left, right}, env) do
    with {:ok, left} <- compute(left, env),
         {:ok, right} <- compute(right, env) do
      operate({:binop, pos, op, left, right}, [left, right], env, fn [a, b] ->
        Ops.binary(op, a, b)
      end)
    end
  end

  defp compute(node, _env), do: {:ok, node}

  defp compute_all(nodes, env) do
    Enum.reduce_while(nodes, {:ok, []}, fn node, {:ok, acc} ->
      case compute(node, env) do
        {:ok, node} -> {:cont, {:ok, [node | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  # Applies `fun` to the operands' values, and returns the result as a
  # literal at the operator's position. Every operator but `&&` and `||`
  # returns a number, a string or a boolean.
  defp operate(node, operands, env, fun) do
    pos = elem(node, 1)

    case values_of(operands, env) do
      {:ok, values} ->
        try do
          {:ok, {:lit, pos, fun.(values)}}
        catch
          {:glebe_error, kind, message} -> {:error, pos, "raises `#{kind}`: #{message}"}
        end

      :unknown ->
        {:ok, node}
    end
  end

  # Returns `{:ok, value}` with a computed node's value as Glebe.Ops takes
  # it, allocating its lists and maps, or :unknown when it depends on a
  # constant in a cycle or one whose computing failed.
  defp value_of({:lit, _, value}, _env), do: {:ok, value}
  defp value_of({:sym, _, name}, _env), do: {:ok, Glebe.Ops.symbol(name)}

  defp value_of({:const, _, path, name}, env) do
    case Map.fetch(env.exprs, {path, name}) do
      {:ok, expr} -> value_of(expr, env)
      :error -> :unknown
    end
  end

  # Identify functions and definitions by name, since there are no
  # compiled ones yet. Each lambda expression makes a distinct function, so
  # identify one by where it is written.
  defp value_of({kind, _, path, name}, _env) when kind in [:fn_ref, :def_ref],
    do: {:ok, {kind, path, name}}

  defp value_of({:fn, pos, _, _, _}, env), do: {:ok, {:lambda, env.path, pos}}

  defp value_of({:tuple, _, items}, env) do
    with {:ok, values} <- values_of(items, env), do: {:ok, Ops.tuple(values)}
  end

  defp value_of({:list, _, items}, env) do
    with {:ok, values} <- values_of(items, env), do: {:ok, Heap.new_list(values)}
  end

  defp value_of({:map, _, pairs}, env) do
    with {:ok, flat} <- values_of(Enum.flat_map(pairs, &Tuple.to_list/1), env) do
      pairs = flat |> Enum.chunk_every(2) |> Enum.map(&List.to_tuple/1)
      {:ok, Heap.new_map(pairs)}
    end
  end

  defp value_of({:range, _, from, to, inclusive?}, env) do
    with {:ok, a} <- value_of(from, env),
         {:ok, b} <- value_of(to, env),
         do: {:ok, {:range, a, b, inclusive?}}
  end

  # Any other node is an operator left in place, or an expression that
  # already has an error.
  defp value_of(_node, _env), do: :unknown

  defp values_of(nodes, env) do
    Enum.reduce_while(nodes, {:ok, []}, fn node, {:ok, acc} ->
      case value_of(node, env) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        :unknown -> {:halt, :unknown}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      :unknown -> :unknown
    end
  end

  # Checks one function, helper, handler or migration. Its parameters and
  # its body's top-level `let`s share one scope.
  defp function(name, pos, params, body, ctx, errors) do
    st = new_state(ctx, errors)
    {ids, st} = declare_all(params, pos, st)
    {body, st} = stmts(body, st)

    {%Function{
       name: name,
       pos: pos,
       params: ids,
       body: body,
       locals: st.locals,
       boxed: st.boxed
     }, st.errors}
  end

  defp new_state(ctx, errors) do
    %{
      ctx: ctx,
      scopes: [%{}],
      depth: 0,
      captures: [],
      loops: 0,
      next_id: 0,
      locals: %{},
      boxed: MapSet.new(),
      errors: errors
    }
  end

  # ---------------------------------------------------------------------
  # Statements

  defp stmts(list, st), do: Enum.map_reduce(list, st, &stmt/2)

  defp block(list, st) do
    scopes = st.scopes
    {list, st} = stmts(list, %{st | scopes: [%{} | scopes]})
    {list, %{st | scopes: scopes}}
  end

  defp stmt({:let, pos, names, expr}, st) do
    {expr, st} = expr(expr, st)
    {ids, st} = declare_all(names, pos, st)
    {{:let, pos, ids, expr}, st}
  end

  defp stmt({:assign, pos, op, target, expr}, st) do
    {expr, st} = expr(expr, st)
    {target, st} = target(target, st)
    {{:assign, pos, op, target, expr}, st}
  end

  defp stmt({:if, pos, clauses, else_body}, st) do
    {clauses, st} =
      Enum.map_reduce(clauses, st, fn {cond, body}, st ->
        {cond, st} = expr(cond, st)
        {body, st} = block(body, st)
        {{cond, body}, st}
      end)

    {else_body, st} = if else_body, do: block(else_body, st), else: {nil, st}
    {{:if, pos, clauses, else_body}, st}
  end

  defp stmt({:while, pos, cond, body}, st) do
    {cond, st} = expr(cond, st)
    {body, st} = loop(fn st -> block(body, st) end, st)
    {{:while, pos, cond, body}, st}
  end

  defp stmt({:for, pos, names, iterable, body}, st) do
    {iterable, st} = expr(iterable, st)
    scopes = st.scopes
    st = %{st | scopes: [%{} | scopes]}
    {ids, st} = declare_all(names, pos, st)
    {body, st} = loop(fn st -> stmts(body, st) end, st)
    {{:for, pos, ids, iterable, body}, %{st | scopes: scopes}}
  end

  defp stmt({:return, pos, nil}, st), do: {{:return, pos, nil}, st}

  defp stmt({:return, pos, expr}, st) do
    {expr, st} = expr(expr, st)
    {{:return, pos, expr}, st}
  end

  defp stmt({kind, pos} = node, st) when kind in [:break, :continue] do
    if st.loops > 0,
      do: {node, st},
      else: {node, add_error(st, pos, "#{kind} is used only inside a loop")}
  end

  defp stmt({:raise, pos, expr}, st) do
    {expr, st} = expr(expr, st)
    {{:raise, pos, expr}, st}
  end

  defp stmt({:try, pos, body, var, catch_body, finally_body}, st) do
    {body, st} = block(body, st)

    {id, catch_body, st} =
      case catch_body do
        nil ->
          {nil, nil, st}

        _ ->
          scopes = st.scopes
          st = %{st | scopes: [%{} | scopes]}
          {ids, st} = declare_all(List.wrap(var), pos, st)
          {catch_body, st} = stmts(catch_body, st)
          {List.first(ids), catch_body, %{st | scopes: scopes}}
      end

    {finally_body, st} = if finally_body, do: block(finally_body, st), else: {nil, st}
    {{:try, pos, body, id, catch_body, finally_body}, st}
  end

  defp stmt({:fn_def, pos, name, _, _} = node, st) do
    {node,
     add_error(
       st,
       pos,
       "define #{name} at the top of a module or in an actor; inside a function, write let #{name} = fn(...) { ... }"
     )}
  end

  defp stmt({:actor, pos, _, _} = node, st),
    do: {node, add_error(st, pos, "define actors at the top of a module")}

  defp stmt({:import, pos, _, _} = node, st),
    do: {node, add_error(st, pos, "import modules at the top of a module")}

  defp stmt(expr, st), do: expr(expr, st)

  defp loop(fun, st) do
    loops = st.loops
    {result, st} = fun.(%{st | loops: loops + 1})
    {result, %{st | loops: loops}}
  end

  defp target({:var, pos, name} = node, st) do
    case lookup(st, name) || field(st, name) do
      {:field, index} ->
        {{:field, pos, name, index}, st}

      {id, _depth} ->
        {{:local, pos, id}, capture(st, id, name)}

      nil ->
        message =
          case global(st, name) do
            {:const, _} -> "#{name} is a constant and can't be assigned to"
            {:fn, _} -> "#{name} is a function and can't be assigned to"
            {:actor, _} -> "#{name} is an actor definition and can't be assigned to"
            {:module, _} -> "#{name} is a module and can't be assigned to"
            :helper -> "#{name} is a helper and can't be assigned to"
            :builtin -> "#{name} is a built-in function and can't be assigned to"
            nil -> "#{name} isn't declared; declare it with let #{name} = ..."
          end

        {node, add_error(st, pos, message)}
    end
  end

  defp target({:field, pos, name} = node, st) do
    case expr(node, st) do
      {{:helper, _, _}, st} ->
        {node, add_error(st, pos, "#{name} is a helper and can't be assigned to")}

      result ->
        result
    end
  end

  defp target(target, st), do: expr(target, st)

  # ---------------------------------------------------------------------
  # Expressions

  # Rewrites `bindings()` to pass a list of `(name, value)` pairs, one
  # per local in scope, sorted by name. A list, since a tuple holds at
  # most 4,096 values. Each is a use of the local, so a
  # lambda that calls `bindings` captures every local around it.
  defp bindings(pos, callee, st) do
    names = st.scopes |> Enum.flat_map(&Map.keys/1) |> Enum.uniq() |> Enum.sort()

    {pairs, st} =
      Enum.map_reduce(names, st, fn name, st ->
        {local, st} = expr({:var, pos, name}, st)
        {{:tuple, pos, [{:lit, pos, name}, local]}, st}
      end)

    {{:call, pos, callee, [{:list, pos, pairs}]}, st}
  end

  defp expr({:lit, pos, n} = node, st) when is_integer(n) do
    if Ops.int_fits?(n),
      do: {node, st},
      else: {node, add_error(st, pos, "this integer is larger than #{Ops.int_bits()} bits")}
  end

  defp expr({kind, _, _} = node, st) when kind in [:lit, :sym], do: {node, st}

  defp expr({:var, pos, name} = node, st) do
    case lookup(st, name) || field(st, name) do
      {:field, index} ->
        {{:field, pos, name, index}, st}

      {id, _depth} ->
        {{:local, pos, id}, capture(st, id, name)}

      nil ->
        case global(st, name) do
          {:const, path} ->
            {{:const, pos, path, name}, st}

          {:fn, path} ->
            {{:fn_ref, pos, path, name}, st}

          {:actor, path} ->
            {{:def_ref, pos, path, name}, st}

          :helper ->
            helper(pos, name, st)

          :builtin ->
            {{:builtin, pos, nil, name}, st}

          {:module, _} ->
            {node,
             add_error(
               st,
               pos,
               "#{name} is a module; name one of its functions, as in #{name}.f"
             )}

          nil ->
            {node, add_error(st, pos, "#{name} is not defined")}
        end
    end
  end

  defp expr({:this, pos} = node, st) do
    cond do
      st.ctx.initializer ->
        {node, add_error(st, pos, "#{st.ctx.initializer} can't use `this`")}

      st.ctx.migration? ->
        {node,
         add_error(
           st,
           pos,
           "a migration has no `this`; it reads the old fields from its second parameter"
         )}

      st.ctx.actor == nil ->
        {node, add_error(st, pos, "`this` is used only inside an actor")}

      true ->
        {node, st}
    end
  end

  defp expr({:field, pos, name} = node, st) do
    cond do
      st.ctx.initializer ->
        {node, add_error(st, pos, "#{st.ctx.initializer} can't use `this`")}

      st.ctx.migration? ->
        {node,
         add_error(
           st,
           pos,
           "a migration has no `this`; it reads the old fields from its second parameter"
         )}

      st.ctx.actor == nil ->
        {node, add_error(st, pos, "`this` is used only inside an actor")}

      index = st.ctx.actor.fields[name] ->
        {{:field, pos, name, index}, st}

      Map.has_key?(st.ctx.actor.helpers, name) ->
        helper(pos, name, st)

      true ->
        {node, add_error(st, pos, "field #{name} isn't declared in this actor")}
    end
  end

  defp expr({:qualified, pos, module, name} = node, st) do
    cond do
      Map.has_key?(st.ctx.top.imports, module) ->
        {_, path} = st.ctx.top.imports[module]

        case get_in(st.ctx.tops, [path, Access.key(:names), name]) do
          {:const, _, _} ->
            {{:const, pos, path, name}, st}

          {:fn, _, _} ->
            {{:fn_ref, pos, path, name}, st}

          {:actor, _, _} ->
            {{:def_ref, pos, path, name}, st}

          _ when not is_map_key(st.ctx.tops, path) ->
            {node, st}

          _ ->
            {node,
             add_error(
               st,
               pos,
               "module #{module} has no function, definition or constant #{name}"
             )}
        end

      Builtins.module?(module) ->
        if Builtins.function(module, name),
          do: {{:builtin, pos, module, name}, st},
          else: {node, add_error(st, pos, "module #{module} has no function #{name}")}

      true ->
        {node, add_error(st, pos, "#{module} isn't a module; import it first")}
    end
  end

  defp expr({kind, pos, items}, st) when kind in [:tuple, :list] do
    {items, st} = Enum.map_reduce(items, st, &expr/2)
    {{kind, pos, items}, st}
  end

  defp expr({:map, pos, pairs}, st) do
    {pairs, st} =
      Enum.map_reduce(pairs, st, fn {k, v}, st ->
        {k, st} = expr(k, st)
        {v, st} = expr(v, st)
        {{k, v}, st}
      end)

    {{:map, pos, pairs}, st}
  end

  defp expr({:range, pos, from, to, inclusive?}, st) do
    {from, st} = expr(from, st)
    {to, st} = expr(to, st)
    {{:range, pos, from, to, inclusive?}, st}
  end

  defp expr({:binop, pos, op, left, right}, st) do
    {left, st} = expr(left, st)
    {right, st} = expr(right, st)
    {{:binop, pos, op, left, right}, st}
  end

  defp expr({:unop, pos, op, operand}, st) do
    {operand, st} = expr(operand, st)
    {{:unop, pos, op, operand}, st}
  end

  defp expr({:index, pos, target, index}, st) do
    {target, st} = expr(target, st)
    {index, st} = expr(index, st)
    {{:index, pos, target, index}, st}
  end

  defp expr({:call, pos, callee, args}, st) do
    {callee, st} = expr(callee, st)
    {args, st} = Enum.map_reduce(args, st, &expr/2)
    st = check_call(callee, length(args), pos, st)

    case {callee, args} do
      {{:builtin, _, nil, "bindings"}, []} -> bindings(pos, callee, st)
      _ -> {{:call, pos, callee, args}, st}
    end
  end

  defp expr({:fn, pos, params, body}, st) do
    saved = Map.take(st, [:scopes, :depth, :loops])

    st = %{
      st
      | scopes: [%{} | st.scopes],
        depth: st.depth + 1,
        captures: [MapSet.new() | st.captures],
        loops: 0
    }

    {ids, st} = declare_all(params, pos, st)
    {body, st} = stmts(body, st)
    # Keep what the outer lambdas captured while this one was checked.
    [captured | outer] = st.captures
    {{:fn, pos, ids, body, Enum.sort(captured)}, Map.merge(%{st | captures: outer}, saved)}
  end

  defp helper(pos, name, st) do
    if st.ctx.migration?,
      do:
        {{:helper, pos, name}, add_error(st, pos, "a migration can't call the actor's helpers")},
      else: {{:helper, pos, name}, st}
  end

  defp check_call(callee, count, pos, st) do
    case callee do
      {:builtin, _, nil, name} ->
        st =
          if st.ctx.migration? and Builtins.effect?(name),
            do: add_error(st, pos, "a migration can't use #{name}"),
            else: st

        arity(st, pos, name, Builtins.function(name), count)

      {:builtin, _, module, name} ->
        arity(st, pos, "#{module}.#{name}", Builtins.function(module, name), count)

      {:fn_ref, _, path, name} ->
        {:fn, _, n} = st.ctx.tops[path].names[name]
        arity(st, pos, name, [n], count)

      {:helper, _, name} ->
        arity(st, pos, name, [st.ctx.actor.helpers[name]], count)

      {:def_ref, _, _, name} ->
        add_error(
          st,
          pos,
          "#{name} is an actor definition, not a function; start one with spawn(#{name})"
        )

      {:const, _, _, name} ->
        add_error(st, pos, "#{name} is a constant, not a function")

      _ ->
        st
    end
  end

  defp arity(st, pos, name, arities, count) do
    if count in arities do
      st
    else
      expected = arities |> Enum.map(&Integer.to_string/1) |> Enum.join(" or ")
      noun = if arities == [1], do: "argument", else: "arguments"
      add_error(st, pos, "#{name} takes #{expected} #{noun}, not #{count}")
    end
  end

  # ---------------------------------------------------------------------
  # Names

  defp declare_all(names, pos, st) do
    {ids, {st, _seen}} =
      Enum.map_reduce(names, {st, MapSet.new()}, fn name, {st, seen} ->
        {id, st} = declare(name, pos, st, name in seen)
        {id, {st, MapSet.put(seen, name)}}
      end)

    {ids, st}
  end

  # Declares `name` in the innermost scope. `repeated?` is true when the
  # same declaration lists the name twice, as in `fn f(a, a)`.
  defp declare(name, pos, st, repeated?) do
    [scope | rest] = st.scopes
    id = st.next_id

    st =
      cond do
        repeated? ->
          add_error(st, pos, "#{name} is declared twice")

        capitalized?(name) and module_name?(st, name) ->
          add_error(st, pos, "#{name} is a module's name and can't name a variable")

        Map.has_key?(scope, name) ->
          add_error(st, pos, "#{name} is already declared in this block")

        true ->
          st
      end

    {id,
     %{
       st
       | scopes: [Map.put(scope, name, {id, st.depth}) | rest],
         next_id: id + 1,
         locals: Map.put(st.locals, id, name)
     }}
  end

  defp module_name?(st, name),
    do: Builtins.module?(name) or Map.has_key?(st.ctx.top.imports, name)

  defp lookup(st, name), do: Enum.find_value(st.scopes, &Map.get(&1, name))

  # Returns `{:field, index}` when bare `name` reaches a field, or nil.
  # A bare name reaches a field after locals and before the module's
  # names, as an inner scope would. Field initial values and migrations
  # have no `this`, so they reach no field.
  defp field(%{ctx: %{actor: %{fields: fields}} = ctx}, name)
       when not ctx.migration? and is_nil(ctx.initializer) do
    case fields do
      %{^name => index} -> {:field, index}
      _ -> nil
    end
  end

  defp field(_st, _name), do: nil

  # A local declared outside the current lambda is captured: it needs a
  # box, and each lambda between its declaration and this use captures it.
  defp capture(st, id, name) do
    {^id, depth} = lookup(st, name)

    if depth < st.depth do
      crossed = st.depth - depth
      {inner, outer} = Enum.split(st.captures, crossed)

      %{
        st
        | boxed: MapSet.put(st.boxed, id),
          captures: Enum.map(inner, &MapSet.put(&1, id)) ++ outer
      }
    else
      st
    end
  end

  defp global(st, name) do
    cond do
      st.ctx.actor && Map.has_key?(st.ctx.actor.helpers, name) ->
        :helper

      entry = st.ctx.top.names[name] ->
        case entry do
          {:module, _, path} -> {:module, path}
          {kind, _, _} -> {kind, st.ctx.top.path}
        end

      Builtins.function(name) ->
        :builtin

      Builtins.module?(name) ->
        {:module, name}

      true ->
        nil
    end
  end

  defp add_error(st, pos, message),
    do: %{st | errors: error(st.errors, st.ctx.top.path, pos, message)}
end
