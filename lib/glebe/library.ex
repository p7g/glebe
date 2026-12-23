defmodule Glebe.Library do
  @moduledoc """
  Holds the standard library: Glebe modules at paths that start with
  `glebe/`, which any module can import without loading them itself.
  No other module can take their paths, and `docs(path)` returns their
  doc comments (see `Glebe.Docs`).

    * `glebe/clock` - `now` and `after`, over a `Glebe.Clock`.
    * `glebe/store` - `get`, `put`, `delete`, `keys`, `keys_under` and
      `scope`, over a `Glebe.Store`.
    * `glebe/random` - `int`, `float` and `bytes`, over a `Glebe.Random`.
    * `glebe/http` - `request`, `get`, `post`, `scope` and `header`, over
      a `Glebe.HTTP`, and `stream`, `next`, `rest` and `close`, for a
      body as it arrives.
    * `glebe/sse` - a parser for server-sent events written in Glebe:
      `new` and `feed`.
    * `glebe/files` - `append`, `read`, `size`, `write`, `delete` and
      `append_only`, over a `Glebe.Files`.
    * `glebe/socket` - `connect`, `scope`, `write`, `next` and `close`,
      over a `Glebe.Socket` and its connections.
    * `glebe/websocket` - a WebSocket client written in Glebe on
      `glebe/socket`: `open`, `write`, `ping` and `close`, and the actor
      `Client` that `open` spawns.
    * `glebe/runtimes` - `start` and `within`, over a `Glebe.Runtimes`,
      and `spawn`, `usage`, `limits`, `watch`, `registry` and `stop`,
      over the runtime references it returns.
    * `glebe/listener` - `serve`, `address`, `respond` and `header`, over
      a `Glebe.Listener`.
    * `glebe/secrets` - `get`, `names` and `only`, over a
      `Glebe.Secrets`.
    * `glebe/sandbox` - `run`, `run_bytes`, `within` and `allowed`, over
      a `Glebe.Sandbox`.

  Each function of the modules over a native sends one message with
  `call` and returns the reply, so a mistake in a message's name or
  arguments fails when the module that uses it is loaded, not when the
  message arrives.
  """

  @dir Path.expand("../../priv/library", __DIR__)
  @files Path.wildcard(Path.join(@dir, "*.glebe"))

  for file <- @files, do: @external_resource(file)

  @sources Map.new(@files, &{"glebe/" <> Path.basename(&1, ".glebe"), File.read!(&1)})

  @doc "Returns true when `path` names a module in the standard library."
  def library?(path), do: Map.has_key?(@sources, path)

  @doc "Returns a map from each standard library module's path to its source."
  def sources, do: @sources

  # Recompile when a library file is added or removed, which
  # @external_resource doesn't catch.
  @doc false
  def __mix_recompile__?, do: Path.wildcard(Path.join(@dir, "*.glebe")) != @files
end
