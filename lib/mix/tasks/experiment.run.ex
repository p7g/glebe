defmodule Mix.Tasks.Experiment.Run do
  @shortdoc "Runs variant trials with a model"

  @moduledoc """
  Runs trials and saves each result as JSON under `runs/<run>/`.

      mix experiment.run --run pilot --model claude-haiku-5-5

  Options:

    * `--run` - the run's name (required). A trial whose result file
      exists is skipped, so rerunning a run finishes what's missing.
    * `--model` - the model under test (required).
    * `--variants` - comma-separated variant ids (default: all).
    * `--exercises` - comma-separated exercise ids (default: all).
    * `--reps` - repetitions of each trial (default 1).
    * `--concurrency` - trials at once (default 4).
    * `--effort`, `--judge`, `--attempts` - see `Lang.Harness.trial/4`.
  """

  use Mix.Task

  alias Lang.{Exercises, Harness, Scenario, Variant}

  @switches [
    run: :string,
    model: :string,
    variants: :string,
    exercises: :string,
    reps: :integer,
    concurrency: :integer,
    effort: :string,
    judge: :string,
    attempts: :integer
  ]

  @impl true
  def run(argv) do
    {opts, _, _} = OptionParser.parse(argv, strict: @switches)
    Mix.Task.run("app.start")

    run = opts[:run] || Mix.raise("--run is required")
    model = opts[:model] || Mix.raise("--model is required")
    variants = select(opts[:variants], Variant.all(), & &1.id, &Variant.fetch!/1)

    exercises =
      select(
        opts[:exercises],
        Exercises.all(),
        & &1.id,
        &Exercises.fetch!(String.to_existing_atom(&1))
      )

    trial_opts =
      opts
      |> Keyword.take([:effort, :judge, :attempts])
      |> Keyword.put(:modules, Scenario.modules())

    trials =
      for rep <- 1..(opts[:reps] || 1), v <- variants, e <- exercises do
        {v, e, rep, path(run, model, v, e, rep)}
      end

    todo = Enum.reject(trials, fn {_, _, _, path} -> File.exists?(path) end)
    Mix.shell().info("#{length(todo)} of #{length(trials)} trials to run")

    todo
    |> Task.async_stream(
      fn {v, e, rep, path} ->
        result = Harness.trial(model, v, e, trial_opts) |> Map.put(:rep, rep)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, JSON.encode!(result))
        {v.id, e.id, rep, result}
      end,
      max_concurrency: opts[:concurrency] || 4,
      timeout: :infinity,
      ordered: false
    )
    |> Enum.each(fn {:ok, {v, e, rep, r}} ->
      judged = Map.get(r.judge, "criteria", [])
      held = Enum.count(judged, & &1["holds"])

      Mix.shell().info(
        "#{v} #{e} ##{rep}: #{if r.passed_mechanically, do: "clean", else: "issues"} " <>
          "after #{r.attempts_used}, criteria #{held}/#{length(judged)}" <>
          if(r.judge["error"], do: " (judge: #{r.judge["error"]})", else: "")
      )
    end)
  end

  defp select(nil, all, _id, _fetch), do: all

  defp select(list, _all, _id, fetch),
    do: list |> String.split(",", trim: true) |> Enum.map(fetch)

  defp path(run, model, v, e, rep) do
    Path.join(["runs", run, model, String.replace(v.id, "/", "-"), "#{e.id}-#{rep}.json"])
  end
end
