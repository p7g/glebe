defmodule Experiments.PrintTest do
  use ExUnit.Case, async: true

  alias Experiments.{Print, Syntax, Variant}

  @canonical """
  // Counts events per tag.
  import "store" as Store

  actor Counter(limit) {
    let counts = {}
    let total = 0

    on add(tag, n) {
      if total + n > limit && !Map.has(counts, tag) {
        raise (:over_limit, limit)
      }
      counts[tag] = Map.get(counts, tag, 0) + n
      total += n
      return total
    }

    on top(k) {
      let pairs = List.sort(Map.items(counts), fn(p) => -p[1])
      return List.slice(pairs, 0, k)
    }
  }

  fn classify(x) {
    if x < 0 {
      return :negative
    } else if x == 0 {
      return :zero
    }
    return :positive
  }

  fn run(store) {
    let c = spawn(Counter, 100)
    for tag, n in [("a", 1), ("b", 2)] {
      call(c, (:add, tag, n))
    }
    send(c, (:reset,))
    try {
      let s = String.upper("x" + "y")
      return (s, 1..=3, [1, 2][0])
    } catch e {
      // Fall back to an empty result.
      return ()
    } finally {
      send(store, (:flush,))
    }
  }

  fn each(xs, f) {
    let i = 0
    while i < List.len(xs) || false {
      f(xs[i])
      i += 1
    }
  }

  fn apply_all(xs) {
    return List.map(xs, fn(x) {
      let y = x * (x - 1)
      return y % 7
    })
  }
  """

  defp canonical do
    {:ok, body} = Syntax.parse(@canonical, :braces)
    body
  end

  for variant <- Variant.all() do
    @variant variant
    test "#{variant.id} parses back to the converted tree" do
      rendered = Print.render(canonical(), @variant)

      case Syntax.parse(rendered, @variant.style) do
        {:ok, reparsed} ->
          expected = Print.convert(canonical(), @variant)
          assert normalize(reparsed, @variant) == normalize(expected, @variant), rendered

        {:error, error} ->
          flunk("#{inspect(error)}\n\n#{rendered}")
      end
    end

    test "#{variant.id} uses one form per group" do
      rendered = Print.render(canonical(), @variant)
      assert Experiments.Syntax.Forms.mixed(Experiments.Syntax.Forms.count(rendered, @variant.style)) == []
    end

    test "#{variant.id} prints its own output unchanged" do
      rendered = Print.render(canonical(), @variant)
      {:ok, reparsed} = Syntax.parse(rendered, @variant.style)

      assert Print.print(reparsed, @variant, blank_lines: Syntax.blank_lines(rendered)) ==
               rendered
    end
  end

  test "the methods variant in braces looks like JS" do
    rendered = Print.render(canonical(), Variant.fetch!("braces/methods/shorthand"))
    assert rendered =~ "let pairs = counts.items().sort(fn(p) => -p[1])"
    assert rendered =~ "call(c, :add(tag, n))"
    assert rendered =~ "send(c, :reset())"
    assert rendered =~ "// Fall back"
  end

  test "the do/end variants look like Ruby and Elixir" do
    ruby = Print.render(canonical(), Variant.fetch!("do_end/methods"))
    assert ruby =~ "\ndef classify(x)\n  if x < 0\n    return :negative\n  elsif x == 0\n"
    assert ruby =~ "counts.items().sort(fn(p) -> -p[1] end)"
    assert ruby =~ "not counts.has(tag)"

    elixir = Print.render(canonical(), Variant.fetch!("do_end/functions/curly"))
    assert elixir =~ "def classify(x) do\n"
    assert elixir =~ "List.sort(Map.items(counts), fn p -> -p[1] end)"
    assert elixir =~ "let counts = %{}"
    assert elixir =~ "call(c, {:add, tag, n})"
    assert elixir =~ "# Fall back"
    assert elixir =~ "  try do\n"
    assert ruby =~ "  try\n"
  end

  test "a tail return becomes the last expression only in the do/end style" do
    braces = Print.render(canonical(), Variant.fetch!("braces/functions"))
    do_end = Print.render(canonical(), Variant.fetch!("do_end/functions"))
    assert braces =~ "    return total\n"
    assert do_end =~ "    total\n"
    assert do_end =~ "\n  :positive\nend"
    # A return that isn't in tail position stays.
    assert do_end =~ "    return :negative"
  end

  # Zeroes line numbers, and gives forms the parsers can't tell apart one
  # spelling: `{ }` in the do/end style is a map or a tuple by variant, and
  # `and`, `or` and `not` are the same operators as `&&`, `||` and `!`.
  defp normalize(tree, variant) do
    walk(tree, fn
      {:brace, l, items} ->
        if variant.tuples == :braces,
          do: {:tuple, l, items},
          else: {:map, l, items}

      {:binop, l, :&&, a, b} ->
        {:binop, l, :and, a, b}

      {:binop, l, :||, a, b} ->
        {:binop, l, :or, a, b}

      {:unop, l, :!, x} ->
        {:unop, l, :not, x}

      node ->
        node
    end)
  end

  defp walk(list, f) when is_list(list), do: Enum.map(list, &walk(&1, f))

  defp walk(tuple, f) when is_tuple(tuple) do
    mapped = tuple |> Tuple.to_list() |> Enum.map(&walk(&1, f)) |> List.to_tuple()

    if tuple_size(mapped) >= 2 and is_atom(elem(mapped, 0)) and is_integer(elem(mapped, 1)),
      do: f.(put_elem(mapped, 1, 0)),
      else: mapped
  end

  defp walk(other, _f), do: other
end
