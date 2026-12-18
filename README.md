# Glebe

Glebe is an actor language with object-capability security, interpreted
in Elixir on the BEAM. It is built for running code that a program, such
as an AI agent, writes and changes while it runs.

- **Authority only through references.** Code can affect only what it
  holds a reference to. There is no ambient access to files, the network
  or the clock: the host grants each one as a reference, and code can
  hand on a narrower version of what it holds.
- **Bounded turns.** Each message is a turn with a fuel, memory and time
  budget. A turn that fails rolls back the actor's fields, and its caller
  gets an error.
- **Live upgrades.** Modules load into a registry at run time, and
  running actors move to new versions through migrations.

## Example

A journal holds a directory and lets plugins add to it. It gives each
plugin an append-only reference, so a plugin can't rewrite the journal,
whatever its code does.

```js
import "glebe/files"

actor Journal {
  files = nil

  on initialize(files) {
    this.files = files
  }

  on run(plugin) {
    return call(plugin, (:run, Files.append_only(this.files)))
  }
}

actor Plugin {
  on run(journal) {
    Files.append(journal, "journal.txt", "hello\n")
    Files.write(journal, "journal.txt", "")   // raises no_handler
  }
}

actor Spinner {
  on run(journal) {
    while true {}   // runs out of fuel
  }
}
```

The host decides which directory the journal gets:

```elixir
# Given a runtime rt with the module loaded, and the three actors spawned:
{:ok, files} = Glebe.Files.start(rt, dir: "data")
Glebe.Runtime.call(rt, journal, {:initialize, files})

Glebe.Runtime.call(rt, journal, {:run, plugin})
#=> {:error, %{"kind" => "no_handler", ...}}
Glebe.Runtime.call(rt, journal, {:run, spinner})
#=> {:error, %{"kind" => "fuel", "message" => "the turn ran out of fuel"}}
```

`data/journal.txt` holds `hello`. The plugin can add to the journal, but
its attempt to wipe it failed.

`examples/upgrade` shows code tested, registered and upgraded while it
runs.

Requires Elixir 1.18 and OTP 28. Run the tests with `mix test`.
