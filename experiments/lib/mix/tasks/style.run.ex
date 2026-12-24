defmodule Mix.Tasks.Style.Run do
  @shortdoc "Runs trials of the style experiment"

  @moduledoc """
  Runs trials and saves each one as JSON under `style/runs/`.

      mix style.run A/jobs/1 B/jobs/1 B/desk-actor/1

  A trial that is saved already is skipped. Every reply counts towards
  a budget of #{40} for all runs together, and nothing is sent past it.
  The first error stops the trials that haven't started, since it is
  usually a usage limit.
  """

  use Mix.Task

  alias Experiments.Style.{Runner, Tasks}

  @budget 40
  @model "claude-opus-5-6"
  @effort "medium"

  @impl true
  def run(names) do
    Mix.Task.run("app.start")
    used = :counters.new(1, [:atomics])
    stopped = :atomics.new(1, [])

    for path <- Path.wildcard(Path.join(runs(), "*.json")) do
      trial = path |> File.read!() |> JSON.decode!()
      :counters.add(used, 1, length(trial["replies"]))
    end

    lock = {:style_budget, self()}

    take = fn ->
      :global.trans({lock, self()}, fn ->
        ok = :counters.get(used, 1) < @budget
        if ok, do: :counters.add(used, 1, 1)
        ok
      end)
    end

    names
    |> Enum.reject(&File.exists?(path(&1)))
    |> Task.async_stream(
      fn name ->
        [version, task, _rep] = String.split(name, "/")

        with 0 <- :atomics.get(stopped, 1),
             {:ok, trial} <- Runner.trial(version, task, @model, @effort, take) do
          File.mkdir_p!(runs())
          File.write!(path(name), JSON.encode!(trial))
          "#{name}: #{length(trial.replies)} replies"
        else
          1 ->
            "#{name}: not started"

          {:error, reason} ->
            :atomics.put(stopped, 1, 1)
            "#{name}: #{reason}"
        end
      end,
      max_concurrency: 6,
      timeout: :infinity,
      ordered: false
    )
    |> Enum.each(fn {:ok, line} -> Mix.shell().info(line) end)

    Mix.shell().info("#{:counters.get(used, 1)} of #{@budget} replies used")
  end

  defp runs, do: Path.join(Tasks.root(), "runs")
  defp path(name), do: Path.join(runs(), String.replace(name, "/", "-") <> ".json")
end
