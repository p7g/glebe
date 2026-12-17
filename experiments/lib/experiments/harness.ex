defmodule Experiments.Harness do
  @moduledoc """
  Runs trials: one model doing one exercise in one variant.

  A trial sends the rendered scenario and the exercise. For a change, it
  grades each answer mechanically and, while problems remain, reports them
  in the same conversation and asks again, up to `:attempts` times. Then a
  judge model checks the final answer's meaning. Every message and reply is
  kept in the trial's result.
  """

  alias Experiments.{Scenario, Variant}
  alias Experiments.Harness.{CLI, Grade, Judge, Prompt}

  @defaults [attempts: 3, effort: "medium", judge: "claude-sonnet-5-5"]

  @doc """
  Runs `exercise` in `variant` with `model` and returns the trial's result,
  a map ready to encode as JSON.

  Options: `:attempts` (#{@defaults[:attempts]}), `:effort` (#{@defaults[:effort]}),
  `:judge` (the judge's model, #{@defaults[:judge]}), `:modules` (the
  scenario, by default `Experiments.Scenario.modules(variant)`), and `:reading`
  (whether the system prompt includes the required reading, by default
  false).
  """
  def trial(model, %Variant{} = variant, exercise, opts \\ []) do
    opts = Keyword.merge(@defaults, opts)
    modules = Keyword.get_lazy(opts, :modules, fn -> Scenario.modules(variant) end)
    files = Scenario.render(modules, variant)
    dir = empty_dir()

    try do
      attempts = converse(model, variant, exercise, files, modules, dir, opts)
      final = List.last(attempts)

      answer =
        case exercise.kind do
          :change -> final_files(files, final)
          :question -> final[:reply][:text]
        end

      judged =
        if final[:reply],
          do:
            Judge.run(opts[:judge], exercise, variant, files, answer,
              effort: opts[:effort],
              dir: dir
            ),
          else: {:error, "no answer"}

      %{
        model: model,
        variant: variant.id,
        exercise: exercise.id,
        kind: exercise.kind,
        effort: opts[:effort],
        judge_model: opts[:judge],
        reading: Keyword.get(opts, :reading, false),
        attempts: Enum.map(attempts, &encodable/1),
        passed_mechanically:
          exercise.kind == :question or (final[:grade] != nil and final.grade.problems == []),
        attempts_used: length(attempts),
        judge: judge_result(judged)
      }
    after
      File.rm_rf(dir)
    end
  end

  # Returns one map per attempt, with the message sent, the reply, and for
  # a change the grade.
  defp converse(model, variant, exercise, files, modules, dir, opts) do
    session = CLI.uuid()
    first = Prompt.first(files, exercise)

    ask_opts = [
      system: Prompt.system(reading: Keyword.get(opts, :reading, false)),
      effort: opts[:effort],
      dir: dir
    ]

    Enum.reduce_while(1..opts[:attempts], {[], first}, fn n, {done, message} ->
      session_opts = if n == 1, do: [session_id: session], else: [resume: session]

      case CLI.ask(model, message, ask_opts ++ session_opts) do
        {:error, reason} ->
          {:halt, {done ++ [%{message: message, error: reason}], nil}}

        {:ok, reply} ->
          grade =
            if exercise.kind == :change, do: Grade.run(reply.text, exercise, variant, modules)

          attempt = %{message: message, reply: reply, grade: grade}

          if grade == nil or grade.problems == [] or n == opts[:attempts],
            do: {:halt, {done ++ [attempt], nil}},
            else: {:cont, {done ++ [attempt], Prompt.retry(grade.problems)}}
      end
    end)
    |> elem(0)
  end

  # Returns the scenario's files with the final answer's files in place of
  # the ones it changed, followed by any it added.
  defp final_files(files, %{grade: %{files: answered}}) do
    by_module = Map.new(answered, &{&1.module, &1.source})
    changed = Enum.map(files, fn {m, src} -> {m, Map.get(by_module, m, src)} end)
    added = for f <- answered, not List.keymember?(files, f.module, 0), do: {f.module, f.source}
    changed ++ Enum.uniq_by(added, &elem(&1, 0))
  end

  defp final_files(files, _attempt), do: files

  defp judge_result({:ok, verdicts}), do: verdicts
  defp judge_result({:error, reason}), do: %{"error" => reason}

  defp encodable(%{grade: %{} = grade} = attempt) do
    grade = %{grade | missing: Enum.map(grade.missing, fn {m, n} -> "#{m}:#{n}" end)}
    %{attempt | grade: grade}
  end

  defp encodable(attempt), do: attempt

  defp empty_dir do
    dir = Path.join([System.tmp_dir!(), "variant-trials", CLI.uuid()])
    File.mkdir_p!(dir)
    dir
  end
end
