defmodule Lang.Harness.Reading do
  @moduledoc """
  The required reading: the rules a model reads before writing code in the
  language, for trials that test whether reading them changes its answers.

  The text is a copy of the "Required reading" tab of the language's spec.
  Where the spec has not decided yet, it states the rule the trials test:
  an error from a handler that `send` started is logged for the actor's
  owner. Messages are written as tuples, as in the variant the trials use,
  not with the `:name(args)` shorthand.
  """

  @text """
  # Required reading

  Read this before writing code in the language. It covers the rules that are easy to get wrong. Everything else works as the code suggests.

  1. **An actor is an object that handles one message at a time.** Its body declares its fields with literal values (`count = 0`, `store = nil`), its `fn` helpers and its `on` handlers. Handlers and helpers read and assign fields as `this.count`. A bare name is never a field.
  2. **`this` alone is the actor's own reference,** like Erlang's `self()`. Pass it to another actor so that actor can send messages back: `call(registry, (:register, "digest", this))`.
  3. **`spawn` returns at once and runs no code in the new actor.** The new actor's fields hold their declared values until a handler changes them. Setup is a handler the spawner calls next, by convention `initialize`: `let tasks = spawn(TaskList)`, then `call(tasks, (:initialize, store, clock))`.
  4. **An error that isn't caught ends the turn, not the actor.** The actor's fields go back to what they were before the message, including the lists and maps they hold. Messages the handler sent and calls it made stay done. The actor then handles its next message. To keep a change and still report a failure, return an error value instead of raising.
  5. **Errors are maps.** `raise {"kind": "not_found", "message": "no task 3"}` raises one, and `try { ... } catch err { ... }` catches it. `err["kind"]` tells errors apart.
  6. **`call` waits for the handler's result; `send` doesn't.** With `call`, an error the handler raises reaches the caller, which can catch it. With `send`, there is no caller, and the error is logged for the actor's owner. An actor can't `call` itself, which raises `deadlock`; use a helper `fn` or `send(this, ...)`.
  7. **Deadlines.** `call(ref, msg, 60)` raises `timeout` after 60 seconds. A call made while handling another call inherits what remains of that call's deadline. After a timeout, the callee's work may still finish.
  8. **Values are copied when they leave an actor.** Message arguments and replies are deep copies, so changing a list after sending it doesn't change the receiver's copy. References to actors aren't copied: they keep naming the same actor.
  9. **A message is a tuple** whose first element is a symbol naming the handler: `(:add, title, tags)`. A message with no arguments is `(:run,)`.
  """

  @doc """
  Returns the required reading as Markdown text.
  """
  def text, do: @text
end
