defmodule Experiments.Harness.Reading do
  @moduledoc """
  The required reading: the rules a model reads before writing code in the
  language, for trials that test whether reading them changes its answers.

  The text is a copy of the "Required reading" tab of the language's spec.
  Messages are written as tuples, as in the variant the trials use, not
  with the `:name(args)` shorthand.
  """

  @text """
  # Required reading

  Read this before writing code in the language. It covers the rules that are easy to get wrong. Everything else works as the code suggests.

  1. **An actor is an object that handles one message at a time.** Its body declares its fields with initial values that run no code (`count = 0`, `store = nil`), its `fn` helpers and its `on` handlers. Handlers and helpers read and assign fields as `this.count`. A bare name is never a field.
  2. **`this` alone is the actor's own reference,** like Erlang's `self()`. Pass it to another actor so that actor can send messages back: `call(registry, (:register, "digest", this))`.
  3. **`spawn` returns at once and runs no code in the new actor.** The new actor's fields hold their declared values until a handler changes them. Setup is a handler the spawner calls next, by convention `initialize`: `let tasks = spawn(TaskList)`, then `call(tasks, (:initialize, store, clock))`.
  4. **An error that isn't caught ends the turn, not the actor.** The actor's fields go back to what they were before the message, including the lists and maps they hold. Messages the handler sent and calls it made stay done. The actor then handles its next message. To keep a change and still report a failure, return an error value instead of raising.
  5. **Errors are maps.** `raise {"kind": "not_found", "message": "no task 3"}` raises one, and `try { ... } catch err { ... }` catches it. `err["kind"]` tells errors apart.
  6. **`call` waits for the handler's result; `send` doesn't.** With `call`, an error the handler raises reaches the caller, which can catch it. `send(ref, msg, on_error)` takes the message the sender wants back if the handler fails: `send(store, (:put, k, v), (:save_failed, task_id))` brings back `(:save_failed, task_id, error)`, with the error appended. Pass `nil` to send the error to the host's error handler instead; the sender never sees it. An actor can't `call` itself, which raises `deadlock`; use a helper `fn` or `send(this, msg, on_error)`.
  7. **Deadlines.** `call(ref, msg, 60)` raises `timeout` after 60 seconds. A call made while handling another call inherits what remains of that call's deadline. After a timeout, the callee's work may still finish.
  8. **Values are copied when they leave an actor.** Message arguments and replies are deep copies, so changing a list after sending it doesn't change the receiver's copy. References to actors aren't copied: they keep naming the same actor.
  9. **A message is a tuple** whose first element is a symbol naming the handler: `(:add, title, tags)`. A message with no arguments is `(:run,)`.
  10. **Numbers.** `/` always returns a float: `7 / 2` is `3.5`. `Int.div(a, b)` divides integers and `a % b` gives the remainder; both round toward negative infinity. Dividing by zero raises `arithmetic`. `1 == 1.0` is true, and `m[1.0]` finds what `m[1]` stored.
  11. **Running out of fuel or memory can't be caught.** Each turn has a fuel budget. A turn that runs out ends at once: its state changes are undone, `catch` and `finally` don't run, and its caller gets `fuel`. The message isn't delivered again.
  12. **Loading new code doesn't change running actors.** Each actor keeps running the version it was spawned from until something holding its upgrade capability upgrades it: `call(cap, (:upgrade, Tasks.TaskList, params))`. An actor whose fields change declares `version 3` and `migrate(2, old, params)`, which returns the new fields as a map and can't `send`, `call`, `spawn` or `eval`, even through a function it calls. If the migration raises, or returns a key that names no field, the actor stays on its old version.
  13. **Conditions follow Python.** `false`, `nil`, `0`, `""` and empty lists, maps and tuples count as false; everything else counts as true. `&&` and `||` return the operand that decided, so `name || "untitled"` gives `"untitled"` when `name` is `nil` or empty.
  """

  @doc """
  Returns the required reading as Markdown text.
  """
  def text, do: @text
end
