defmodule Experiments.Print do
  @moduledoc """
  Renders a syntax tree in any variant.

  The input is a tree in canonical form, as parsed from `braces/functions`
  source: operations on built-in types are module functions, messages are
  tuples, and functions return through `return`. `render/2` converts the tree
  to the variant and prints it.

  The do/end style is printed like the language its variant resembles. With
  methods it looks like Ruby: headers end at the newline and lambdas are
  `fn(x) -> ... end`. With module functions it looks like Elixir: headers end
  with `do` and lambdas are `fn x -> ... end`.
  """

  @types ["List", "Map", "String", "Tuple"]
  @width 80

  @doc """
  Returns `body`, a canonical tree, as source text in `variant`.

  Options:

    * `:blank_lines` - the line numbers of the blank lines in the source
      `body` was parsed from (see `Experiments.Syntax.blank_lines/1`). A statement
      or comment that followed a blank line is printed after one.
  """
  def render(body, variant, opts \\ []),
    do: body |> convert(variant) |> print(variant, opts)

  @doc """
  Returns `body`, a canonical tree, converted to `variant`: actor state
  becomes `@x` or `self.x`, locals lose `let`, built-in module functions
  become methods, messages use the shorthand, and returns in tail position
  become implicit, as the variant requires.
  """
  def convert(body, variant) do
    body
    |> Enum.map(&to_state(&1, variant))
    |> then(&if(variant.state == :ivars, do: walk(&1, fn n -> drop_let(n) end), else: &1))
    |> walk(&to_methods(&1, variant))
    |> walk(&to_shorthand(&1, variant))
    |> then(
      &if(variant.style == :do_end, do: walk(&1, fn n -> implicit_returns(n) end), else: &1)
    )
  end

  @doc """
  Returns `body` printed as source text in `variant`, ending with a newline.
  The tree must already be in the variant's form (see `convert/2`). Takes
  the same options as `render/3`.
  """
  def print(body, variant, opts \\ []) do
    # Carry the blank lines with the variant's fields, which every printing
    # function already receives.
    v =
      variant
      |> Map.from_struct()
      |> Map.put(:blank_lines, MapSet.new(Keyword.get(opts, :blank_lines, [])))

    IO.iodata_to_binary(lines(body, 0, v))
  end

  ## Conversion

  # Applies `f` to every node, children first.
  defp walk(list, f) when is_list(list), do: Enum.map(list, &walk(&1, f))

  defp walk(tuple, f) when is_tuple(tuple) do
    mapped = tuple |> Tuple.to_list() |> Enum.map(&walk(&1, f)) |> List.to_tuple()
    if node?(mapped), do: f.(mapped), else: mapped
  end

  defp walk(other, _f), do: other

  defp node?(t), do: tuple_size(t) >= 2 and is_atom(elem(t, 0)) and is_integer(elem(t, 1))

  # Rewrites an actor whose state is declared with `let` so that its state
  # is written `@x` or `self.x`. The body assigns the state, and copies the
  # parameters that functions and handlers use, as Ruby's `initialize`
  # does. Lines are 0 for the copies, which have no place in the source.
  defp to_state({:actor, l, name, params, b}, %{state: written})
       when written in [:ivars, :self] do
    ref =
      case written do
        :ivars -> fn line, n -> {:ivar, line, n} end
        :self -> fn line, n -> {:dot, line, {:var, line, "self"}, n} end
      end

    lets =
      for {:let, _, names, _} <- b, n <- names do
        if length(names) > 1,
          do: raise(ArgumentError, "can't convert `let #{Enum.join(names, ", ")}` to state")

        n
      end

    state = MapSet.new(params ++ lets)

    {b, used} =
      Enum.map_reduce(b, MapSet.new(), fn
        {kind, sl, n, ps, fb}, used when kind in [:fn_def, :on] ->
          {fb, u} = rewrite_block(fb, MapSet.new(ps), state, ref)
          {{kind, sl, n, ps, fb}, MapSet.union(used, u)}

        {:let, sl, [n], e}, used ->
          {e, _} = rewrite(e, MapSet.new(), MapSet.new(lets), ref)
          {{:assign, sl, :=, ref.(sl, n), e}, used}

        s, used ->
          {[s], _} = rewrite_block([s], MapSet.new(), MapSet.new(lets), ref)
          {s, used}
      end)

    copies =
      for p <- params, MapSet.member?(used, p), do: {:assign, 0, :=, ref.(0, p), {:var, 0, p}}

    {:actor, l, name, params, copies ++ b}
  end

  defp to_state(node, _variant), do: node

  # Rewrites the statements `stmts`, replacing each name in `state` that
  # isn't shadowed by a local with `ref.(line, name)`. Returns the new
  # statements and the state names used.
  defp rewrite_block(stmts, shadow, state, ref) do
    {stmts, {_shadow, used}} =
      Enum.map_reduce(stmts, {shadow, MapSet.new()}, fn s, {shadow, used} ->
        {s, u, shadow} = rewrite_stmt(s, shadow, state, ref)
        {s, {shadow, MapSet.union(used, u)}}
      end)

    {stmts, used}
  end

  defp rewrite_stmt({:let, l, names, e}, shadow, state, ref) do
    {e, used} = rewrite(e, shadow, state, ref)
    {{:let, l, names, e}, used, MapSet.union(shadow, MapSet.new(names))}
  end

  defp rewrite_stmt({:for, l, names, e, b}, shadow, state, ref) do
    {e, u1} = rewrite(e, shadow, state, ref)
    {b, u2} = rewrite_block(b, MapSet.union(shadow, MapSet.new(names)), state, ref)
    {{:for, l, names, e, b}, MapSet.union(u1, u2), shadow}
  end

  defp rewrite_stmt({:try, l, b, var, h, f}, shadow, state, ref) do
    {b, u1} = rewrite_block(b, shadow, state, ref)

    {h, u2} =
      if h,
        do: rewrite_block(h, MapSet.union(shadow, MapSet.new(List.wrap(var))), state, ref),
        else: {nil, MapSet.new()}

    {f, u3} = if f, do: rewrite_block(f, shadow, state, ref), else: {nil, MapSet.new()}
    {{:try, l, b, var, h, f}, Enum.reduce([u2, u3], u1, &MapSet.union/2), shadow}
  end

  defp rewrite_stmt(s, shadow, state, ref) do
    {s, used} = rewrite(s, shadow, state, ref)
    {s, used, shadow}
  end

  defp rewrite({:var, l, n} = node, shadow, state, ref) do
    if MapSet.member?(state, n) and not MapSet.member?(shadow, n),
      do: {ref.(l, n), MapSet.new([n])},
      else: {node, MapSet.new()}
  end

  defp rewrite({:fn, l, params, {:arrow, e}}, shadow, state, ref) do
    {e, used} = rewrite(e, MapSet.union(shadow, MapSet.new(params)), state, ref)
    {{:fn, l, params, {:arrow, e}}, used}
  end

  defp rewrite({:fn, l, params, b}, shadow, state, ref) do
    {b, used} = rewrite_block(b, MapSet.union(shadow, MapSet.new(params)), state, ref)
    {{:fn, l, params, b}, used}
  end

  defp rewrite({:if, l, clauses, else_body}, shadow, state, ref) do
    {clauses, used} =
      Enum.map_reduce(clauses, MapSet.new(), fn {c, b}, used ->
        {c, u1} = rewrite(c, shadow, state, ref)
        {b, u2} = rewrite_block(b, shadow, state, ref)
        {{c, b}, used |> MapSet.union(u1) |> MapSet.union(u2)}
      end)

    {else_body, u} =
      if else_body, do: rewrite_block(else_body, shadow, state, ref), else: {nil, MapSet.new()}

    {{:if, l, clauses, else_body}, MapSet.union(used, u)}
  end

  defp rewrite({:while, l, c, b}, shadow, state, ref) do
    {c, u1} = rewrite(c, shadow, state, ref)
    {b, u2} = rewrite_block(b, shadow, state, ref)
    {{:while, l, c, b}, MapSet.union(u1, u2)}
  end

  defp rewrite(list, shadow, state, ref) when is_list(list) do
    Enum.map_reduce(list, MapSet.new(), fn x, used ->
      {x, u} = rewrite(x, shadow, state, ref)
      {x, MapSet.union(used, u)}
    end)
  end

  defp rewrite(tuple, shadow, state, ref) when is_tuple(tuple) do
    {items, used} = tuple |> Tuple.to_list() |> rewrite(shadow, state, ref)
    {List.to_tuple(items), used}
  end

  defp rewrite(other, _shadow, _state, _ref), do: {other, MapSet.new()}

  defp drop_let({:let, l, [name], e}), do: {:assign, l, :=, {:var, l, name}, e}
  defp drop_let({:let, l, names, e}), do: {:multi_assign, l, names, e}
  defp drop_let(node), do: node

  defp to_methods({:dot_call, line, {:var, _, type}, name, [recv | args]}, %{calls: :methods})
       when type in @types,
       do: {:dot_call, line, recv, name, args}

  defp to_methods(node, _variant), do: node

  defp to_shorthand({:tuple, line, [{:sym, _, name} | args]}, %{messages: :shorthand}),
    do: {:msg, line, name, args}

  defp to_shorthand(node, _variant), do: node

  defp implicit_returns({:fn_def, l, name, params, b}),
    do: {:fn_def, l, name, params, implicit(b)}

  defp implicit_returns({:on, l, name, params, b}), do: {:on, l, name, params, implicit(b)}
  defp implicit_returns({:fn, l, params, {:arrow, e}}), do: {:fn, l, params, [e]}
  defp implicit_returns({:fn, l, params, b}), do: {:fn, l, params, implicit(b)}
  defp implicit_returns(node), do: node

  # Replaces a `return` in tail position with its value, looking into a
  # final `if`'s branches. Comments after the last statement stay in place.
  defp implicit(b) do
    {trailing, rest} = b |> Enum.reverse() |> Enum.split_while(&comment?/1)

    case rest do
      [{:return, _, e} | before] when e != nil ->
        Enum.reverse(before) ++ [e | Enum.reverse(trailing)]

      [{:if, l, clauses, else_body} | before] ->
        clauses = Enum.map(clauses, fn {c, cb} -> {c, implicit(cb)} end)
        else_body = else_body && implicit(else_body)
        Enum.reverse(before) ++ [{:if, l, clauses, else_body} | Enum.reverse(trailing)]

      _ ->
        b
    end
  end

  defp comment?(node), do: match?({:comment, _, _}, node)

  ## Statements

  # Prints statements one per line at `ind`. A comment stays with the
  # statement after it. Definitions get a blank line before and after, and
  # so does anything that followed a blank line in the source.
  defp lines(stmts, ind, v) do
    units = units(stmts, v)
    defs = Enum.map(units, fn unit -> Enum.any?(unit, &definition?/1) end)

    [units, defs, [false | defs]]
    |> Enum.zip()
    |> Enum.with_index()
    |> Enum.map(fn {{unit, def?, prev_def?}, i} ->
      gap = if i > 0 and (def? or prev_def? or blank_before?(hd(unit), v)), do: "\n", else: ""
      [gap | Enum.map(unit, &[indent(ind), stmt(&1, ind, v), "\n"])]
    end)
  end

  # Groups statements into units: a statement with the comments before it.
  # A blank line between a comment and the next statement ends the unit.
  defp units(stmts, v) do
    {units, pending} =
      Enum.reduce(stmts, {[], []}, fn s, {units, pending} ->
        {units, pending} =
          if pending != [] and blank_before?(s, v),
            do: {[pending | units], []},
            else: {units, pending}

        if comment?(s), do: {units, pending ++ [s]}, else: {[pending ++ [s] | units], []}
      end)

    Enum.reverse(if pending == [], do: units, else: [pending | units])
  end

  defp blank_before?(s, v), do: MapSet.member?(v.blank_lines, elem(s, 1) - 1)

  defp definition?(node), do: elem(node, 0) in [:fn_def, :actor, :on]

  defp stmt({:comment, _, ""}, _ind, v), do: marker(v)
  defp stmt({:comment, _, text}, _ind, v), do: [marker(v), " ", text]

  defp stmt({:multi_assign, _, names, e}, ind, v),
    do: [Enum.join(names, ", "), " = ", expr(e, 0, ind, v)]

  defp stmt({:let, _, names, e}, ind, v),
    do: ["let ", Enum.join(names, ", "), " = ", expr(e, 0, ind, v)]

  defp stmt({:assign, _, op, target, e}, ind, v),
    do: [expr(target, 9, ind, v), " #{op} ", expr(e, 0, ind, v)]

  defp stmt({:return, _, nil}, _ind, _v), do: "return"
  defp stmt({:return, _, e}, ind, v), do: ["return ", expr(e, 0, ind, v)]
  defp stmt({:raise, _, e}, ind, v), do: ["raise ", expr(e, 0, ind, v)]
  defp stmt({:break, _}, _ind, _v), do: "break"
  defp stmt({:continue, _}, _ind, _v), do: "continue"
  defp stmt({:import, _, path, nil}, _ind, _v), do: ["import ", string(path)]
  defp stmt({:import, _, path, as}, _ind, _v), do: ["import ", string(path), " as ", as]
  defp stmt({:if, _, _, _} = node, ind, v), do: if_(node, ind, v)

  defp stmt({:while, _, c, b}, ind, v), do: block(["while ", expr(c, 0, ind, v)], b, ind, v)

  defp stmt({:for, _, names, e, b}, ind, v),
    do: block(["for ", Enum.join(names, ", "), " in ", expr(e, 0, ind, v)], b, ind, v)

  defp stmt({:fn_def, _, name, params, b}, ind, %{style: :braces} = v),
    do: block(["fn ", name, "(", Enum.join(params, ", "), ")"], b, ind, v)

  defp stmt({:fn_def, _, name, params, b}, ind, v),
    do: block(["def ", name, "(", Enum.join(params, ", "), ")"], b, ind, v)

  defp stmt({:actor, _, name, [], b}, ind, v), do: block(["actor ", name], b, ind, v)

  defp stmt({:actor, _, name, params, b}, ind, v),
    do: block(["actor ", name, "(", Enum.join(params, ", "), ")"], b, ind, v)

  defp stmt({:on, _, name, params, b}, ind, v),
    do: block(["on ", name, "(", Enum.join(params, ", "), ")"], b, ind, v)

  defp stmt({:try, _, b, var, handler, finally}, ind, %{style: :braces} = v) do
    catch_part =
      cond do
        handler == nil -> []
        var == nil -> [" catch ", braces(handler, ind, v)]
        true -> [" catch ", var, " ", braces(handler, ind, v)]
      end

    finally_part = if finally, do: [" finally ", braces(finally, ind, v)], else: []
    ["try ", braces(b, ind, v), catch_part, finally_part]
  end

  defp stmt({:try, _, b, var, handler, finally}, ind, v) do
    catch_part =
      if handler,
        do: [
          indent(ind),
          "catch",
          if(var, do: [" ", var], else: []),
          "\n",
          lines(handler, ind + 1, v)
        ],
        else: []

    finally_part =
      if finally, do: [indent(ind), "finally\n", lines(finally, ind + 1, v)], else: []

    ["try", do_word(v), "\n", lines(b, ind + 1, v), catch_part, finally_part, indent(ind), "end"]
  end

  defp stmt(e, ind, v), do: expr(e, 0, ind, v)

  # Prints a header and its body in the variant's block style.
  defp block(header, b, ind, %{style: :braces} = v), do: [header, " ", braces(b, ind, v)]

  defp block(header, b, ind, v),
    do: [header, do_word(v), "\n", lines(b, ind + 1, v), indent(ind), "end"]

  defp braces([], _ind, _v), do: "{}"
  defp braces(b, ind, v), do: ["{\n", lines(b, ind + 1, v), indent(ind), "}"]

  defp do_word(%{calls: :functions}), do: " do"
  defp do_word(_v), do: ""

  defp if_({:if, _, [{c, b} | clauses], else_body}, ind, %{style: :braces} = v) do
    elses =
      Enum.map(clauses, fn {c, b} -> [" else if ", expr(c, 0, ind, v), " ", braces(b, ind, v)] end)

    else_part = if else_body, do: [" else ", braces(else_body, ind, v)], else: []
    ["if ", expr(c, 0, ind, v), " ", braces(b, ind, v), elses, else_part]
  end

  defp if_({:if, _, [{c, b} | clauses], else_body}, ind, v) do
    elses =
      Enum.map(clauses, fn {c, b} ->
        [indent(ind), "elsif ", expr(c, 0, ind, v), do_word(v), "\n", lines(b, ind + 1, v)]
      end)

    else_part = if else_body, do: [indent(ind), "else\n", lines(else_body, ind + 1, v)], else: []

    [
      "if ",
      expr(c, 0, ind, v),
      do_word(v),
      "\n",
      lines(b, ind + 1, v),
      elses,
      else_part,
      indent(ind),
      "end"
    ]
  end

  ## Expressions

  # Prints `e` so that it binds at least as tightly as `min`, adding
  # parentheses when it doesn't.
  defp expr(e, min, ind, v) do
    printed = expr(e, ind, v)
    if prec(e, v) < min, do: ["(", printed, ")"], else: printed
  end

  defp expr({:lit, _, nil}, _ind, _v), do: "nil"
  defp expr({:lit, _, b}, _ind, _v) when is_boolean(b), do: to_string(b)
  defp expr({:lit, _, n}, _ind, _v) when is_integer(n), do: Integer.to_string(n)
  defp expr({:lit, _, f}, _ind, _v) when is_float(f), do: :erlang.float_to_binary(f, [:short])
  defp expr({:lit, _, s}, _ind, _v), do: string(s)
  defp expr({:sym, _, name}, _ind, _v), do: [":", name]
  defp expr({:var, _, name}, _ind, _v), do: name
  defp expr({:ivar, _, name}, _ind, _v), do: ["@", name]

  defp expr({:binop, _, op, l, r} = e, ind, v) do
    p = prec(e, v)
    {lmin, rmin} = if p == 4, do: {p + 1, p + 1}, else: {p, p + 1}
    [expr(l, lmin, ind, v), " ", op_text(op, v), " ", expr(r, rmin, ind, v)]
  end

  defp expr({:unop, _, op, x}, ind, v) do
    case {op, v.style} do
      {:-, _} -> ["-", expr(x, 8, ind, v)]
      {_, :braces} -> ["!", expr(x, 8, ind, v)]
      {_, :do_end} -> ["not ", expr(x, 3, ind, v)]
    end
  end

  defp expr({:range, _, a, b, inclusive}, ind, v),
    do: [expr(a, 6, ind, v), if(inclusive, do: "..=", else: ".."), expr(b, 6, ind, v)]

  defp expr({:call, _, callee, args}, ind, v),
    do: [expr(callee, 9, ind, v), seq("(", args, ")", ind, v)]

  defp expr({:dot_call, _, recv, name, args}, ind, v),
    do: [expr(recv, 9, ind, v), ".", name, seq("(", args, ")", ind, v)]

  defp expr({:index, _, x, i}, ind, v), do: [expr(x, 9, ind, v), "[", expr(i, 0, ind, v), "]"]
  defp expr({:dot, _, x, name}, ind, v), do: [expr(x, 9, ind, v), ".", name]
  defp expr({:msg, _, name, args}, ind, v), do: [":", name, seq("(", args, ")", ind, v)]
  defp expr({:list, _, items}, ind, v), do: seq("[", items, "]", ind, v)

  defp expr({:tuple, _, items}, ind, %{tuples: :braces} = v), do: seq("{", items, "}", ind, v)
  defp expr({:tuple, _, [item]}, ind, v), do: ["(", expr(item, 0, ind, v), ",)"]
  defp expr({:tuple, _, items}, ind, v), do: seq("(", items, ")", ind, v)

  defp expr({:map, _, entries}, ind, %{tuples: :braces} = v),
    do: seq("%{", Enum.map(entries, &{:entry, &1, " => "}), "}", ind, v)

  defp expr({:map, _, entries}, ind, v),
    do: seq("{", Enum.map(entries, &{:entry, &1, ": "}), "}", ind, v)

  # A do/end parse leaves `{ }` unresolved: entries make it a map, and
  # other items a tuple.
  defp expr({:brace, _, items}, ind, v) do
    items =
      Enum.map(items, fn
        {k, val} when is_tuple(k) -> {:entry, {k, val}, ": "}
        e -> e
      end)

    seq("{", items, "}", ind, v)
  end

  defp expr({:fn, _, params, {:arrow, e}}, ind, v),
    do: ["fn(", Enum.join(params, ", "), ") => ", expr(e, 0, ind, v)]

  defp expr({:fn, _, params, b}, ind, %{style: :braces} = v),
    do: ["fn(", Enum.join(params, ", "), ") ", braces(b, ind, v)]

  defp expr({:fn, _, params, b}, ind, v) do
    head =
      case {v.calls, params} do
        {:functions, []} -> "fn ->"
        {:functions, _} -> ["fn ", Enum.join(params, ", "), " ->"]
        {:methods, _} -> ["fn(", Enum.join(params, ", "), ") ->"]
      end

    one_line =
      with [e] <- b,
           false <- comment?(e),
           do: IO.iodata_to_binary(stmt(e, ind, v)),
           else: (_ -> "\n")

    if not String.contains?(one_line, "\n") and String.length(one_line) < 50,
      do: [head, " ", one_line, " end"],
      else: [head, "\n", lines(b, ind + 1, v), indent(ind), "end"]
  end

  defp expr({:if, _, _, _} = node, ind, v), do: if_(node, ind, v)

  # Prints a bracketed, comma-separated sequence: on one line when it fits,
  # otherwise one item per line with a trailing comma.
  defp seq(open, [], close, _ind, _v), do: [open, close]

  defp seq(open, items, close, ind, v) do
    inline =
      items |> Enum.map(&item(&1, ind, v)) |> Enum.intersperse(", ") |> IO.iodata_to_binary()

    if String.contains?(inline, "\n") or String.length(inline) + 2 * ind + 10 <= @width do
      [open, inline, close]
    else
      inner = Enum.map(items, &[indent(ind + 1), item(&1, ind + 1, v), ",\n"])
      [open, "\n", inner, indent(ind), close]
    end
  end

  defp item({:entry, {k, val}, sep}, ind, v), do: [expr(k, 0, ind, v), sep, expr(val, 0, ind, v)]
  defp item(e, ind, v), do: expr(e, 0, ind, v)

  # Binding strength, loosest first: arrow lambdas 0, or 1, and 2, not 3,
  # comparisons 4, ranges 5, + and - 6, * / and % 7, prefix - and ! 8,
  # calls and indexing 9, everything else 10.
  defp prec({:fn, _, _, {:arrow, _}}, _v), do: 0
  defp prec({:binop, _, op, _, _}, _v) when op in [:||, :or], do: 1
  defp prec({:binop, _, op, _, _}, _v) when op in [:&&, :and], do: 2
  defp prec({:binop, _, op, _, _}, _v) when op in [:+, :-], do: 6
  defp prec({:binop, _, op, _, _}, _v) when op in [:*, :/, :%], do: 7
  defp prec({:binop, _, _, _, _}, _v), do: 4
  defp prec({:unop, _, :-, _}, _v), do: 8
  defp prec({:unop, _, _, _}, %{style: :braces}), do: 8
  defp prec({:unop, _, _, _}, _v), do: 3
  defp prec({:range, _, _, _, _}, _v), do: 5
  defp prec({kind, _, _, _}, _v) when kind in [:call, :index, :dot], do: 9
  defp prec({:dot_call, _, _, _, _}, _v), do: 9
  defp prec(_e, _v), do: 10

  defp op_text(op, %{style: :braces}) when op in [:or, :||], do: "||"
  defp op_text(op, %{style: :braces}) when op in [:and, :&&], do: "&&"
  defp op_text(op, _v) when op in [:or, :||], do: "or"
  defp op_text(op, _v) when op in [:and, :&&], do: "and"
  defp op_text(op, _v), do: Atom.to_string(op)

  defp marker(%{style: :braces}), do: "//"
  defp marker(_v), do: "#"

  defp string(s) do
    escaped =
      s
      |> String.replace("\\", "\\\\")
      |> String.replace("\"", "\\\"")
      |> String.replace("\n", "\\n")
      |> String.replace("\t", "\\t")

    ["\"", escaped, "\""]
  end

  defp indent(ind), do: String.duplicate("  ", ind)
end
