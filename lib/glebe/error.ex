defmodule Glebe.Error do
  @moduledoc """
  Raises language errors from Elixir code.

  A language error is thrown as `{:glebe_error, kind, message}`, where `kind`
  is an atom such as `:type` and `message` a string. Using `throw` rather
  than an Elixir exception means an exception from a bug in the library is
  never mistaken for an error the program raised. The interpreter catches
  the throw at the end of the turn, or at a `try` in the program, and turns
  it into an error map.
  """

  @doc """
  Throws a language error of `kind` with `message`. Never returns.
  """
  @spec raise_error(atom, String.t()) :: no_return
  def raise_error(kind, message), do: throw({:glebe_error, kind, message})
end
