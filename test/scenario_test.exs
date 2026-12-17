defmodule Lang.ScenarioTest do
  use ExUnit.Case, async: true

  alias Lang.{Check, Scenario, Variant}

  setup_all do
    modules = Scenario.modules()
    {:ok, modules: modules, exports: Scenario.exports(modules)}
  end

  test "the scenario has its modules", %{modules: modules} do
    assert Enum.map(modules, & &1.name) == ["app", "digest", "gateway", "tasks"]
  end

  for variant <- Variant.all() do
    @variant variant
    test "#{variant.id} renders the scenario without issues", ctx do
      for {name, source} <- Scenario.render(ctx.modules, @variant) do
        %{issues: issues, forms: forms} = Check.run(source, @variant, modules: ctx.exports)
        assert issues == [], "#{name}:\n#{inspect(issues, pretty: true)}\n\n#{source}"
        assert Lang.Syntax.Forms.mixed(forms) == [], "#{name}: #{inspect(forms)}"
      end
    end
  end
end
