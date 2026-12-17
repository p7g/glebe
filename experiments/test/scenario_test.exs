defmodule Experiments.ScenarioTest do
  use ExUnit.Case, async: true

  alias Experiments.{Check, Scenario, Variant}

  test "both scenarios have the same modules" do
    for variant <- [Variant.fetch!("braces/functions"), Variant.fetch!("braces/methods/this")] do
      names = variant |> Scenario.modules() |> Enum.map(& &1.name)
      assert names == ["app", "digest", "gateway", "tasks"]
    end
  end

  for variant <- Variant.all() do
    @variant variant
    test "#{variant.id} renders the scenario without issues" do
      modules = Scenario.modules(@variant)
      exports = Scenario.exports(modules)

      for {name, source} <- Scenario.render(modules, @variant) do
        %{issues: issues, forms: forms} = Check.run(source, @variant, modules: exports)
        assert issues == [], "#{name}:\n#{inspect(issues, pretty: true)}\n\n#{source}"
        assert Experiments.Syntax.Forms.mixed(forms) == [], "#{name}: #{inspect(forms)}"
      end
    end
  end
end
