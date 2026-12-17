defmodule Lang.Harness.Prompt do
  @moduledoc """
  Builds the messages a model under test receives.

  Every variant gets the same wording; only the rendered scenario differs.
  The model gets no description of the language.
  """

  @system """
  You work on a codebase written in a small programming language. The only \
  documentation is the code itself.\
  """

  @doc """
  Returns the system prompt.
  """
  def system, do: @system

  @doc """
  Returns the first message of a trial: the scenario's files as `files`
  (`{module, source}` pairs), then `exercise`'s prompt and how to answer.
  """
  def first(files, exercise) do
    """
    Here are the application's modules. Each module is one file.

    #{Enum.map_join(files, "\n", &file_block/1)}
    #{exercise.prompt}

    #{instructions(exercise.kind)}\
    """
  end

  @doc """
  Returns the message that reports `problems` (strings, one per problem)
  and asks for corrected files.
  """
  def retry(problems) do
    """
    Checking your files found these problems:

    #{Enum.map_join(problems, "\n", &"- #{&1}")}

    Reply with the corrected files, complete, in the same format.\
    """
  end

  @doc """
  Returns the file name shown for `module`.
  """
  def file_name(module), do: module <> ".src"

  defp file_block({module, source}) do
    "### #{file_name(module)}\n\n```\n#{source}```\n"
  end

  defp instructions(:change) do
    """
    Reply with the complete contents of every file you add or change, each \
    under a heading with its file name and in a code block, as the files \
    above are. Leave out files you don't change.\
    """
  end

  defp instructions(:question), do: "Answer in prose. Don't change any code."
end
