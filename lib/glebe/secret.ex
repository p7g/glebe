defmodule Glebe.Secret do
  @moduledoc """
  A secret as Elixir sees it: a handle to a value that only natives open.

  Guest code holds a secret as an ordinary value. It can keep one in a
  field, pass it in messages and compare it with `==`, but no built-in
  reads its value: `inspect`, `string` and error messages show
  `<secret name>`, and `JSON.encode` refuses it. The struct holds the
  secret's name, the origins it may be sent to, and the ETS table that
  `Glebe.Secrets` keeps its value in. It never holds the value, so no
  heap, packed message, log line or `inspect` of it can show the value.

  `open/1` returns the value while the `Glebe.Secrets` actor that made
  the secret runs. Once its runtime stops, the table is gone and the
  secret opens to nothing.
  """

  alias Glebe.HTTP.Request

  @enforce_keys [:name, :origins, :table]
  defstruct [:name, :origins, :table]

  @type t :: %__MODULE__{name: String.t(), origins: [String.t()], table: :ets.tid()}

  defimpl Inspect do
    def inspect(secret, _opts), do: "#Glebe.Secret<#{secret.name}>"
  end

  @doc """
  Returns `{:ok, value}` with the secret's value, or `{:error, message}`
  when the `Glebe.Secrets` actor that holds it has stopped. The message
  names the secret and never holds its value.
  """
  def open(%__MODULE__{name: name, table: table}) do
    case :ets.lookup(table, name) do
      [{^name, value}] -> {:ok, value}
      [] -> gone(name)
    end
  rescue
    ArgumentError -> gone(name)
  end

  defp gone(name), do: {:error, "the secret #{name} is no longer held: its runtime stopped"}

  @doc """
  Returns true when the secret may be sent to `origin`, an origin as
  `Glebe.HTTP.Request.origin/1` returns it.
  """
  def bound?(%__MODULE__{origins: origins}, origin),
    do: Request.origin_text(origin) in origins
end
