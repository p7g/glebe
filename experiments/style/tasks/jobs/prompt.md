Write a job queue in Glebe. Workers in other programs ask it for work and report back.

The host spawns `app.App`, the actor `App` in the module `app`, and calls it with these messages. Each `now` is a time in seconds, given by the caller. Jobs are numbered from 1.

- `(:initialize,)` comes first, once.
- `(:submit, title, now)` adds a job that waits for a worker, and returns its number.
- `(:claim, worker, now)` gives the waiting job with the lowest number to `worker`, a name. The job is now running. Returns `(number, title)`, or nil when no job is waiting.
- `(:finish, number, result, now)` marks a running job as done.
- `(:fail, number, reason, now)` records that a running job failed. It waits for a worker again, but the third time it fails it stays failed.
- `(:cancel, number, reason)` cancels a job that is waiting or running.
- `(:expire, now)` fails every job that has been running for 60 seconds or more, as `:fail` does, with the reason `timed out`. Returns how many it failed.
- `(:show, number)` returns a line of text about the job, one of:
  - `#1 resize: waiting`
  - `#1 resize: waiting, failed 2 times, last: disk full`
  - `#1 resize: running on w1 since 40`
  - `#1 resize: done by w1 in 12s: 3 files`
  - `#1 resize: failed 3 times, last: disk full`
  - `#1 resize: cancelled: not needed`
  A job that failed once says `failed 1 times`.
- `(:summary,)` returns `(waiting, running, done, failed, cancelled)`, the number of jobs in each state.

A number that no job has raises an error of kind `not_found`. A `:finish`, `:fail` or `:cancel` that the job's state doesn't allow raises one of kind `wrong_state` and changes nothing.
