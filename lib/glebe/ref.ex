defmodule Glebe.Ref do
  @moduledoc """
  A reference to an actor, as Elixir code holds it.

  A reference is opaque: Elixir can message it with `Glebe.Runtime.call/4`
  and `Glebe.Runtime.send/3`, and pass it to guest code, but not read its
  fields. Two references are equal when they name the same actor through
  the same gates, so a reference and the control capability of the same
  actor differ, and so do a reference and a narrowed one.
  """

  @enforce_keys [:pid, :gates]
  defstruct [:pid, :gates]

  @type t :: %__MODULE__{}

  @doc """
  Returns nil when a reference with `gates` reaches the handler `name`,
  or else the message of the `no_handler` error its message raises.
  """
  def unreached(gates, name) when is_list(gates) do
    case List.keyfind(gates, :only, 0) do
      nil ->
        nil

      {:only, names} ->
        if name in names,
          do: nil,
          else: "this reference reaches only the handlers #{Enum.join(names, ", ")}, not #{name}"
    end
  end

  @doc """
  Returns the gates a reference made from one with `gates` keeps: its
  revocation tokens and its narrowing, without its facet or control
  token.
  """
  def inherited(gates) when is_list(gates) do
    Enum.reject(gates, &match?({kind, _} when kind in [:facet, :control], &1))
  end

  defimpl Inspect do
    def inspect(%{pid: pid, gates: gates}, _opts) do
      kind = if List.keymember?(gates, :control, 0), do: "control ", else: ""
      "#Glebe.Ref<#{kind}#{:erlang.pid_to_list(pid)}>"
    end
  end
end
