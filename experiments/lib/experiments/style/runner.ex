defmodule Experiments.Style.Runner do
  @moduledoc """
  Asks a model to do a task of the style experiment, and grades what it
  answers.

  A trial is named `version/task/rep`, such as `A/jobs/1`. The desk task
  is `desk-actor` or `desk-module`, after the style of the existing code
  the model is given. When an answer doesn't load, the model gets the
  problems and tries again, in the same conversation. It never hears of
  the hidden checks.
  """

  alias Experiments.Harness.{Answer, CLI}
  alias Experiments.Style.{Checks, Measure, Records, Tasks}

  # What each version adds after the rules.
  @versions %{"A" => nil, "B" => "examples", "C" => "prose", "D" => "records"}
  @replies_per_trial 3

  @brief "Glebe in brief: `let x = 1`; `fn(a) => a + 1`; `if c { } else { }`; `for x in xs { }`, `for i in 0..n { }`, `for k, v in Map.items(m) { }`; `while c { }`, with `break` and `continue`; `try { } catch err { } finally { }`; lists `[1, 2]`, maps `{\"k\": v}` and tuples `(a, b)`. Before you write Glebe, read the rules below: they are the places where it differs from what the code suggests."

  @doc "Returns the system prompt of `version`."
  def system(version) do
    [
      "You write programs in Glebe, an object-capability actor language. You have no tools: write the code from what is here.",
      @brief,
      rules(),
      "# Built-in functions\n\n" <> builtins(),
      Tasks.guidance(Map.fetch!(@versions, version))
    ]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
  end

  # Returns Glebe's rules as they were before the trials. The advice that
  # version C tests has since become their last section, so leave it out.
  defp rules do
    Glebe.Guide.rules() |> String.split("\n\n## How to lay out a program\n") |> hd()
  end

  # Returns the signatures of the built-ins, which a model with tools
  # looks up with `docs`.
  defp builtins do
    for path <- ["glebe/list", "glebe/map", "glebe/string", "glebe/int"],
        text = Glebe.Docs.docs(path) do
      name = path |> Path.basename() |> String.capitalize()
      signatures = Regex.scan(~r/^fn (.+)$/m, text, capture: :all_but_first)
      "- " <> Enum.map_join(signatures, ", ", fn [s] -> "`#{name}.#{s}`" end)
    end
    |> Enum.join("\n")
  end

  @doc "Returns the first message of a trial of `task`."
  def message(task) do
    {id, style} = split(task)

    existing =
      if style do
        files = Enum.map_join(Tasks.existing(style), "\n", &file/1)
        "# The modules\n\n#{files}\n# The change\n\n"
      else
        ""
      end

    leave_out = if style, do: " Leave out modules you don't change.", else: ""

    existing <>
      Tasks.prompt(id) <>
      """

      Reply with the complete source of each module, as a heading with its file name, \
      such as `### #{if style, do: "desk", else: "app"}.glebe`, followed by a code block. \
      Use as many modules as you like.#{leave_out}
      """
  end

  defp file({name, source}), do: "### #{name}.glebe\n\n```\n#{source}```\n"

  @doc """
  Runs one trial with `model` at `effort`. `take` is called before each
  message is sent, and returns false when no more may be sent. Returns
  `{:ok, trial}`, a map ready to encode as JSON, or `{:error, reason}`.
  """
  def trial(version, task, model, effort, take) do
    # The command line tells the model its directory, so give it a name
    # that says nothing about the experiment.
    dir = Path.join(System.tmp_dir!(), CLI.uuid())
    File.mkdir_p!(dir)
    session = CLI.uuid()

    ask = fn message, n ->
      opts = if n == 1, do: [session_id: session], else: [resume: session]

      if take.(),
        do: CLI.ask(model, message, opts ++ [system: system(version), effort: effort, dir: dir]),
        else: {:error, "the budget of replies is used up"}
    end

    try do
      with {:ok, replies} <- converse(version, task, ask, message(task), 1, []) do
        {:ok, %{version: version, task: task, model: model, effort: effort, replies: replies}}
      end
    after
      File.rm_rf(dir)
    end
  end

  defp converse(version, task, ask, message, n, done) do
    case ask.(message, n) do
      {:error, reason} when done == [] ->
        {:error, reason}

      {:error, reason} ->
        {:ok, Enum.reverse([%{message: message, error: reason} | done])}

      {:ok, reply} ->
        done = [
          %{message: message, text: reply.text, usage: reply.usage, models: reply.models} | done
        ]

        problems = problems(version, task, reply.text)

        if problems == [] or n == @replies_per_trial,
          do: {:ok, Enum.reverse(done)},
          else: converse(version, task, ask, retry(problems), n + 1, done)
    end
  end

  defp retry(problems) do
    """
    These modules don't load:

    #{Enum.map_join(problems, "\n", &"- #{&1}")}

    Reply with the complete source of each module again, corrected.
    """
  end

  @doc """
  Returns the program that the reply `text` gives: its files, translated
  to Glebe for version D, over the task's existing ones.
  """
  def program(version, task, text) do
    {_, style} = split(task)
    files = Map.new(Answer.parse(text).files, &{&1.module, &1.source})

    files =
      if version == "D",
        do: Map.new(files, fn {path, source} -> {path, Records.translate(source)} end),
        else: files

    if style, do: Map.merge(Tasks.existing(style), files), else: files
  end

  defp problems(version, task, text) do
    case Glebe.compile(program(version, task, text)) do
      {:ok, modules} when modules == %{} -> ["there is no module in the reply"]
      {:ok, _} -> []
      {:error, errors} -> Enum.map(errors, &"#{&1.module}.glebe:#{&1.line}: #{&1.message}")
    end
  end

  @doc """
  Grades a trial as `trial/5` returns it, decoded from JSON. Returns a
  map with the problems of the first reply, how many replies there were,
  the checks' results, and the measures of the final program and of the
  first reply that parses.
  """
  def grade(trial) do
    %{"version" => version, "task" => task} = trial
    {id, style} = split(task)
    texts = for %{"text" => text} <- trial["replies"], do: text
    final = program(version, task, List.last(texts))
    loads? = problems(version, task, List.last(texts)) == []

    checks =
      cond do
        not loads? -> []
        id == "desk" -> Checks.run(id, final, style) ++ [Checks.fresh_desk(final)]
        true -> Checks.run(id, final)
      end

    %{
      version: version,
      task: task,
      replies: length(texts),
      first_problems: problems(version, task, hd(texts)),
      loads: loads?,
      checks: checks,
      actors_gained: if(loads?, do: Checks.actors_gained(id, final, style)),
      measures: if(loads?, do: Measure.run(final))
    }
  end

  @doc """
  Splits a trial's task into the task's id and the style of its existing
  code, or nil when it has none.
  """
  def split("desk-actor"), do: {"desk", "actor_style"}
  def split("desk-module"), do: {"desk", "module_style"}
  def split(task), do: {task, nil}
end
