defmodule Glebe.Bytes do
  @moduledoc """
  A Glebe bytes value as Elixir sees it: `data` is a binary of any bytes.

  A Glebe string is always UTF-8, so a native actor that reads a socket or
  a file of unknown content hands the guest `%Glebe.Bytes{}` instead. The
  binary isn't copied on the way in or out.
  """
  defstruct data: ""
end
