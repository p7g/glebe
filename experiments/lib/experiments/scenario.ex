defmodule Experiments.Scenario do
  @moduledoc """
  The scenario code models read and change.

  The scenario is a set of modules in `scenario/`, written once in the
  canonical variant (`braces/functions`). Each module's name is its file
  name without the `.src` extension, and other modules import it by that
  name.

  Variants whose actors declare fields and are set up by an `initialize`
  handler (state `:this`) read the same application from
  `scenario_fields/`, because no conversion turns code that runs in an
  actor's body into a handler.
  """

  alias Experiments.{Check, Print, Syntax, Variant}

  @dir Path.expand("../../scenario", __DIR__)
  @fields_dir Path.expand("../../scenario_fields", __DIR__)
  @canonical "braces/functions"

  @doc """
  Returns the scenario's modules, sorted by name, from `dir` or for a
  variant. Each is a map with
  `:name`, `:body` (its syntax tree) and `:blank_lines`. Raises if a module
  doesn't parse.
  """
  def modules(dir \\ @dir)

  def modules(%Variant{state: :this}), do: modules(@fields_dir)
  def modules(%Variant{}), do: modules(@dir)

  def modules(dir) do
    for path <- dir |> Path.join("*.src") |> Path.wildcard() |> Enum.sort() do
      source = File.read!(path)

      case Syntax.parse(source, Variant.fetch!(@canonical).style) do
        {:ok, body} ->
          %{
            name: Path.basename(path, ".src"),
            body: body,
            blank_lines: Syntax.blank_lines(source)
          }

        {:error, e} ->
          raise "#{path}:#{e.line}: #{e.message}"
      end
    end
  end

  @doc """
  Returns what each module exports, keyed by import path, in the form the
  checker's `:modules` option takes.
  """
  def exports(modules), do: Map.new(modules, &{&1.name, Check.exports(&1.body)})

  @doc """
  Returns each module's source in `variant`, as `{name, source}` pairs.
  """
  def render(modules, variant) do
    Enum.map(modules, &{&1.name, Print.render(&1.body, variant, blank_lines: &1.blank_lines)})
  end
end
