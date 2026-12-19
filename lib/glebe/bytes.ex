defmodule Glebe.Bytes do
  @moduledoc """
  A Glebe bytes value as Elixir sees it: `data` is a binary of any bytes.

  A Glebe string is always UTF-8, so `Glebe.Value.from_elixir/2` refuses
  a binary that isn't. A native actor that reads a socket, or a file or
  response of unknown content, replies with `%Glebe.Bytes{data: binary}`
  instead, and guest code gets a bytes value. A bytes value the guest
  sends arrives as `%Glebe.Bytes{}` the same way.

  The binary crosses in both directions without a copy, except that a
  binary cut from a larger one is copied to its own bytes when it leaves
  an actor (see `Glebe.Value.pack/4`).
  """

  @typedoc "A bytes value."
  @type t :: %__MODULE__{data: binary}

  defstruct data: ""
end
