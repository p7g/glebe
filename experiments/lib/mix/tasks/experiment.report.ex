defmodule Mix.Tasks.Experiment.Report do
  @shortdoc "Summarizes a run of variant trials"

  @moduledoc """
  Prints a summary of the trials saved under `runs/<run>/`.

      mix experiment.report --run pilot

  For each model and variant: how many change trials were clean on the
  first attempt and by the last, how many criteria held, the issue
  categories found across all attempts, and form groups where a trial used
  more than one form.
  """

  use Mix.Task

  @impl true
  def run(argv) do
    {opts, _, _} = OptionParser.parse(argv, strict: [run: :string])
    run = opts[:run] || Mix.raise("--run is required")

    results =
      Path.join(["runs", run, "**", "*.json"])
      |> Path.wildcard()
      |> Enum.map(&(&1 |> File.read!() |> JSON.decode!()))

    results
    |> Enum.group_by(&{&1["model"], &1["variant"]})
    |> Enum.sort()
    |> Enum.each(fn {{model, variant}, trials} -> report(model, variant, trials) end)
  end

  defp report(model, variant, trials) do
    changes = Enum.filter(trials, &(&1["kind"] == "change"))
    first_clean = Enum.count(changes, &clean?(hd(&1["attempts"])))
    last_clean = Enum.count(changes, & &1["passed_mechanically"])
    {held, total} = criteria(trials, "criteria")
    {spec_held, spec_total} = criteria(trials, "spec_only")

    categories =
      for t <- changes,
          a <- t["attempts"],
          f <- get_in(a, ["grade", "files"]) || [],
          i <- f["issues"] do
        i["category"]
      end
      |> Enum.frequencies()
      |> Enum.sort_by(fn {_, n} -> -n end)

    mixed =
      for t <- changes,
          a <- t["attempts"],
          forms = get_in(a, ["grade", "forms"]),
          forms != nil,
          {group, counts} <- forms,
          map_size(counts) > 1 do
        group
      end
      |> Enum.frequencies()

    used =
      for t <- changes,
          a <- t["attempts"],
          forms = get_in(a, ["grade", "forms"]),
          forms != nil,
          {group, counts} <- forms,
          {form, n} <- counts,
          reduce: %{} do
        acc -> Map.update(acc, "#{group}: #{form}", n, &(&1 + n))
      end

    fences =
      for t <- changes, a <- t["attempts"], f <- get_in(a, ["grade", "files"]) || [] do
        if f["fence"] == "", do: "(none)", else: f["fence"]
      end
      |> Enum.frequencies()

    Mix.shell().info("""
    #{model} #{variant}
      changes clean on first attempt: #{first_clean}/#{length(changes)}, by last: #{last_clean}/#{length(changes)}
      criteria held: #{held}/#{total}; spec_only held: #{spec_held}/#{spec_total}
      issues: #{format_counts(categories)}
      mixed forms: #{format_counts(Enum.sort(mixed))}
      forms used: #{format_counts(Enum.sort(used))}
      code block tags: #{format_counts(Enum.sort(fences))}
    """)
  end

  defp clean?(attempt), do: get_in(attempt, ["grade", "problems"]) == []

  defp criteria(trials, key) do
    verdicts = Enum.flat_map(trials, &(get_in(&1, ["judge", key]) || []))
    {Enum.count(verdicts, & &1["holds"]), length(verdicts)}
  end

  defp format_counts([]), do: "none"
  defp format_counts(counts), do: Enum.map_join(counts, ", ", fn {k, n} -> "#{k} #{n}" end)
end
