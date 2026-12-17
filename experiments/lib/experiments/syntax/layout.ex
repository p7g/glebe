defmodule Experiments.Syntax.Layout do
  @moduledoc false

  # Turns the lexer's tokens into what a block style's grammar expects.
  #
  # Newlines end statements, except where a statement plainly continues: inside
  # parentheses, brackets and literals, after an operator or comma, and before
  # a `.` or a keyword that continues the previous block (`else`, `catch`).
  # We decide this here rather than in the grammars, because an LALR grammar
  # that allows a newline at each of these places has many conflicts.

  # Tokens after which a newline continues the statement.
  @continues_after ~W"""
  ( [ { %{ , . : = += -= *= /= => -> + - * / % == != < <= > >= && || ! .. ..= |>
  and or not is in do else try finally
  """a

  # Tokens before which a newline continues the statement.
  @continues_before ~W". |> else elsif catch finally"a

  # Tokens after which `{` starts a literal rather than a block, in the braces
  # style. A block's `{` follows a complete expression or a keyword such as
  # `else`; a literal's `{` follows something that expects an expression.
  @literal_after ~W"""
  ( [ { %{ , : = += -= *= /= => -> + - * / % == != < <= > >= && || ! .. ..= |>
  return raise in not and or is nl ;
  """a

  # Keywords that open a block closed by `end`, in the do/end style.
  @end_openers ~W"if while for def fn actor on try"a

  # Keywords only the do/end style uses.
  @do_end_words ~W"do end def elsif"a

  # Tokens that can end an expression, after which `:name` is a colon and a
  # name rather than a symbol: `{"a":b}` and `{a:b}`.
  @value_end ~W"ident int float string symbol true false nil ) ] }"a

  @doc """
  Returns `tokens` laid out for `style`, which is `:braces` or `:do_end`.
  """
  def run(tokens, style) do
    tokens
    |> own_line_comments(nil, [])
    |> Enum.flat_map(&words_for(&1, style))
    |> split_symbols([])
    |> newlines(style, [], [])
  end

  # Keeps comments that start their own line, which the grammars accept as
  # statements, and drops comments that follow code on the same line.
  defp own_line_comments([], _prev_line, acc), do: Enum.reverse(acc)

  defp own_line_comments([{:comment, line, _} = c | rest], prev_line, acc) do
    acc = if prev_line == nil or prev_line < line, do: [c | acc], else: acc
    own_line_comments(rest, prev_line, acc)
  end

  defp own_line_comments([token | rest], _prev_line, acc),
    do: own_line_comments(rest, line_of(token), [token | acc])

  defp line_of(token), do: elem(token, 1)

  defp words_for({word, line}, :braces) when word in @do_end_words,
    do: [{:ident, line, Atom.to_string(word)}]

  defp words_for(token, _style), do: [token]

  defp split_symbols([], acc), do: Enum.reverse(acc)

  defp split_symbols([{:symbol, line, name} | rest], [prev | _] = acc) do
    if kind(prev) in @value_end do
      split_symbols(rest, [{:ident, line, name}, {:":", line} | acc])
    else
      split_symbols(rest, [{:symbol, line, name} | acc])
    end
  end

  defp split_symbols([token | rest], acc), do: split_symbols(rest, [token | acc])

  # Walk the tokens with a stack of open contexts: :paren, :bracket and
  # :literal drop newlines; :block keeps them.
  defp newlines([], _style, _stack, acc), do: acc |> drop_leading_nl() |> Enum.reverse()

  defp newlines([{:nl, _} = nl | rest], style, stack, acc) do
    keep? =
      case {stack, acc} do
        {[ctx | _], _} when ctx in [:paren, :bracket, :literal] -> false
        {_, []} -> false
        {_, [prev | _]} -> kind(prev) not in [:nl, :";" | @continues_after]
      end

    keep? = keep? and kind(next_token(rest)) not in @continues_before
    newlines(rest, style, stack, if(keep?, do: [nl | acc], else: acc))
  end

  # A comment inside brackets or a literal isn't a statement; drop it.
  defp newlines([{:comment, _, _} | rest], style, [ctx | _] = stack, acc)
       when ctx in [:paren, :bracket, :literal],
       do: newlines(rest, style, stack, acc)

  defp newlines([token | rest], style, stack, acc) do
    stack = track(kind(token), style, stack, acc)
    newlines(rest, style, stack, [token | acc])
  end

  defp track(:"(", _style, stack, _acc), do: [:paren | stack]
  defp track(:"[", _style, stack, _acc), do: [:bracket | stack]
  defp track(:"%{", _style, stack, _acc), do: [:literal | stack]
  defp track(:"{", :do_end, stack, _acc), do: [:literal | stack]

  defp track(:"{", :braces, stack, acc) do
    prev = if acc == [], do: :nl, else: kind(hd(acc))
    [if(prev in @literal_after, do: :literal, else: :block) | stack]
  end

  defp track(close, _style, stack, _acc) when close in [:")", :"]", :"}"], do: pop(stack)
  defp track(word, :do_end, stack, _acc) when word in @end_openers, do: [:block | stack]
  defp track(:end, :do_end, stack, _acc), do: pop(stack)
  defp track(_kind, _style, stack, _acc), do: stack

  defp pop([]), do: []
  defp pop([_ | rest]), do: rest

  defp drop_leading_nl([{:nl, _} | rest]), do: drop_leading_nl(rest)
  defp drop_leading_nl(acc), do: acc

  defp next_token([{:nl, _} | rest]), do: next_token(rest)
  defp next_token([token | _]), do: token
  defp next_token([]), do: {:eof, 0}

  defp kind(token), do: elem(token, 0)
end
