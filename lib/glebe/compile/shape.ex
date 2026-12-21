defmodule Glebe.Compile.Shape do
  @moduledoc false
  # The argument list of the closures `Glebe.Compile` builds, as macros,
  # so the number of locals passed as separate arguments is set in one
  # place.
  #
  # Every closure takes the same arguments: a value, the fuel count `f`,
  # the locals, `k`, and the entry bodies of its module (see
  # `Glebe.Code.Entry`), a tuple, so a call of a function in the same
  # module finds it there. The value is what the closure before it worked
  # out, for a closure that takes one, and anything at all for a closure
  # that doesn't. The locals are `@regs` values and one tuple holding the
  # locals that didn't get an argument of their own. `Glebe.Compile`
  # describes `f` and `k`.
  #
  # The value comes first because the BEAM's JIT for arm64 keeps a
  # function's first six arguments in CPU registers and the rest in
  # memory. A value goes from closure to closure, and each trip through
  # memory delays the closure that waits for it. On an Apple M-series
  # CPU, a loop of three statements like `n = (n + i) % 65521` takes
  # 17 ns a pass with the value first and 29 ns with it last. The JIT for
  # x86-64 keeps every argument in memory, so the order makes no
  # difference there.
  #
  # A local's slot says where it is: `{:reg, j}` for argument `j`, counted
  # from 0, or `{:over, i}` for element `i` of the tuple, counted from 1.

  @regs 8

  @doc "Returns how many locals a closure takes as separate arguments."
  def regs, do: @regs

  # The variables that hold the locals have no macro context, because
  # each use of a macro gets variables of its own otherwise, and a closure
  # from one macro must pass the locals to a call from another. So code
  # that uses these macros can't have variables with these names.
  defp reg(j), do: {:"glebe_r#{j}", [generated: true], nil}
  defp regs_ast, do: Enum.map(0..(@regs - 1), &reg/1)
  defp over, do: {:glebe_over, [generated: true], nil}
  defp locals, do: regs_ast() ++ [over()]
  defp fuel, do: Macro.var(:f, nil)
  defp rest, do: Macro.var(:k, nil)
  defp own, do: {:glebe_m, [generated: true], nil}

  defp value, do: {:glebe_v, [generated: true], nil}

  # Returns the code of a closure that matches its value argument against
  # the pattern `arg` and runs `prelude`, a list of expressions, before
  # `body`.
  defp closure(arg, prelude, body) do
    quote generated: true do
      fn unquote(arg) = unquote(value()),
         unquote(fuel()),
         unquote_splicing(locals()),
         unquote(rest()),
         unquote(own()) ->
        _ = unquote(value())
        _ = unquote(fuel())
        _ = unquote(rest())
        unquote_splicing(prelude)
        unquote(body)
      end
    end
  end

  @doc """
  Expands to a closure with the body `body`, which can read `f` and `k`.
  It ignores its value argument.
  """
  defmacro st(do: body), do: closure(quote(do: _), [], body)

  @doc "Expands to a closure that matches its value argument against the pattern `arg`."
  defmacro st(arg, do: body), do: closure(arg, [], body)

  @doc """
  Expands to a call of the closure `next` with the fuel count `f`, the
  locals and `k`. The value argument is passed on as it is.
  """
  defmacro go(next, f) do
    quote do
      unquote(next).(
        unquote(value()),
        unquote(f),
        unquote_splicing(locals()),
        unquote(rest()),
        unquote(own())
      )
    end
  end

  @doc "As `go/2`, passing `k` in place of the closure's own."
  defmacro go(next, f, k) do
    quote do
      unquote(next).(
        unquote(value()),
        unquote(f),
        unquote_splicing(locals()),
        unquote(k),
        unquote(own())
      )
    end
  end

  @doc "As `go/3`, passing `arg` as the value argument."
  defmacro go(next, f, k, arg) do
    quote do
      unquote(next).(
        unquote(arg),
        unquote(f),
        unquote_splicing(locals()),
        unquote(k),
        unquote(own())
      )
    end
  end

  @doc """
  Expands to a call of `body`, the first closure of an entry (see
  `Glebe.Code.Entry`), with the fuel count `f`, the argument values
  `args`, a list of at most `regs/0` expressions, `captures`, and
  `bodies`, the entry bodies of the entry's module.
  """
  defmacro enter(body, f, args, captures, bodies) when is_list(args) do
    unused = List.duplicate(nil, @regs - length(args))

    quote do
      unquote(body).(
        nil,
        unquote(f),
        unquote_splicing(args ++ unused),
        nil,
        unquote(captures),
        unquote(bodies)
      )
    end
  end

  @doc "Expands to the entry bodies of the module the closure belongs to."
  defmacro bodies, do: own()

  @doc """
  As `go/2`, passing `over` as the tuple of the locals that have no
  argument of their own.
  """
  defmacro begin(next, f, over) do
    quote do
      unquote(next).(
        unquote(value()),
        unquote(f),
        unquote_splicing(regs_ast()),
        unquote(over),
        unquote(rest()),
        unquote(own())
      )
    end
  end

  @doc "Expands to the tuple of the locals that have no argument of their own."
  defmacro spilled, do: over()

  @doc """
  Expands to a call of a function defined with `defst/2`. `call` is the
  call with the function's own arguments, and the fuel count `f`, the
  locals and `k` are passed after them.
  """
  defmacro hand({name, meta, args}, f, k) do
    {name, meta, args ++ [f | locals()] ++ [k, own()]}
  end

  @doc """
  Defines a private function that takes the arguments in `head`, then the
  fuel count `f`, the locals and `k`, so its body can use `go/2,3,4`.
  """
  defmacro defst({name, meta, args}, do: body) do
    quote generated: true do
      defp unquote({name, meta, args ++ [fuel() | locals()] ++ [rest(), own()]}) do
        _ = unquote(fuel())
        _ = unquote(rest())
        unquote(body)
      end
    end
  end

  @doc """
  Expands to `body` once for each place the slot `slot` can name, chosen
  when the closure is built, so the closure itself tests nothing. In
  `body`, `get_slot()` is the local's value, and `put_slot(value)` gives
  the local a new value for the code after it in the same block.
  """
  defmacro by_slot(slot, do: body) do
    i = Macro.var(:i, __MODULE__)

    in_regs =
      for j <- 0..(@regs - 1) do
        r = reg(j)
        clause({:reg, j}, rewrite(body, r, fn v -> quote(do: unquote(r) = unquote(v)) end))
      end

    read = quote(do: :erlang.element(unquote(i), unquote(over())))

    write = fn v ->
      quote(do: unquote(over()) = :erlang.setelement(unquote(i), unquote(over()), unquote(v)))
    end

    in_over = clause(quote(do: {:over, unquote(i)}), rewrite(body, read, write))

    quote generated: true do
      case unquote(slot) do
        unquote(in_regs ++ [in_over])
      end
    end
  end

  # Mark each clause generated, as `quote generated: true` marks its
  # own: a macro writes a clause for every kind of operand, and the
  # type checker would warn about each one a call site's operands rule
  # out.
  defp clause(pattern, body), do: {:->, [generated: true], [[pattern], body]}

  defp rewrite(body, read, write) do
    Macro.prewalk(body, fn
      {:get_slot, _, []} -> read
      {:put_slot, _, [value]} -> write.(value)
      other -> other
    end)
  end

  @doc "Expands to the list of the values in the slots in `slots`, a list."
  defmacro slot_values(slots) do
    quote do
      unquote(__MODULE__).read_slots(
        unquote(slots),
        {unquote_splicing(regs_ast())},
        unquote(over())
      )
    end
  end

  @doc false
  def read_slots(slots, regs, over) do
    Enum.map(slots, fn
      {:reg, j} -> :erlang.element(j + 1, regs)
      {:over, i} -> :erlang.element(i, over)
    end)
  end

  # The macros below take operands. An operand says where a value comes
  # from: `{:reg, j}` for the local in argument `j`, `{:const, value}`, or
  # `{:node, node}` for any other expression node. A closure reads a local
  # or a constant itself, which saves a call, and most operands are one or
  # the other. For a node, the macros call `expr(node, to, ctx)`, which the
  # module that uses them must define: it returns the closure that works
  # out `node` and calls the closure `to` with the value, and with the `k`
  # it was called with.

  @doc """
  Expands to a closure that runs `body` with `a` bound to the value of
  `operand`. `body` can read `f` and `k`.
  """
  defmacro unary(operand, ctx, do: body) do
    a = Macro.var(:a, nil)
    x = Macro.var(:x, __MODULE__)

    simple =
      for kind <- kinds() do
        clause(pattern(kind, x), closure(quote(do: _), [bind(a, read(kind, x))], body))
      end

    node =
      clause(
        {:node, x},
        quote(do: expr(unquote(x), unquote(closure(a, [], body)), unquote(ctx)))
      )

    quote generated: true do
      case unquote(operand) do
        unquote(simple ++ [node])
      end
    end
  end

  @doc """
  As `unary/3` for two operands, whose values are `a` and `b`. The left
  operand is worked out first. When both are nodes, the left one's value
  waits at the head of `k`, a list then, while the right one is worked
  out.
  """
  defmacro binary(left, right, ctx, do: body) do
    a = Macro.var(:a, nil)
    b = Macro.var(:b, nil)
    k = rest()
    x = Macro.var(:x, __MODULE__)
    y = Macro.var(:y, __MODULE__)
    second = Macro.var(:second, __MODULE__)

    in_place =
      for l <- kinds(), r <- kinds() do
        clause(
          {pattern(l, x), pattern(r, y)},
          closure(quote(do: _), [bind(a, read(l, x)), bind(b, read(r, y))], body)
        )
      end

    # A local that has an argument of its own can't change while an
    # expression is worked out, so reading it after the other operand
    # gives the same value as reading it before.
    left_node =
      for r <- kinds() do
        take = closure(a, [bind(b, read(r, y))], body)

        clause(
          {{:node, x}, pattern(r, y)},
          quote(do: expr(unquote(x), unquote(take), unquote(ctx)))
        )
      end

    right_node =
      for l <- kinds() do
        take = closure(b, [bind(a, read(l, x))], body)

        clause(
          {pattern(l, x), {:node, y}},
          quote(do: expr(unquote(y), unquote(take), unquote(ctx)))
        )
      end

    take = closure(b, [quote(do: [unquote(a) | unquote(k)] = unquote(k))], body)

    keep =
      closure(
        a,
        [],
        quote do
          unquote(second).(
            unquote(a),
            unquote(fuel()),
            unquote_splicing(locals()),
            [unquote(a) | unquote(k)],
            unquote(own())
          )
        end
      )

    both_nodes =
      clause(
        {{:node, x}, {:node, y}},
        quote do
          unquote(second) = expr(unquote(y), unquote(take), unquote(ctx))
          expr(unquote(x), unquote(keep), unquote(ctx))
        end
      )

    quote generated: true do
      case {unquote(left), unquote(right)} do
        unquote(in_place ++ left_node ++ right_node ++ [both_nodes])
      end
    end
  end

  @doc """
  Expands to a closure that matches its value argument against the
  pattern `arg`, and runs `body` with `a` and `b` bound to the values of
  `left` and `right`. Neither operand can be a node.
  """
  defmacro in_place(left, right, arg, do: body) do
    a = Macro.var(:a, nil)
    b = Macro.var(:b, nil)
    x = Macro.var(:x, __MODULE__)
    y = Macro.var(:y, __MODULE__)

    clauses =
      for l <- kinds(), r <- kinds() do
        clause(
          {pattern(l, x), pattern(r, y)},
          closure(arg, [bind(a, read(l, x)), bind(b, read(r, y))], body)
        )
      end

    quote generated: true do
      case {unquote(left), unquote(right)} do
        unquote(clauses)
      end
    end
  end

  @doc """
  Expands to the value at `place`, which is looked at when the closure
  runs: `{:reg, j}` for the local in argument `j`, `{:const, value}`,
  `:value` for `value`, or `:waiting` for the head of the list `k`.
  """
  defmacro place_value(place, value, k) do
    constant = Macro.var(:constant, __MODULE__)
    in_regs = for j <- 0..(@regs - 1), do: clause({:reg, j}, reg(j))

    others = [
      clause({:const, constant}, constant),
      clause(:value, value),
      clause(:waiting, quote(do: :erlang.hd(unquote(k))))
    ]

    quote generated: true do
      case unquote(place) do
        unquote(in_regs ++ others)
      end
    end
  end

  @doc "Expands to `k` without the value that `place_value/3` read at `place`."
  defmacro after_place(place, k) do
    quote generated: true do
      case unquote(place) do
        :waiting -> :erlang.tl(unquote(k))
        _ -> unquote(k)
      end
    end
  end

  # The operands a closure reads itself.
  defp kinds, do: Enum.map(0..(@regs - 1), &{:reg, &1}) ++ [:const]

  defp pattern({:reg, j}, _var), do: {:reg, j}
  defp pattern(:const, var), do: {:const, var}

  defp read({:reg, j}, _var), do: reg(j)
  defp read(:const, var), do: var

  defp bind(var, value), do: quote(do: unquote(var) = unquote(value))
end
