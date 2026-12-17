defmodule Experiments.Harness.CLI do
  @moduledoc """
  Runs a model through the `claude` command line, headless.

  Each call runs in an empty directory with every customization, tool and
  MCP server turned off, so the model sees only our system prompt and the
  command line's own fixed context.
  """

  @doc """
  Sends `message` to `model` and returns `{:ok, reply}` or `{:error,
  reason}`. `reply` is a map with `:text`, `:structured` (with
  `:json_schema`), `:session_id`, `:usage`, `:models` (the models that
  served it) and `:cost_usd`.

  Options:

    * `:system` - the system prompt. Sent with the first message only;
      a resumed session keeps the one it started with.
    * `:session_id` - a UUID to start a new session under.
    * `:resume` - the id of a session to continue.
    * `:effort` - the effort level.
    * `:json_schema` - a JSON schema, as a map, the reply must follow.
    * `:dir` - the empty directory to run in.
  """
  def ask(model, message, opts) do
    args =
      ["-p", message, "--model", model, "--output-format", "json"] ++
        ["--safe-mode", "--tools", "", "--strict-mcp-config"] ++
        session_args(opts) ++
        opt_args(opts, :system, "--system-prompt") ++
        opt_args(opts, :effort, "--effort") ++
        json_schema_args(opts)

    # Give the command an empty stdin. Otherwise it waits for input before
    # it starts.
    shell_args = ["-c", ~s(exec claude "$@" < /dev/null), "claude" | args]

    case System.cmd("sh", shell_args, cd: Keyword.fetch!(opts, :dir), stderr_to_stdout: false) do
      {out, 0} -> decode(out)
      {out, status} -> {:error, "claude exited with #{status}: #{String.slice(out, -2000, 2000)}"}
    end
  end

  defp session_args(opts) do
    cond do
      id = opts[:resume] -> ["--resume", id]
      id = opts[:session_id] -> ["--session-id", id]
      true -> ["--no-session-persistence"]
    end
  end

  defp opt_args(opts, key, flag) do
    case opts[key] do
      nil -> []
      value -> [flag, value]
    end
  end

  defp json_schema_args(opts) do
    case opts[:json_schema] do
      nil -> []
      schema -> ["--json-schema", JSON.encode!(schema)]
    end
  end

  # The command line can print warnings before its JSON, so read the last
  # line.
  defp decode(out) do
    line = out |> String.trim() |> String.split("\n") |> List.last()

    case JSON.decode(line || "") do
      {:ok, %{"is_error" => false} = d} ->
        {:ok,
         %{
           text: d["result"],
           structured: d["structured_output"],
           session_id: d["session_id"],
           usage: d["usage"],
           models: Map.keys(d["modelUsage"] || %{}),
           cost_usd: d["total_cost_usd"]
         }}

      {:ok, d} ->
        {:error, "claude reported an error: #{inspect(d["result"] || d)}"}

      {:error, _} ->
        {:error, "unreadable output: #{String.slice(out, -2000, 2000)}"}
    end
  end

  @doc """
  Returns a new random UUID, for `:session_id`.
  """
  def uuid do
    <<a::32, b::16, c::16, d::16, e::48>> = :crypto.strong_rand_bytes(16)
    c = Bitwise.bor(Bitwise.band(c, 0x0FFF), 0x4000)
    d = Bitwise.bor(Bitwise.band(d, 0x3FFF), 0x8000)

    [a, b, c, d, e]
    |> Enum.zip([8, 4, 4, 4, 12])
    |> Enum.map_join("-", fn {n, w} ->
      n |> Integer.to_string(16) |> String.pad_leading(w, "0")
    end)
    |> String.downcase()
  end
end
