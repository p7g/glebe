defmodule Glebe.MixProject do
  use Mix.Project

  def project do
    [
      app: :glebe,
      version: "0.1.0",
      elixir: "~> 1.18",
      compilers: [:leex, :yecc] ++ Mix.compilers(),
      # Track columns. Glebe.Syntax converts them to characters, assuming a
      # tab size of 1.
      leex_options: [error_location: :column, tab_size: 1],
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    [
      extra_applications: [:logger, :crypto],
      mod: {Glebe.Application, []}
    ]
  end

  defp deps do
    []
  end
end
