The modules above run a support desk. The host spawned `desk.Desk` and called `(:initialize,)`. It has been running for months and holds many tickets, open and closed.

Add teams. Each team has its own members, its own limit, and can be paused:

- `(:create_team, team, limit)` makes a team named `team`, with no members. `limit` is how many open tickets one of its members can have in this team at once. Raises `exists` when there is already one.
- `(:add_member, team, agent)` adds someone to a team. Adding a member again changes nothing.
- `(:open_in, team, customer, subject)` opens a ticket in a team and returns its number. `(:open, customer, subject)` still works, and opens it in the team `general`.
- `(:pause, team, reason)` and `(:resume, team)` stop a team from taking new tickets and let it take them again. While it is paused, opening a ticket in it, or moving one to it, raises `paused`, with the reason in the error's message.
- `(:move, number, team)` moves an open ticket to another team. Nobody is assigned to it afterwards.
- `(:assign, number, agent)` now raises `not_member` when the agent isn't in the ticket's team, and `busy` when they already have the team's limit of open tickets there. Assigning a ticket to the agent who has it already changes nothing.
- `(:show, number)` now ends with the team in brackets: `#1 ann: printer broken (open, with bob, 2 replies) [general]`.
- `(:team, team)` returns a line such as `general: 3 open, 0 members, limit 100`, and `general: 3 open, 0 members, limit 100, paused: holiday` while it is paused.

The team `general` is there from the start, with the limit 100. Anyone can be assigned to its tickets without being a member. Every ticket that exists already belongs to it. A team that doesn't exist raises `not_found`.

The desk that is running must keep its tickets. The host will register your modules and then call `(:upgrade, {})` once on the running desk's control capability, and it does nothing else. A desk that is spawned afresh must work too.
