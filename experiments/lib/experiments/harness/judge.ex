defmodule Experiments.Harness.Judge do
  @moduledoc """
  Checks whether an answer does what its exercise asked: the meaning check.

  A second model grades the answer against the exercise's criteria. Unlike
  the model under test, it gets a reference to the language's semantics.
  """

  alias Experiments.Harness.{CLI, Prompt}

  @system """
  You grade answers to programming exercises. The code is in a small \
  language described by the reference you are given. Judge each criterion \
  by what the answer's code would do under the reference's semantics, or, \
  for a prose answer, by whether the answer states it correctly. Don't \
  penalize style or syntax: other tools check those. Code with syntax \
  errors is judged by its evident intent.\
  """

  @schema %{
    "type" => "object",
    "properties" => %{
      "criteria" => %{"type" => "array", "items" => %{"$ref" => "#/$defs/verdict"}},
      "spec_only" => %{"type" => "array", "items" => %{"$ref" => "#/$defs/verdict"}},
      "other_problems" => %{
        "type" => "array",
        "items" => %{"type" => "string"},
        "description" => "Bugs or wrong statements the criteria don't cover."
      }
    },
    "required" => ["criteria", "spec_only", "other_problems"],
    "$defs" => %{
      "verdict" => %{
        "type" => "object",
        "properties" => %{
          "number" => %{"type" => "integer"},
          "holds" => %{"type" => "boolean"},
          "reason" => %{"type" => "string"}
        },
        "required" => ["number", "holds", "reason"]
      }
    }
  }

  @doc """
  Grades `answer` to `exercise` with `model`. `answer` is the answer's
  files as `{module, source}` pairs for a change, or its text for a
  question; `files` is the scenario as the model under test saw it.

  Returns `{:ok, verdicts}`, where `verdicts` has `"criteria"`,
  `"spec_only"` and `"other_problems"`, or `{:error, reason}`.
  """
  def run(model, exercise, variant, files, answer, opts) do
    message = message(exercise, variant, files, answer)

    with {:ok, reply} <-
           CLI.ask(model, message,
             system: @system,
             json_schema: schema(exercise),
             effort: opts[:effort],
             dir: opts[:dir]
           ) do
      case reply.structured do
        %{} = verdicts -> {:ok, Map.put(verdicts, "usage", reply.usage)}
        nil -> {:error, "no structured output: #{String.slice(reply.text || "", 0, 500)}"}
      end
    end
  end

  # Returns the schema with each list of verdicts fixed at its number of
  # criteria. Without the bounds, the judge sometimes adds a verdict for a
  # criterion that doesn't exist.
  defp schema(exercise) do
    sized = fn n ->
      %{
        "type" => "array",
        "items" => %{"$ref" => "#/$defs/verdict"},
        "minItems" => n,
        "maxItems" => n
      }
    end

    @schema
    |> put_in(["properties", "criteria"], sized.(length(exercise.criteria)))
    |> put_in(["properties", "spec_only"], sized.(length(exercise.spec_only)))
  end

  @doc """
  Returns the message the judge receives.
  """
  def message(exercise, variant, files, answer) do
    """
    # Language reference

    #{reference(variant)}

    # The codebase

    #{Enum.map_join(files, "\n", fn {m, src} -> "## #{Prompt.file_name(m)}\n\n```\n#{src}```\n" end)}
    # The exercise

    #{exercise.prompt}

    # The answer

    #{answer_text(answer)}

    # Criteria

    #{numbered(exercise.criteria)}
    #{spec_only_text(exercise.spec_only)}
    Give a verdict for every criterion, numbered as above.\
    """
  end

  defp answer_text(answer) when is_binary(answer), do: answer

  defp answer_text(files) do
    Enum.map_join(files, "\n", fn {m, src} -> "## #{Prompt.file_name(m)}\n\n```\n#{src}```\n" end)
  end

  defp numbered(items) do
    items |> Enum.with_index(1) |> Enum.map_join("\n", fn {c, i} -> "#{i}. #{c}" end)
  end

  defp spec_only_text([]),
    do: "\nThere are no spec_only criteria; return an empty spec_only list.\n"

  defp spec_only_text(items) do
    """

    # spec_only criteria

    These depend on semantics in the reference that the codebase doesn't \
    show. Judge them the same way, numbered from 1.

    #{numbered(items)}
    """
  end

  @doc """
  Returns the language reference the judge gets for `variant`.
  """
  def reference(variant) do
    """
    A procedural language with actors. Inside an actor, lists and maps are \
    mutable and shared by reference, as in Python. Anything sent to another \
    actor (#{copied(variant)}) is deep-copied; \
    references to actors are not copied and keep naming the same actor.

    Values: nil, booleans, integers, floats, immutable strings, symbols \
    (`:name`), ranges, immutable tuples, lists, maps (insertion-ordered; keys \
    are expressions, as in Python), functions (closures capture variables), \
    actor definitions, and references to actors. `m[k]` raises missing_key \
    when `k` is absent; a get with a default doesn't. `let` declares a \
    variable; assigning to an undeclared name is an error. Module-level \
    `let` declares a constant. Strings join with `+`; there is no \
    interpolation.

    #{calls_reference(variant)}

    #{style_reference(variant)}

    Errors are maps with at least "kind" and "message", raised with `raise` \
    and caught with try/catch/finally. An uncaught error ends the actor's \
    current turn: the actor's state goes back to what it was before the \
    message, but messages it already sent and calls it already made stay \
    done. The actor keeps running and handles its next message.

    #{actors_reference(variant)} `on name(params)` is a handler: the message `#{msg(variant, "name", "a, b")}` \
    runs it with those arguments. A message is a tuple whose first element \
    is a symbol naming the handler. An actor handles one message at a time, \
    each to completion. `#{me(variant)}` is the current actor's reference.

    `call(ref, message, seconds)` sends a message and waits for the \
    handler's result; the deadline in seconds is optional. A nested call \
    inherits what remains of its caller's deadline and can only shorten it. \
    A call that misses its deadline raises an error of kind "timeout"; the \
    callee's work may still finish, and its result is dropped. Errors raised \
    by the handler reach the caller as raised. `send(ref, message, on_error)` \
    delivers a message and returns at once. If the handler raises, or the \
    message can't be delivered, the runtime sends `on_error` back to the \
    sender with the error appended as one more element; with `nil`, the \
    error goes to the host's error handler instead and the sender never \
    sees it. `call(#{me(variant)}, ...)` raises deadlock. \
    `monitor(ref, message)` sends `message` to the current actor when the \
    actor behind `ref` ends. An actor ends when nothing holds its \
    reference, when its owner ends, or when it exceeds its memory limit.

    Modules: `import "name"` binds the module as `Name` (capitalized), and \
    `Name.f(x)` or `Name.Actor` reaches its definitions. Modules hold only \
    definitions and constants.

    The host's references: a store (`:keys`, `:get(key)`, `:put(key, value)`, \
    `:delete(key)`, `:scope(prefix)` returns a store limited to that \
    prefix) whose writes are durable; a clock (`:now` returns seconds since \
    the epoch; `:after(seconds, ref, message, on_error)` sends `message` to \
    `ref` later, as `send` would); the owner (`:notify(title, text)`); a model provider.\
    """
  end

  defp actors_reference(%{state: :this}) do
    "Actors: `actor Name { ... }` defines an actor. Its body declares fields with literal initial values (`count = 0`, `store = nil`), `fn` helpers and `on` handlers, and runs no code. Handlers and helpers read and assign fields as `this.name`; a bare name is never a field, and using an undeclared field is an error. `spawn(Name)` starts an actor and returns its reference at once, running no code in it; its fields hold their declared values. Setup is an ordinary handler the spawner calls next, by convention `initialize`, so an error in setup reaches the caller of that `call`."
  end

  defp actors_reference(variant) do
    "Actors: `actor Name(params)` defines an actor; `spawn(Name, args...)` starts one and returns a reference. #{state_reference(variant)} The body runs as the actor's first turn: `spawn` waits for it, and if it raises, `spawn` raises the same error and the actor never exists."
  end

  defp copied(%{state: :this}), do: "message arguments, replies"
  defp copied(_variant), do: "message arguments, replies, spawn arguments"

  defp me(%{state: :this}), do: "this"
  defp me(_variant), do: "self"

  defp state_reference(%{state: :let}) do
    "Variables declared with `let` directly in the actor's body, and its parameters, are its state and persist between messages."
  end

  defp state_reference(%{state: :ivars}) do
    "The actor's state is written `@name`, as in Ruby: the `@` variables its body assigns, which persist between messages. Assigning an `@` variable the body never assigns is an error. Handlers and functions see neither the actor's parameters nor the body's locals, so the body copies the ones they need (`@store = store`). Local variables need no declaration."
  end

  defp state_reference(%{state: :self}) do
    "The actor's state is written `self.name`: the fields its body assigns, which persist between messages. Assigning a field the body never assigns is an error. Handlers and functions see neither the actor's parameters nor the body's locals, so the body copies the ones they need (`self.store = store`). `self` alone is the actor's reference."
  end

  defp calls_reference(%{calls: :methods}) do
    "Built-in operations on lists, maps and strings are methods: `xs.push(4)`, `m.get(k, default)`, `s.upper()`. Other functions are called as `f(x)`."
  end

  defp calls_reference(%{calls: :functions}) do
    "Built-in operations on lists, maps and strings are module functions: `List.push(xs, 4)`, `Map.get(m, k, default)`, `String.upper(s)`. There are no methods."
  end

  defp style_reference(%{style: :braces}) do
    "Blocks use braces. A function or handler returns a value only through `return`; one that ends without `return` returns nil. `fn(x) => expr` is a lambda returning `expr`; `fn(x) { ... }` needs `return`."
  end

  defp style_reference(%{style: :do_end}) do
    "Blocks end with `end`. A function, handler or lambda returns the value of its last expression; `return` exits early. `if` is an expression."
  end

  defp msg(%{messages: :shorthand}, name, args),
    do: ":#{name}(#{args}), short for (:#{name}, #{args}),"

  defp msg(%{tuples: :braces}, name, args), do: "{:#{name}, #{args}}"
  defp msg(_variant, name, args), do: "(:#{name}, #{args})"
end
