defmodule Experiments.Syntax.Forms do
  @moduledoc """
  Counts which of several interchangeable forms a source uses.

  While we find out what models write, the parsers accept some forms
  interchangeably: `&&` and `and`, `//` and `#` comments, `:` and `=>` in
  maps, and a few more. The real language will accept one form per group.
  """

  @header_words ~w(if elsif while for def actor on try)a

  @doc """
  Returns, for each group of interchangeable forms that `source` uses, a map
  from each form to the number of times it occurs. Works on any source,
  including one that doesn't parse.
  """
  def count(source, style) do
    {:ok, tokens, _} = source |> String.to_charlist() |> :experiments_lexer.string()
    kinds = Enum.map(tokens, &elem(&1, 0))

    groups = %{
      and: %{"&&" => n(kinds, :&&), "and" => n(kinds, :and)},
      or: %{"||" => n(kinds, :||), "or" => n(kinds, :or)},
      not: %{"!" => n(kinds, :!), "not" => n(kinds, :not)},
      comment: %{
        "//" => Enum.count(tokens, &match?({:comment, _, {"//", _}}, &1)),
        "#" => Enum.count(tokens, &match?({:comment, _, {"#", _}}, &1))
      },
      map_entry: %{
        ":" => n(kinds, :":"),
        "=>" => n(kinds, :"=>") - lambda_arrows(tokens, style)
      },
      line_end: %{";" => semicolon_line_ends(kinds)}
    }

    groups
    |> Map.merge(style_groups(kinds, style))
    |> Enum.map(fn {group, forms} -> {group, Map.reject(forms, fn {_, k} -> k == 0 end)} end)
    |> Enum.reject(fn {_, forms} -> forms == %{} end)
    |> Map.new()
  end

  @doc """
  Returns the groups in `counts` (from `count/2`) where more than one form
  occurs.
  """
  def mixed(counts), do: for({group, forms} <- counts, map_size(forms) > 1, do: group)

  defp style_groups(kinds, :do_end) do
    headers = Enum.count(kinds, &(&1 in @header_words))
    with_do = n(kinds, :do)

    %{
      header_end: %{"do" => with_do, "newline" => max(headers - with_do, 0)},
      lambda_params: lambda_params(kinds)
    }
  end

  defp style_groups(_kinds, :braces), do: %{}

  defp n(kinds, kind), do: Enum.count(kinds, &(&1 == kind))

  # Counts `;` used to end a line, as in JavaScript. A `;` between two
  # statements on one line is the only way to write that, so it isn't a
  # choice between forms.
  defp semicolon_line_ends(kinds) do
    kinds
    |> Enum.reject(&(&1 == :comment))
    |> Enum.chunk_every(2, 1, [:eof])
    |> Enum.count(fn [kind, next] -> kind == :";" and next in [:nl, :eof] end)
  end

  # In the braces style, `fn(x) => x` also uses `=>`. Count the `=>` that
  # directly follow a `fn`'s parameter list.
  defp lambda_arrows(_tokens, :do_end), do: 0

  defp lambda_arrows(tokens, :braces) do
    {count, _stack, _closed_fn_params?, _prev} =
      Enum.reduce(tokens, {0, [], false, nil}, fn token, {count, stack, closed_fn?, prev} ->
        case elem(token, 0) do
          :"(" -> {count, [prev == :fn | stack], false, :"("}
          :")" -> {count, Enum.drop(stack, 1), List.first(stack, false), :")"}
          :"=>" when closed_fn? -> {count + 1, stack, false, :"=>"}
          kind -> {count, stack, false, kind}
        end
      end)

    count
  end

  # `fn(x) ->` and `fn x ->` are both accepted in the do/end style.
  defp lambda_params(kinds) do
    kinds
    |> Enum.chunk_every(2, 1, [:eof])
    |> Enum.reduce(%{"fn(x)" => 0, "fn x" => 0}, fn
      [:fn, :"("], acc -> Map.update!(acc, "fn(x)", &(&1 + 1))
      [:fn, :ident], acc -> Map.update!(acc, "fn x", &(&1 + 1))
      _, acc -> acc
    end)
  end
end
