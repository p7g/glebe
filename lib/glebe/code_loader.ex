defmodule Glebe.CodeLoader do
  @moduledoc """
  A native actor that loads code for guest code without moving the
  registry's names.

      {:ok, code} = Glebe.CodeLoader.start(rt)

  A load works as `Glebe.Code.load/3` with `register: false`. Each load
  adds to the code store until no value refers to the new versions, so
  a host may limit who can load.
  """

  use Glebe.Native,
    path: "glebe/code",
    doc: """
    Loads code without registering it: the registry's names don't move.
    Guest code reaches it through the functions of the library module
    glebe/code.
    """,
    handlers: [
      {"load(sources)", "Loads code; see `Code.load`."}
    ]

  alias Glebe.{Code, Native, Registry}

  @doc "Starts a code loader for the runtime `rt`. Returns what `Glebe.Native.start/3` returns."
  def start(rt), do: Native.start(rt, __MODULE__, runtime: rt)

  @impl Native
  def init(opts), do: {:ok, %{runtime: Keyword.fetch!(opts, :runtime)}}

  @impl Native
  def references(_state), do: nil

  @impl Native
  def handle_message({:load, sources}, _from, state),
    do: Registry.load(sources, state.runtime, false, state)

  def handle_message(_message, _from, state),
    do:
      {:error, %{"kind" => "no_handler", "message" => "a code loader takes (:load, sources)"},
       state}

  @impl Native
  def handle_info({:glebe_release, versions}, state) do
    Code.release(versions)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}
end
