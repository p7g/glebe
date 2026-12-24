Write three services in Glebe that share one allowance: search, mail and export. Each person has a number of credits a day, and every use of a service costs some.

Search, mail and export are an actor each, and so is the allowance. The host spawns `app.App`, the actor `App` in the module `app`, which starts them, and calls it with these messages:

- `(:initialize, backend, credits)` comes first, once. `backend` is a reference to a program of the host that does the real work, and `credits` is how many credits a day each person has.
- `(:search, user, query)` costs 1 credit. It returns what `call(backend, (:find, query))` returns.
- `(:mail, user, to, text)` costs 2 credits. It calls `(:deliver, to, text)` on the backend and returns nil.
- `(:mail_all, user, list, text)` mails everyone in `list`, in order, at 2 credits each. It stops when the credits don't cover the next one, and returns how many were mailed.
- `(:export, user, name)` costs 10 credits. It returns what `call(backend, (:render, name))` returns.
- `(:left, user)` returns how many credits someone has left today.
- `(:top_up, user, n)` gives someone `n` more credits for today.
- `(:used,)` returns a map from each service's name, `"search"`, `"mail"` and `"export"`, to the credits spent on it today by everyone.
- `(:new_day,)` starts a new day: everyone has the daily number of credits again, and nothing is used.

Someone without enough credits gets an error of kind `no_credits`, and the backend isn't called. When the backend raises an error, the credits for that call are given back and the error reaches the caller. In `:mail_all`, that also ends the mailing, and the mails already delivered stay paid for.
