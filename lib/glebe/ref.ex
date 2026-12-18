defmodule Glebe.Ref do
  @moduledoc """
  A reference to an actor, as Elixir code holds it.

  A reference is opaque: Elixir can message it with `Glebe.Runtime.call/4`
  and `Glebe.Runtime.send/3`, and pass it to guest code, but not read its
  fields. Two references are equal when they name the same actor through
  the same gates, so a reference and the control capability of the same
  actor differ.
  """

  @enforce_keys [:pid, :gates]
  defstruct [:pid, :gates]

  @type t :: %__MODULE__{}

  defimpl Inspect do
    def inspect(%{pid: pid, gates: gates}, _opts) do
      kind = if List.keymember?(gates, :control, 0), do: "control ", else: ""
      "#Glebe.Ref<#{kind}#{:erlang.pid_to_list(pid)}>"
    end
  end
end
