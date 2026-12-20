defmodule Glebe.TestSymbols do
  @moduledoc false

  @doc """
  Returns two different names of more than 11 characters that
  `Glebe.Ops.symbol_number/1` gives the same number.
  """
  def colliding_names do
    Enum.reduce_while(Stream.iterate(0, &(&1 + 1)), %{}, fn i, seen ->
      name = "a_long_symbol_name_#{i}"
      number = Glebe.Ops.symbol_number(name)

      case seen do
        %{^number => other} -> {:halt, {other, name}}
        _ -> {:cont, Map.put(seen, number, name)}
      end
    end)
  end
end
