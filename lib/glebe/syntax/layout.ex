defmodule Glebe.Syntax.Layout do
  @moduledoc false

  # Turns the lexer's tokens into what the grammar expects.
  #
  # Newlines end statements, except where a statement plainly continues:
  # inside parentheses, brackets and map literals, after an operator or
  # comma, and before a `.` or a keyword that continues the previous block
  # (`else`, `catch`, `finally`). We decide this here rather than in the
  # grammar, because an LALR grammar that allows a newline at each of these
  # places has many conflicts.

  # Tokens after which a newline continues the statement.
  @continues_after ~W"""
  ( [ { , . : = += -= *= /= => + - * / % == != < <= > >= && || ! .. ..=
  is in else try finally
  """a

  # Tokens before which a newline continues the statement.
  @continues_before ~W". else catch finally"a

  # Tokens after which `{` starts a map literal rather than a block. A
  # block's `{` follows a complete expression or a keyword such as `else`;
  # a literal's `{` follows something that expects an expression.
  @literal_after ~W"""
  ( [ { , : = += -= *= /= => + - * / % == != < <= > >= && || ! .. ..=
  return raise in is nl ;
  """a

  # Tokens that can end an expression, after which `:name` is a colon and a
  # name rather than a symbol: `{"a":b}` and `{a:b}`.
  @value_end ~W"ident int float string symbol true false nil this ) ] }"a

  @doc """
  Returns `tokens` laid out for the grammar.
  """
  def run(tokens) do
    tokens
    |> split_symbols([])
    |> newlines([], [])
  end

  defp split_symbols([], acc), do: Enum.reverse(acc)

  defp split_symbols([{:symbol, {line, col} = pos, name} | rest], [prev | _] = acc) do
    if kind(prev) in @value_end do
      split_symbols(rest, [{:ident, {line, col + 1}, name}, {:":", pos} | acc])
    else
      split_symbols(rest, [{:symbol, pos, name} | acc])
    end
  end

  defp split_symbols([token | rest], acc), do: split_symbols(rest, [token | acc])

  # Walk the tokens with a stack of open contexts: :paren, :bracket and
  # :literal drop newlines; :block keeps them.
  defp newlines([], _stack, acc), do: acc |> drop_leading_nl() |> Enum.reverse()

  defp newlines([{:nl, _} = nl | rest], stack, acc) do
    keep? =
      case {stack, acc} do
        {[ctx | _], _} when ctx in [:paren, :bracket, :literal] -> false
        {_, []} -> false
        {_, [prev | _]} -> kind(prev) not in [:nl, :";" | @continues_after]
      end

    keep? = keep? and kind(next_token(rest)) not in @continues_before
    newlines(rest, stack, if(keep?, do: [nl | acc], else: acc))
  end

  defp newlines([token | rest], stack, acc) do
    stack = track(kind(token), stack, acc)
    newlines(rest, stack, [token | acc])
  end

  defp track(:"(", stack, _acc), do: [:paren | stack]
  defp track(:"[", stack, _acc), do: [:bracket | stack]

  defp track(:"{", stack, acc) do
    prev = if acc == [], do: :nl, else: kind(hd(acc))
    [if(prev in @literal_after, do: :literal, else: :block) | stack]
  end

  defp track(close, stack, _acc) when close in [:")", :"]", :"}"], do: pop(stack)
  defp track(_kind, stack, _acc), do: stack

  defp pop([]), do: []
  defp pop([_ | rest]), do: rest

  defp drop_leading_nl([{:nl, _} | rest]), do: drop_leading_nl(rest)
  defp drop_leading_nl(acc), do: acc

  defp next_token([{:nl, _} | rest]), do: next_token(rest)
  defp next_token([token | _]), do: token
  defp next_token([]), do: {:eof, {0, 0}}

  defp kind(token), do: elem(token, 0)
end
