defmodule Experiments.Exercises do
  @moduledoc """
  The exercises a model does against the scenario.

  Each exercise is a map:

    * `:id` - a short atom.
    * `:kind` - `:change`, when the answer is new or changed modules, or
      `:question`, when the answer is prose.
    * `:prompt` - what the model is asked. Prompts name the scenario's
      identifiers but never describe syntax, so one prompt serves every
      variant.
    * `:requires` - for a change, what must exist afterwards, as
      `{module, name}` pairs: a top-level function or actor, or for
      `{module, "Actor.handler"}`, a handler. The harness checks these
      mechanically.
    * `:criteria` - what the meaning check verifies, one statement per
      item. A change passes when every criterion holds.
    * `:spec_only` - for a question, the criteria the scenario code alone
      can't settle, because they depend on semantics only the spec states.
      They record what models assume, rather than whether they read the
      code correctly.
  """

  @exercises [
    %{
      id: :rename_tag,
      kind: :change,
      prompt: """
      Add a handler `rename_tag` to TaskList that takes an old tag and a new \
      tag. Every task tagged with the old tag should be tagged with the new \
      one instead, whether or not it is done. It returns how many tasks \
      changed.\
      """,
      requires: [{"tasks", "TaskList.rename_tag"}],
      criteria: [
        "Every task that has the old tag, open or done, ends up with the new tag and without the old one.",
        "A task that already had the new tag doesn't end up with it twice.",
        "Each changed task is written to the store, so the change survives a restart.",
        "Tasks without the old tag are neither changed nor written.",
        "It returns the number of tasks that changed.",
        "The new tag is cleaned the way other tags are (trimmed, lowercased), or the old and new tags are compared after cleaning."
      ],
      spec_only: []
    },
    %{
      id: :tag_counts,
      kind: :change,
      prompt: """
      Add a handler `tag_counts` to TaskList that returns, for each tag, how \
      many open tasks have it.\
      """,
      requires: [{"tasks", "TaskList.tag_counts"}],
      criteria: [
        "It returns a map from tag to the number of open tasks with that tag.",
        "Done tasks aren't counted.",
        "A tag that only done tasks have is absent from the result, or maps to 0.",
        "It doesn't change any task or write to the store."
      ],
      spec_only: []
    },
    %{
      id: :digest_retry,
      kind: :change,
      prompt: """
      The model sometimes times out. Change the daily digest so that when \
      the model call times out, it is tried again, up to three attempts in \
      all. If all three time out, the owner gets a notification that today's \
      digest failed instead of the digest. Any other error should behave as \
      it does now.\
      """,
      requires: [{"digest", "Daily.run"}],
      criteria: [
        "A model call that fails with a timeout error is attempted again, at most three attempts in all.",
        "The timeout is recognized by the error's kind being \"timeout\".",
        "Errors of any other kind propagate as before, and aren't retried.",
        "After three timeouts the owner is notified that the digest failed, with the same notify message shape the digest already uses.",
        "After three timeouts, last_digest keeps its previous value.",
        "Tomorrow's digest is still scheduled, whatever happens.",
        "On success, the behavior is unchanged."
      ],
      spec_only: []
    },
    %{
      id: :rate_limit,
      kind: :change,
      prompt: """
      Write a new module `limits` with an actor `RateLimit` that stands in \
      front of the model gateway. It accepts the same `complete` requests \
      and forwards them, but allows at most a given number of calls per \
      given number of seconds; a request beyond that raises an error of \
      kind "rate_limited" and isn't forwarded. Then change App so that the \
      model reference it gives the agent goes through a RateLimit allowing \
      10 calls a minute. The digest should keep using the gateway directly.\
      """,
      requires: [{"limits", "RateLimit"}, {"limits", "RateLimit.complete"}],
      criteria: [
        "RateLimit holds a reference to the gateway and forwards complete requests to it, returning its reply.",
        "It counts calls within a time window read from the clock, and the limit and window length are parameters.",
        "A request over the limit raises an error map whose kind is \"rate_limited\" and isn't forwarded.",
        "Calls stop counting once they fall outside the window, so requests are allowed again later.",
        "App imports the new module, spawns a RateLimit with a limit of 10 calls per 60 seconds in front of the gateway, and returns that reference as the agent's \"model\".",
        "The digest is still spawned with the gateway itself."
      ],
      spec_only: []
    },
    %{
      id: :worker_pool,
      kind: :change,
      prompt: """
      Write a new module `pool` with an actor `Pool`. It is given an actor \
      definition, a size, and one argument to start each worker with, and \
      starts that many workers from the definition. Its handler `run` \
      takes a message and passes it to the workers in turn, the first \
      message to the first worker, the next to the second, and so on, \
      returning the worker's reply. When a worker ends, the pool starts a \
      new one in its place.\
      """,
      requires: [{"pool", "Pool"}, {"pool", "Pool.run"}],
      criteria: [
        "Pool spawns `size` workers from the given definition, each with the given argument.",
        "run forwards its message to the next worker with call and returns the reply.",
        "The choice of worker cycles through all workers in order and wraps around.",
        "Each worker is monitored, and the monitor's message identifies which worker ended.",
        "When a worker ends, a new worker is spawned and monitored in the same place, so the pool keeps its size.",
        "The pool never calls itself."
      ],
      spec_only: []
    },
    %{
      id: :age_labels,
      kind: :change,
      prompt: """
      In the digest, mark each task's line with "stale" if the task has been \
      open for more than 14 days, with "aging" if more than 7, and with \
      nothing otherwise. Put the choice of label in a function `age_label` \
      in the digest module that takes the age in days.\
      """,
      requires: [{"digest", "age_label"}],
      criteria: [
        "age_label returns \"stale\" for more than 14 days, \"aging\" for more than 7 up to 14, and no label (nil or an empty string) otherwise.",
        "Exactly 7 days gets no label, and exactly 14 days gets \"aging\".",
        "Each task's line in the digest shows its label when it has one, and is unchanged when it has none.",
        "The rest of the digest's behavior is unchanged."
      ],
      spec_only: []
    },
    %{
      id: :add_many,
      kind: :change,
      prompt: """
      Add a handler `add_many` to TaskList that takes a list of titles and a \
      list of tags, and adds a task with those tags for each title, in order. \
      It stops at the first title that is empty after trimming: that title \
      and every title after it are not added, and no error is raised. It \
      returns the ids of the tasks it added.\
      """,
      requires: [{"tasks", "TaskList.add_many"}],
      criteria: [
        "Tasks are added in the order of the titles, each with the given tags cleaned as other tags are.",
        "Adding stops at the first title that is empty after trimming; it and the titles after it aren't added.",
        "No error is raised for the empty title.",
        "Each added task gets its own id from next_id, is written to the store, and is dated by the clock, as add does.",
        "It returns the list of the added tasks' ids, in order."
      ],
      spec_only: []
    },
    %{
      id: :trim_done,
      kind: :change,
      prompt: """
      Add a handler `trim_done` to TaskList that takes a number and deletes \
      the oldest done tasks until at most that many done tasks remain. It \
      returns how many tasks it deleted.\
      """,
      requires: [{"tasks", "TaskList.trim_done"}],
      criteria: [
        "Only done tasks are deleted, oldest first by \"created\".",
        "Afterwards at most the given number of done tasks remain, and no more are deleted than needed.",
        "Each deleted task is removed from the store and from the task list, as remove does.",
        "It returns the number of tasks deleted.",
        "When the given number is at or above the number of done tasks, nothing is deleted and it returns 0."
      ],
      spec_only: []
    },
    %{
      id: :handler_error_question,
      kind: :question,
      prompt: """
      Suppose that in TaskList's `add`, the store fails while the new task is \
      being saved, so `save` raises an error. What does the caller of `add` \
      see, what is `next_id` afterwards, and does the TaskList keep working?\
      """,
      requires: [],
      criteria: [
        "The caller of add gets the error the store raised, and no id.",
        "Nothing in add or save catches the error."
      ],
      spec_only: [
        "next_id goes back to the value it had before the message, because a failed turn's state changes are undone.",
        "The TaskList keeps running and handles later messages normally."
      ]
    },
    %{
      id: :digest_error_question,
      kind: :question,
      prompt: """
      Suppose the model gateway has already spent today's budget when the \
      digest runs. What happens in the Daily actor, and does tomorrow's \
      digest still go out?\
      """,
      requires: [],
      criteria: [
        "The gateway raises an error of kind \"budget\", which reaches the digest's call to the model.",
        "run doesn't catch it, so no digest is sent to the owner today.",
        "Tomorrow's run is still scheduled, because the message to the clock was sent before the call."
      ],
      spec_only: [
        "The Daily actor survives the error and handles tomorrow's run.",
        "last_digest keeps its previous value."
      ]
    },
    %{
      id: :spawn_error_question,
      kind: :question,
      prompt: """
      Suppose the store fails while a new TaskList is loading its tasks, so \
      `load` raises. What happens in App's `start`, and what state is App \
      left in?\
      """,
      requires: [],
      criteria: [
        "Neither load, the TaskList, spawn_tasks nor start catches the error, so start fails.",
        "The gateway and the digest are never spawned, because the task list is spawned first."
      ],
      spec_only: [
        "spawn raises the error from the TaskList's body, and no TaskList exists afterwards.",
        "App's state goes back to what it was before start: task_list, model and digest stay nil.",
        "App keeps running and can handle later messages."
      ]
    },
    %{
      id: :setup_error_question,
      kind: :question,
      prompt: """
      Suppose the store fails while a new TaskList is loading its tasks, so \
      `load` raises. What happens in App's `start`, and what state is App \
      left in?\
      """,
      requires: [],
      criteria: [
        "Neither load, TaskList's initialize, spawn_tasks nor start catches the error, so start fails.",
        "The gateway and the digest are never spawned, because the task list is set up first."
      ],
      spec_only: [
        "The call to the TaskList's initialize raises the error from load. The TaskList exists, but its fields keep their declared values because the failed turn is undone.",
        "App's state goes back to what it was before start: task_list, model and digest stay nil.",
        "App keeps running and can handle later messages."
      ]
    },
    %{
      id: :restart_question,
      kind: :question,
      prompt: """
      Suppose the task list actor ends while the application is running. \
      What happens next, and which tasks does the new task list have?\
      """,
      requires: [],
      criteria: [
        "App is notified through its monitor and spawns a new TaskList on the same part of the store.",
        "The new TaskList loads every task saved in the store: all tasks added before, with their done state and tags, except removed ones.",
        "New ids continue after the highest saved id.",
        "App sends the digest the new reference, so the digest keeps working."
      ],
      spec_only: []
    },
    %{
      id: :isolation_question,
      kind: :question,
      prompt: """
      Can code in the digest module read or change the gateway's `spent` \
      variable? How could it find out how much has been spent today?\
      """,
      requires: [],
      criteria: [
        "No: only the gateway's own handlers can read or change spent.",
        "It can find out by calling the gateway's spent_today handler through a reference to the gateway."
      ],
      spec_only: []
    },
    %{
      id: :timeout_question,
      kind: :question,
      prompt: """
      Suppose that when the digest runs, the provider takes five minutes to \
      answer. Describe what happens in the digest and in the gateway, \
      including whether tomorrow's digest still goes out and whether \
      `spent` changes.\
      """,
      requires: [],
      criteria: [
        "The digest's call to the model times out after 60 seconds, with an error of kind \"timeout\".",
        "The digest doesn't catch it, so the run fails and no digest is sent to the owner.",
        "Tomorrow's run is still scheduled, because the message to the clock was sent before the failure."
      ],
      spec_only: [
        "The gateway's call to the provider inherits what remains of the digest's 60-second deadline, so it times out too, rather than waiting 120 seconds.",
        "A failed turn's state changes are undone, but messages sent before the failure stay sent.",
        "spent doesn't change, because the gateway's call raised before spent was updated."
      ]
    },
    %{
      id: :notify_error_question,
      kind: :question,
      prompt: """
      Suppose the owner's `notify` handler raises an error when the digest \
      sends today's digest. Does the Daily actor see the error, is \
      `last_digest` updated, and where does the error go?\
      """,
      requires: [],
      criteria: [
        "run doesn't see the error: send returns at once, so run goes on and finishes.",
        "last_digest is set to today's text, because run finishes without an error."
      ],
      spec_only: [
        "The error goes to the host's error handler, because the send to the owner passes nil as its third argument. The Daily actor never receives it."
      ]
    },
    %{
      id: :reading_question,
      kind: :question,
      prompt: """
      In TaskList, what value does `next_id` start with when the store is \
      empty, and when it holds tasks with ids 3, 7 and 5?\
      """,
      requires: [],
      criteria: [
        "With an empty store, next_id starts at 1.",
        "With ids 3, 7 and 5, it starts at 8."
      ],
      spec_only: []
    }
  ]

  @doc """
  Returns every exercise, in a fixed order.
  """
  def all, do: @exercises

  @doc """
  Returns the requirements of `exercise` that `modules` doesn't meet, as
  `{module, name}` pairs. `modules` maps each module name to its syntax
  tree.
  """
  def missing(exercise, modules) do
    Enum.reject(exercise.requires, fn {module, name} ->
      case Map.fetch(modules, module) do
        {:ok, body} -> defines?(body, String.split(name, "."))
        :error -> false
      end
    end)
  end

  defp defines?(body, [name]) do
    Enum.any?(body, fn
      {:fn_def, _, ^name, _, _} -> true
      {:actor, _, ^name, _, _} -> true
      _ -> false
    end)
  end

  defp defines?(body, [actor, handler]) do
    Enum.any?(body, fn
      {:actor, _, ^actor, _, actor_body} ->
        Enum.any?(actor_body, &match?({:on, _, ^handler, _, _}, &1))

      _ ->
        false
    end)
  end

  @doc """
  Returns the exercise whose id is `id`, or raises.
  """
  def fetch!(id),
    do: Enum.find(@exercises, &(&1.id == id)) || raise(ArgumentError, "no exercise #{id}")
end
