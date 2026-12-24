defmodule Experiments.Style.Judge do
  @moduledoc """
  Reads a program's structure with a second model, for what the counts in
  `Experiments.Style.Measure` can't decide. The judge sees the program
  alone: not the version, the task or the guidance.
  """

  alias Experiments.Harness.CLI

  @system """
  You read programs written in Glebe, a small actor language, and describe how they are laid out. \
  `actor X { ... }` defines an actor with fields, `fn` helpers and `on` handlers. A `fn` outside an actor belongs to its module. \
  `spawn(X)` starts an actor; `call(ref, (:name, a, b))` and `send(...)` message one. A map with string keys serves as a record. \
  Describe what the code does, not what its comments claim. Some programs are small enough to need little structure: say what is there, without rewarding or punishing it, except in the two scores.\
  """

  @questions [
    {"record_code", ["own_module", "mixed", "inside_actor", "no_records"],
     "Where is most of the code that reads and changes the program's records (jobs, rooms, tickets, teams and so on)? own_module: in functions of a module without an actor. inside_actor: in helpers and handlers of an actor. mixed: a good part in each. no_records: the program keeps no such records."},
    {"message_style", ["functions", "mixed", "raw", "none"],
     "How does code outside an actor's own module message that actor? functions: through functions of the actor's module. raw: by writing `call` or `send` itself, also when both actors stand in one module. none: no actor of the program messages another. Leave out references that come from outside the program."},
    {"actor_per_thing", ["yes", "no"],
     "Does the program start one actor for each thing of a kind that users create, such as a room, a job or a team, rather than keeping all of a kind in one actor?"}
  ]

  @scores [
    {"easy_to_extend",
     "From 1 to 5: how easily could a new developer add a behaviour to one kind of thing without reading or touching unrelated code? 5 is easiest."},
    {"ceremony",
     "From 1 to 5: how much code is there only to pass things along or for structure this program doesn't use? 1 is none."}
  ]

  @doc """
  Judges `sources`, a map from module path to source text, with `model`.
  Returns `{:ok, answers}`, a map from question to answer with
  `"reason"`, or `{:error, reason}`.
  """
  def run(model, sources) do
    dir = Path.join(System.tmp_dir!(), CLI.uuid())
    File.mkdir_p!(dir)

    try do
      with {:ok, reply} <-
             CLI.ask(model, message(sources),
               system: @system,
               json_schema: schema(),
               effort: "medium",
               dir: dir
             ) do
        if reply.structured, do: {:ok, reply.structured}, else: {:error, "no structured output"}
      end
    after
      File.rm_rf(dir)
    end
  end

  defp message(sources) do
    files = Enum.map_join(sources, "\n", fn {p, s} -> "### #{p}.glebe\n\n```\n#{s}\n```\n" end)
    questions = for {id, _, text} <- @questions, do: "- #{id}: #{text}\n"
    scores = for {id, text} <- @scores, do: "- #{id}: #{text}\n"

    "#{files}\nAnswer these about the program:\n\n#{questions}#{scores}- reason: two sentences on why."
  end

  defp schema do
    choices = for {id, values, _} <- @questions, do: {id, %{"type" => "string", "enum" => values}}

    scores =
      for {id, _} <- @scores, do: {id, %{"type" => "integer", "minimum" => 1, "maximum" => 5}}

    properties = Map.new(choices ++ scores) |> Map.put("reason", %{"type" => "string"})
    %{"type" => "object", "properties" => properties, "required" => Map.keys(properties)}
  end
end
