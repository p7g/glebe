defmodule Glebe.MixProject do
  use Mix.Project

  def project do
    [
      app: :glebe,
      version: "0.1.0",
      elixir: "~> 1.18",
      compilers: [:leex, :yecc] ++ Mix.compilers(),
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    [
      extra_applications: [:logger, :crypto]
    ]
  end

  defp deps do
    []
  end
end
