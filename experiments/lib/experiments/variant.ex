defmodule Experiments.Variant do
  @moduledoc """
  The syntax variants under test.

  A variant fixes five choices:

    * `style`: `:braces` (`{ }` blocks, explicit `return`) or `:do_end`
      (blocks closed by `end`, a body's last expression is its value).
    * `calls`: `:methods` (`xs.push(4)`) or `:functions` (`List.push(xs, 4)`).
    * `messages`: `:tuples` (only `(:inc, 5)`) or `:shorthand` (`:inc(5)` too).
    * `tuples`: `:parens` (`(1, 2)`, maps `{"k": v}`) or `:braces` (`{1, 2}`,
      maps `%{"k" => v}`). Only the do/end style uses `:braces`.
    * `state`: how an actor's state is written. `:let` declares it with
      `let` in the actor's body, and handlers see the actor's parameters.
      `:ivars` writes it `@count`, as Ruby does, and locals need no `let`.
      `:self` writes it `self.count`. With `:ivars` and `:self`, state is
      what the body assigns, and handlers see neither the parameters nor
      the body's locals.
  """

  @enforce_keys [:id, :style, :calls, :messages, :tuples, :state]
  defstruct @enforce_keys

  @base %{tuples: :parens, state: :let}

  @all (for style <- [:braces, :do_end],
            calls <- [:methods, :functions],
            messages <- [:tuples, :shorthand] do
          Map.merge(@base, %{style: style, calls: calls, messages: messages})
        end) ++
         [
           Map.merge(@base, %{
             style: :do_end,
             calls: :functions,
             messages: :tuples,
             tuples: :braces
           }),
           Map.merge(@base, %{style: :do_end, calls: :methods, messages: :tuples, state: :ivars}),
           Map.merge(@base, %{style: :braces, calls: :methods, messages: :tuples, state: :self}),
           Map.merge(@base, %{style: :braces, calls: :methods, messages: :tuples, state: :this})
         ]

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

  defp id(fields) do
    [
      fields.style,
      fields.calls,
      if(fields.messages == :shorthand, do: "shorthand"),
      if(fields.tuples == :braces, do: "curly"),
      if(fields.state != :let, do: fields.state)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("/")
  end
end
