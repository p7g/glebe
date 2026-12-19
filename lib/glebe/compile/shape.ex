defmodule Glebe.Compile.Shape do
  @moduledoc false
  # The argument lists of the closures `Glebe.Compile` builds, as macros,
  # so the number of locals passed as separate arguments is set in one
  # place.
  #
  # An expression closure takes the locals: `@regs` values, then one tuple
  # holding the locals that didn't get an argument of their own. A
  # statement closure takes the fuel count `f` before the locals and `k`
  # after them. `Glebe.Compile` describes `f` and `k`.
  #
  # A local's slot says where it is: `{:reg, j}` for argument `j`, counted
  # from 0, or `{:over, i}` for element `i` of the tuple, counted from 1.

  @regs 6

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

  @doc "Expands to an expression closure with the body `body`."
  defmacro ex(do: body) do
    quote generated: true do
      fn unquote_splicing(locals()) -> unquote(body) end
    end
  end

  @doc """
  Expands to a statement closure with the body `body`, which can read `f`
  and `k`.
  """
  defmacro st(do: body) do
    quote generated: true do
      fn unquote(fuel()), unquote_splicing(locals()), unquote(rest()) ->
        _ = unquote(fuel())
        _ = unquote(rest())
        unquote(body)
      end
    end
  end

  @doc """
  Expands to a statement closure that takes one more argument, matched
  against the pattern `arg`.
  """
  defmacro st(arg, do: body) do
    quote generated: true do
      fn unquote(fuel()), unquote_splicing(locals()), unquote(rest()), unquote(arg) ->
        _ = unquote(fuel())
        _ = unquote(rest())
        unquote(body)
      end
    end
  end

  @doc "Expands to a call of the expression closure `fun` with the locals."
  defmacro ev(fun) do
    quote do
      unquote(fun).(unquote_splicing(locals()))
    end
  end

  @doc """
  Expands to the values of the expression closures in `funs`, a list, in
  order.
  """
  defmacro ev_all(funs) do
    quote do
      unquote(__MODULE__).eval_all(unquote(funs), unquote_splicing(locals()))
    end
  end

  @doc """
  Expands to a call of the statement closure `next` with the fuel count
  `f`, the locals and `k`.
  """
  defmacro go(next, f) do
    quote do
      unquote(next).(unquote(f), unquote_splicing(locals()), unquote(rest()))
    end
  end

  @doc "As `go/2`, passing `k` in place of the closure's own."
  defmacro go(next, f, k) do
    quote do
      unquote(next).(unquote(f), unquote_splicing(locals()), unquote(k))
    end
  end

  @doc "As `go/3`, for a statement closure that takes the extra argument `arg`."
  defmacro go(next, f, k, arg) do
    quote do
      unquote(next).(unquote(f), unquote_splicing(locals()), unquote(k), unquote(arg))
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

  defp clause(pattern, body), do: {:->, [], [[pattern], body]}

  defp rewrite(body, read, write) do
    Macro.prewalk(body, fn
      {:get_slot, _, []} -> read
      {:put_slot, _, [value]} -> write.(value)
      other -> other
    end)
  end

  @doc """
  Expands to an expression closure with the body `body`, in which `a` is
  the value of the operand `operand`: `{:reg, j}` for the local in
  argument `j`, `{:const, value}`, or `{:expr, closure}`. Reading a local
  or a constant in the closure itself saves a call, and most operands are
  one or the other.
  """
  defmacro unary(operand, do: body) do
    a = Macro.var(:a, nil)
    x = Macro.var(:x, __MODULE__)

    clauses =
      for kind <- kinds() do
        clause(
          pattern(kind, x),
          quote generated: true do
            fn unquote_splicing(locals()) ->
              unquote(a) = unquote(read(kind, x))
              unquote(body)
            end
          end
        )
      end

    quote generated: true do
      case unquote(operand) do
        unquote(clauses)
      end
    end
  end

  @doc "As `unary/2` for two operands, whose values are `a` and `b`."
  defmacro binary(left, right, do: body) do
    a = Macro.var(:a, nil)
    b = Macro.var(:b, nil)
    x = Macro.var(:x, __MODULE__)
    y = Macro.var(:y, __MODULE__)

    clauses =
      for l <- kinds(), r <- kinds() do
        clause(
          {pattern(l, x), pattern(r, y)},
          quote generated: true do
            fn unquote_splicing(locals()) ->
              unquote(a) = unquote(read(l, x))
              unquote(b) = unquote(read(r, y))
              unquote(body)
            end
          end
        )
      end

    quote generated: true do
      case {unquote(left), unquote(right)} do
        unquote(clauses)
      end
    end
  end

  defp kinds, do: Enum.map(0..(@regs - 1), &{:reg, &1}) ++ [:const, :expr]

  defp pattern({:reg, j}, _var), do: {:reg, j}
  defp pattern(kind, var), do: {kind, var}

  defp read({:reg, j}, _var), do: reg(j)
  defp read(:const, var), do: var
  defp read(:expr, var), do: quote(do: unquote(var).(unquote_splicing(locals())))

  args = Macro.generate_arguments(@regs + 1, __MODULE__)
  ignored = Enum.map(args, fn _ -> quote(do: _) end)

  @doc false
  def eval_all([fun | funs], unquote_splicing(args)) do
    value = fun.(unquote_splicing(args))
    [value | eval_all(funs, unquote_splicing(args))]
  end

  def eval_all([], unquote_splicing(ignored)), do: []
end
