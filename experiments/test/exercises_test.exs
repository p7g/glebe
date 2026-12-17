defmodule Experiments.ExercisesTest do
  use ExUnit.Case, async: true

  alias Experiments.{Exercises, Scenario}

  setup_all do
    {:ok, modules: Map.new(Scenario.modules(), &{&1.name, &1.body})}
  end

  test "exercise ids are distinct" do
    ids = Enum.map(Exercises.all(), & &1.id)
    assert length(ids) == length(Enum.uniq(ids))
  end

  test "a change names what it requires, and a question requires nothing" do
    for e <- Exercises.all() do
      assert e.criteria != []
      if e.kind == :change, do: assert(e.requires != []), else: assert(e.requires == [])
    end
  end

  test "requirements are checked against the modules", %{modules: modules} do
    assert Exercises.missing(Exercises.fetch!(:digest_retry), modules) == []

    assert Exercises.missing(Exercises.fetch!(:rename_tag), modules) == [
             {"tasks", "TaskList.rename_tag"}
           ]

    assert Exercises.missing(Exercises.fetch!(:rate_limit), modules) ==
             [{"limits", "RateLimit"}, {"limits", "RateLimit.complete"}]
  end

  test "prompts name only identifiers the scenario has or asks for", %{modules: modules} do
    source = modules |> Map.values() |> inspect(limit: :infinity)

    for e <- Exercises.all(), [_, name] <- Regex.scan(~r/`([a-z_A-Z]+)`/, e.prompt) do
      asked = Enum.any?(e.requires, fn {m, n} -> m == name or String.ends_with?(n, name) end)
      assert asked or String.contains?(source, ~s("#{name}")), "#{e.id}: #{name}"
    end
  end
end
