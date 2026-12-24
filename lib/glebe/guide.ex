defmodule Glebe.Guide do
  @moduledoc """
  The rules of Glebe that are easy to get wrong, as text for a model that
  writes Glebe.

  The text is the body of the repository's Glebe skill,
  `.claude/skills/glebe/SKILL.md`, read when Glebe compiles, so the
  skill and a host's prompt can't drift apart.
  """

  @skill Path.expand("../../.claude/skills/glebe/SKILL.md", __DIR__)
  @external_resource @skill

  # Drop the front matter, which names the skill for Claude Code.
  @rules @skill
         |> File.read!()
         |> String.split("\n---\n", parts: 2)
         |> List.last()
         |> String.trim()

  @doc """
  Returns the rules as Markdown: a heading, a sentence on what they
  cover, a numbered list, and advice on how to lay out a program.
  """
  def rules, do: @rules
end
