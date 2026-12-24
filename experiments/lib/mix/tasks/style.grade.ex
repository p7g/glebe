defmodule Mix.Tasks.Style.Grade do
  @shortdoc "Grades the saved trials of the style experiment"

  @moduledoc """
  Grades every trial under `style/runs/`, writes the grades to
  `style/grades.json`, and prints a line for each.
  """

  use Mix.Task

  alias Experiments.Style.{Runner, Tasks}

  @impl true
  def run(_argv) do
    Mix.Task.run("app.start")

    grades =
      Path.wildcard(Path.join([Tasks.root(), "runs", "*.json"]))
      |> Task.async_stream(
        fn path ->
          grade = path |> File.read!() |> JSON.decode!() |> Runner.grade()
          Map.put(grade, :trial, Path.basename(path, ".json"))
        end,
        max_concurrency: 4,
        timeout: 120_000
      )
      |> Enum.map(fn {:ok, grade} -> grade end)

    File.write!(Path.join(Tasks.root(), "grades.json"), JSON.encode!(grades))

    for g <- grades do
      m = g.measures || %{}
      passed = Enum.count(g.checks, & &1.passed)

      Mix.shell().info(
        "#{String.pad_trailing(g.trial, 16)} replies #{g.replies} checks #{passed}/#{length(g.checks)} " <>
          "gained #{inspect(g.actors_gained)} | mods #{m[:modules]} actors #{m[:actors]} " <>
          "fns out/helpers/handlers #{m[:functions_outside]}/#{m[:helpers]}/#{m[:handlers]} " <>
          "share out #{m[:share_outside]} rec out/in #{m[:record_functions_outside]}/#{m[:record_functions_inside]} " <>
          "recmods #{m[:record_modules]} get #{m[:map_get_own]} late #{length(m[:late_keys] || [])} " <>
          "raw #{m[:raw]} wrapped #{m[:wrapped]} used #{m[:wrapper_calls]}"
      )

      for c <- g.checks, not c.passed, do: Mix.shell().info("    #{c.name}: #{c.reason}")
      for p <- g.first_problems, do: Mix.shell().info("    first reply: #{p}")
    end
  end
end
