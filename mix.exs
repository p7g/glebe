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
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    [
      extra_applications: [:logger, :crypto, :ssl],
      mod: {Glebe.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    []
  end
end
