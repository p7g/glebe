defmodule Experiments.Harness.Grade do
  @moduledoc """
  Grades one answer to a change exercise mechanically.
  """

  alias Experiments.{Check, Exercises, Syntax}
  alias Experiments.Harness.{Answer, Prompt}

  @doc """
  Grades the answer `text` to `exercise` in `variant`, against the
  scenario's `modules` (as `Experiments.Scenario.modules/0` returns them).

  Returns a map with:

    * `:files` - the files the answer holds, each with its `:issues` and
      `:forms` from the checker.
    * `:missing` - requirements of the exercise that no module meets.
    * `:format` - problems with the answer's format, as strings.
    * `:forms` - the form counts of all files together.
    * `:problems` - every problem above as a line for the model, empty
      when the answer passes.
  """
  def run(text, exercise, variant, modules) do
    answer = Answer.parse(text)

    parsed =
      Map.new(answer.files, fn f ->
        case Syntax.parse(f.source, variant.style) do
          {:ok, body} -> {f.module, body}
          {:error, _} -> {f.module, nil}
        end
      end)

    bodies =
      modules
      |> Map.new(&{&1.name, &1.body})
      |> Map.merge(for {m, body} <- parsed, body != nil, into: %{}, do: {m, body})

    exports = Map.new(bodies, fn {m, body} -> {m, Check.exports(body)} end)

    files =
      Enum.map(answer.files, fn f ->
        result = Check.run(f.source, variant, modules: exports)
        Map.merge(f, result)
      end)

    missing = Exercises.missing(exercise, bodies)
    format = format_problems(answer, modules)

    %{
      files: files,
      missing: missing,
      format: format,
      forms: files |> Enum.map(& &1.forms) |> merge_forms(),
      problems: problems(files, missing, format)
    }
  end

  defp format_problems(answer, modules) do
    known = MapSet.new(modules, & &1.name)

    dupes =
      answer.files |> Enum.frequencies_by(& &1.module) |> Enum.filter(fn {_, n} -> n > 1 end)

    List.flatten([
      if(answer.files == [],
        do: ["no files found: put each file under a heading with its name, in a code block"],
        else: []
      ),
      for({m, _} <- dupes, do: "#{Prompt.file_name(m)} appears more than once"),
      for(
        f <- answer.files,
        not MapSet.member?(known, f.module) and String.contains?(f.module, "/"),
        do: "#{Prompt.file_name(f.module)}: module names have no directories"
      )
    ])
  end

  defp problems(files, missing, format) do
    issues =
      for f <- files, i <- f.issues do
        "#{Prompt.file_name(f.module)}:#{i.line}: #{i.message}"
      end

    missing_lines =
      for {m, name} <- missing do
        case String.split(name, ".") do
          [actor, handler] -> "#{Prompt.file_name(m)}: #{actor} has no handler #{handler}"
          [def] -> "#{Prompt.file_name(m)}: no definition of #{def}"
        end
      end

    format ++ issues ++ missing_lines
  end

  @doc """
  Returns the sum of several form counts.
  """
  def merge_forms(counts) do
    Enum.reduce(counts, %{}, fn c, acc ->
      Map.merge(acc, c, fn _group, a, b -> Map.merge(a, b, fn _form, x, y -> x + y end) end)
    end)
  end
end
