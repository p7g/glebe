Write a chat service in Glebe. It has many rooms, and people join, leave and talk in them.

The host spawns `app.App`, the actor `App` in the module `app`, and calls it with these messages:

- `(:initialize,)` comes first, once.
- `(:open, room, topic)` opens a room named `room`. Raises `exists` when it is already open.
- `(:join, room, user, client)` adds `user`, a name, to the room. `client` is a reference to that person's program. Raises `already_member` for a member.
- `(:leave, room, user)` takes them out of the room again.
- `(:post, room, user, text)` posts a message and returns its number, counted from 1 in each room. Every other member's client is sent `(:message, room, number, user, text)`.
- `(:history, room, n)` returns the latest `n` messages, oldest first, each as `"1 ann: hello"`. A room keeps its latest 50 messages.
- `(:members, room)` returns the names of the members, in the order they joined.
- `(:mute, room, user)` and `(:unmute, room, user)` stop a member from posting there and let them post again. A muted member who posts gets the error `muted`.
- `(:topic, room, text)` changes the topic, and every member's client is sent `(:topic, room, text)`.
- `(:show, room)` returns a line such as `lobby: welcome, 2 members, 5 messages`, where the messages are all that were ever posted.
- `(:rooms,)` returns the names of the open rooms, sorted.
- `(:disconnect, user)` takes someone out of every room they are in, and returns how many that was.
- `(:close, room)` sends every member's client `(:closed, room)` and ends the room. Its name can be opened again, as a new room.

A message about a room that isn't open raises an error of kind `not_found`. A `:leave`, `:post`, `:mute` or `:unmute` for someone who isn't in the room raises one of kind `not_member`.
