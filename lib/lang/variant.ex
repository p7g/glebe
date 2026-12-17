defmodule Lang.Variant do
  @moduledoc """
  The syntax variants under test.

  A variant fixes four choices:

    * `style`: `:braces` (`{ }` blocks, explicit `return`) or `:do_end`
      (blocks closed by `end`, a body's last expression is its value).
    * `calls`: `:methods` (`xs.push(4)`) or `:functions` (`List.push(xs, 4)`).
    * `messages`: `:tuples` (only `(:inc, 5)`) or `:shorthand` (`:inc(5)` too).
    * `tuples`: `:parens` (`(1, 2)`, maps `{"k": v}`) or `:braces` (`{1, 2}`,
      maps `%{"k" => v}`). Only the do/end style uses `:braces`.
  """

  @enforce_keys [:id, :style, :calls, :messages, :tuples]
  defstruct @enforce_keys

  @all (for style <- [:braces, :do_end],
            calls <- [:methods, :functions],
            messages <- [:tuples, :shorthand] do
          %{style: style, calls: calls, messages: messages, tuples: :parens}
        end) ++
         [%{style: :do_end, calls: :functions, messages: :tuples, tuples: :braces}]

  @doc """
  Returns every variant, in a fixed order.
  """
  def all do
    Enum.map(@all, fn fields -> struct!(__MODULE__, Map.put(fields, :id, id(fields))) end)
  end

  @doc """
  Returns the variant whose id is `id`, or raises.
  """
  def fetch!(id), do: Enum.find(all(), &(&1.id == id)) || raise(ArgumentError, "no variant #{id}")

  defp id(%{style: style, calls: calls, messages: messages, tuples: tuples}) do
    [
      style,
      calls,
      if(messages == :shorthand, do: "shorthand"),
      if(tuples == :braces, do: "curly")
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("/")
  end
end
