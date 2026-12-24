defmodule Mix.Tasks.Style.Judge do
  @shortdoc "Judges the saved answers of the style experiment"

  @moduledoc """
  Has a model describe the final program of every trial under
  `style/runs/`, and writes the answers to `style/judged.json`. Trials
  judged already are skipped.
  """

  use Mix.Task

  alias Experiments.Style.{Judge, Runner, Tasks}

  @model "claude-sonnet-5-6"

  @impl true
  def run(_argv) do
    Mix.Task.run("app.start")
    file = Path.join(Tasks.root(), "judged.json")
    judged = if File.exists?(file), do: file |> File.read!() |> JSON.decode!(), else: %{}

    new =
      Path.wildcard(Path.join([Tasks.root(), "runs", "*.json"]))
      |> Enum.reject(&Map.has_key?(judged, Path.basename(&1, ".json")))
      |> Task.async_stream(
        fn path ->
          trial = path |> File.read!() |> JSON.decode!()
          text = Enum.find_value(Enum.reverse(trial["replies"]), & &1["text"])
          program = Runner.program(trial["version"], trial["task"], text)
          {Path.basename(path, ".json"), Judge.run(@model, program)}
        end,
        max_concurrency: 6,
        timeout: :infinity
      )
      |> Enum.flat_map(fn
        {:ok, {name, {:ok, answers}}} ->
          [{name, answers}]

        {:ok, {name, {:error, reason}}} ->
          Mix.shell().info("#{name}: #{reason}")
          []
      end)

    File.write!(file, judged |> Map.merge(Map.new(new)) |> JSON.encode!())
    Mix.shell().info("#{length(new)} judged")
  end
end
