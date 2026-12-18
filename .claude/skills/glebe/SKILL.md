---
name: glebe
description: The rules of the Glebe language that are easy to get wrong. Use when writing or changing Glebe code (.glebe files or Glebe source in tests).
---

# Writing Glebe

These rules differ from what the code suggests. Everything else works as it reads.

1. **An actor handles one message at a time.** Its body declares fields with initial values that run no code (`count = 0`, `store = nil`), `fn` helpers and `on` handlers. Read and assign fields as `this.count`. A bare name is never a field.
2. **`this` alone is the actor's own reference,** like Erlang's `self()`. Pass it so another actor can send messages back: `call(registry, (:register, "digest", this))`.
3. **`spawn` returns `(ref, control)` at once and runs no code in the new actor.** Setup is a handler the spawner calls next, by convention `initialize`: `let tasks, tasks_control = spawn(TaskList)`, then `call(tasks, (:initialize, store, clock))`. Write `spawn(TaskList)[0]` when you don't need the control capability.
4. **An actor runs until it calls `exit()`, its owner ends, or `call(control, (:stop,))` stops it.** Dropping every reference to it doesn't end it, so a worker that has finished its job calls `exit()`. `call(control, (:limits, {"fuel": 50000}))` changes a child's limits, up to its owner's.
5. **An error that isn't caught ends the turn, not the actor.** The fields go back to what they were before the message, including the lists and maps they hold. Messages sent and calls made stay done. To keep a change and still report a failure, return an error value instead of raising.
6. **Errors are maps.** `raise {"kind": "not_found", "message": "no task 3"}` raises one, and `try { ... } catch err { ... }` catches it. `err["kind"]` tells errors apart.
7. **`call` waits for the handler's result; `send` doesn't.** An error the handler raises reaches the caller of `call`. `send(ref, msg, on_error)` brings `on_error` back with the error appended if the handler fails: `send(store, (:put, k, v), (:save_failed, task_id))` brings back `(:save_failed, task_id, error)`. `nil` sends the error to the host instead. An actor can't `call` itself (`deadlock`); use a helper `fn` or `send(this, msg, on_error)`.
8. **Deadlines.** `call(ref, msg, 60)` raises `timeout` after 60 seconds. A call made while handling a call inherits what remains of its deadline. After a timeout, the callee's work may still finish.
9. **A message is a tuple** whose first element is a symbol naming the handler: `(:add, title, tags)`, or `(:run,)` with no arguments.
10. **Values are copied when they leave an actor,** so changing a list after sending it doesn't change the receiver's copy. References keep naming the same actor.
11. **Numbers.** `/` always returns a float: `7 / 2` is `3.5`. `Int.div(a, b)` and `a % b` round toward negative infinity. Dividing by zero raises `arithmetic`. `1 == 1.0` is true, and `m[1.0]` finds what `m[1]` stored.
12. **Conditions follow Python.** `false`, `nil`, `0`, `""` and empty lists, maps and tuples are false. `&&` and `||` return the operand that decided: `name || "untitled"`.
13. **Running out of fuel or memory can't be caught.** The turn ends at once, its changes are undone, `catch` and `finally` don't run, and the caller gets `fuel`. The message isn't delivered again.
14. **Built-in names.** `string(v)` turns any value into a string. Lengths are `List.len(xs)`, `String.len(s)` and `Map.len(m)`.
15. **Loading new code doesn't change running actors.** Upgrade one through its control capability: `call(control, (:upgrade, params))` moves it to the registered version of its own definition name; the message can't name another definition. An actor whose fields change declares `version 3` and `migrate(2, old, params)`, which returns the new fields as a map and can't use `send`, `call`, `spawn`, `monitor`, `revocable`, `eval` or `exit`, even through a function it calls. If the migration raises or returns a key that names no field, the actor stays on its old version and the call raises `upgrade_failed`.
16. **A top-level `let` is a constant that can't hold a list or a map.** Use a tuple, `let PRICES = (("small", 1.0), ("large", 5.0))`, and copy it where code needs a list or map: `List.from(PRICES)`, `Map.from_items(PRICES)`. A field's initial value may be a list or map, since each actor gets its own.
17. **The standard library wraps the host's references.** `import "glebe/store"` gives `Store.get(store, key)`, `Store.put`, `Store.delete`, `Store.keys`, `Store.keys_under` and `Store.scope`; `glebe/clock` gives `Clock.now(clock)` and `Clock.after(clock, seconds, target, msg, on_error)`; `glebe/random` gives `Random.int(random, low, high)`, `Random.float` and `Random.bytes`. Prefer them to raw messages, since a wrong argument count fails at load.
18. **Doc comments are `///` lines directly before `fn`, `actor` or `on`,** with no blank line between. `describe(ref)` returns them with each handler's name and parameters; handlers named with a leading underscore are left out. A `///` line anywhere else is a plain comment.
19. **`eval(source, bindings)` sees only the names in `bindings`.** It returns the last expression's value, can import only `glebe/` modules, has no `this` and can't call `exit()`. Pass values as bindings rather than pasting them into the source text. Each call compiles the source again and charges fuel per byte.
