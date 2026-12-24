defmodule Experiments.Style.Tasks do
  @moduledoc """
  The tasks, guidance texts and existing code of the style experiment,
  read from `style/`.
  """

  @root Path.expand("../../../style", __DIR__)

  @doc "Returns the directory that holds the experiment's files."
  def root, do: @root

  @doc "Returns the ids of the tasks."
  def ids, do: ["jobs", "rooms", "credits", "desk"]

  @doc "Returns what the model is asked to write for `task`."
  def prompt(task), do: File.read!(Path.join([@root, "tasks", task, "prompt.md"]))

  @doc """
  Returns the text a version adds after the rules: `""`, or the guidance
  file named `name`.
  """
  def guidance(nil), do: ""
  def guidance(name), do: File.read!(Path.join([@root, "guidance", name <> ".md"]))

  @doc """
  Returns the desk task's existing code in `style`, `"actor_style"` or
  `"module_style"`, as a map from module path to source text.
  """
  def existing(style), do: read(Path.join([@root, "tasks", "desk", style]))

  @doc "Returns the answer to `task` that the checks were tested against."
  def reference(task), do: read(Path.join([@root, "tasks", task, "reference"]))

  defp read(dir) do
    for path <- Path.wildcard(Path.join(dir, "*.glebe")), into: %{} do
      {Path.basename(path, ".glebe"), File.read!(path)}
    end
  end
end
