defmodule Glebe.Sandbox do
  @moduledoc """
  A native actor that runs programs in an operating system sandbox:
  Seatbelt (`sandbox-exec`) on macOS and bubblewrap on Linux.

      {:ok, sandbox} =
        Glebe.Sandbox.start(rt,
          read: ["/srv/repo"],
          write: ["/srv/tasks"],
          env: %{"PATH" => "/usr/bin:/bin", "LANG" => "C.UTF-8"}
        )

  A sandboxed program sits outside the capability model: whatever the
  operating system lets it reach, it reaches without a reference. So a
  run reaches only what its reference names. It reads the system
  directories, which hold programs and libraries, and the reference's
  readable directories. It writes only the reference's writable
  directories, and a temporary directory of its own, named by `TMPDIR`,
  which is removed when the run ends. It gets only `TMPDIR` and the
  reference's environment variables, and inherits none from the host.
  It has no network: no connection out, none to loopback, no listener on
  any TCP or UDP address, and no DNS.

  On macOS a run may bind and connect to Unix sockets whose real path
  lies in its writable directories, `TMPDIR` included, so the programs
  of one run can talk to each other. It reaches no other Unix socket.
  Seatbelt can't confine a TCP listener to loopback, which is why a run
  can't listen on TCP at all. On Linux a seccomp filter refuses every
  Unix socket, since a network namespace doesn't cover them and a
  read-only mount doesn't stop a connection to a socket inside it.

  A Unix socket's path holds at most 104 bytes on macOS and 108 on
  Linux, so a program should name a short one, such as a relative path
  from its working directory.

  Each run has limits: CPU seconds for each process, the resident
  memory of all its processes together, wall-clock seconds, and the
  bytes of stdout and of stderr kept. The guest docs of the library
  module, `docs("glebe/sandbox")`, say how a run reports each.

  On macOS a process that both leaves its process group and outlives
  its parent may escape the kill at a limit; the CPU limit still ends
  it. On Linux the PID namespace ends every process with the run.

  The actor handles each run in a process of its own, so a slow program
  delays only its own caller.

  ## Unconfined mode

  The start option `dangerously_unconfined: true` runs each program
  directly, with no Seatbelt or bubblewrap. A run keeps its working
  directory, its environment, its own `TMPDIR`, its limits and the kill
  of its process group, and a reference still checks every directory
  against what it allows. But the operating system confines nothing: a
  program reads and writes whatever the host's user can, and reaches
  the network.

  It exists for tests that already run inside a sandbox, such as a test
  suite run as a project, since macOS refuses to apply a sandbox inside
  a sandbox. There the outer sandbox confines the whole run. Never use
  it to run untrusted code.

  Only this start option turns it on. No guest message, scope or
  library function can, and every reference to a sandbox started
  without it stays confined. `allowed()` returns `"confined": false`
  for every reference to an unconfined sandbox, and the sandbox logs a
  warning when it starts.
  """

  use Glebe.Native,
    path: "glebe/sandbox",
    doc: """
    Runs programs in an operating system sandbox that reaches only the
    directories, environment variables and limits its reference allows,
    with no network. Guest code reaches it through the functions of the
    library module glebe/sandbox, whose docs describe runs, scopes and
    errors.
    """,
    handlers: [
      {"run(program, args, dir)", "Runs a program; see `Sandbox.run`."},
      {"run_bytes(program, args, dir)", "Runs a program; see `Sandbox.run_bytes`."},
      {"within(scope)", "Returns a reference that allows less; see `Sandbox.within`."},
      {"allowed()", "Returns what the reference allows; see `Sandbox.allowed`."}
    ]

  require Logger

  alias Glebe.Native
  alias Glebe.Sandbox.{Policy, Run}

  @limits %{"cpu" => :cpu, "memory" => :memory, "wall" => :wall, "output" => :output}

  @defaults [
    read: [],
    write: [],
    env: %{},
    cpu: 60,
    memory: 1024 * 1024 * 1024,
    wall: 120,
    output: 1024 * 1024,
    max_runs: 4,
    poll: 100,
    dangerously_unconfined: false
  ]

  @doc """
  Starts the sandbox in the runtime `rt`. Returns what
  `Glebe.Native.start/3` returns, with a `type` error for an option that
  isn't valid and a `sandbox` error when this machine has no sandbox.
  Its options:

    * `:read` - the directories a run may read, as absolute paths. None
      by default.
    * `:write` - the directories a run may read and write. None by
      default.
    * `:env` - a map from environment variable name to value, the only
      variables a run gets. None by default.
    * `:system` - the directories every run reads to load programs and
      libraries, which no reference can narrow. On macOS by default
      `/usr`, `/bin`, `/sbin`, `/System`, `/etc`, `/var/select` and
      `/Library/Developer/CommandLineTools`; on Linux `/usr`, `/bin`,
      `/sbin`, `/etc` and the `/lib` directories. Those that don't
      exist are skipped.
    * `:cpu` - the most CPU seconds of each process. 60 by default. A
      host that runs under a lower hard limit caps each run at that.
    * `:memory` - the most bytes of resident memory, all of a run's
      processes together. 1 GiB by default.
    * `:wall` - the most wall-clock seconds of a run. 120 by default.
    * `:output` - the most bytes of stdout, and of stderr, a run keeps.
      1 MiB by default.
    * `:max_runs` - runs at once; one more fails with reason `"busy"`.
      4 by default.
    * `:poll` - milliseconds between checks of a run's memory. 100 by
      default.
    * `:bwrap` - the path of `bwrap` on Linux. Found on `PATH` by
      default.
    * `:dangerously_unconfined` - when `true`, runs each program with
      no operating system sandbox at all; see "Unconfined mode". Only
      for tests that already run inside a sandbox, never for untrusted
      code. `false` by default.

  Each directory is resolved to its real path, and must exist.
  """
  def start(rt, opts \\ []), do: Native.start(rt, __MODULE__, opts)

  @impl Native
  def init(opts) do
    opts = Keyword.merge(@defaults, opts)
    confined = opts[:dangerously_unconfined] != true

    with true <-
           is_boolean(opts[:dangerously_unconfined]) ||
             {:error, type("dangerously_unconfined is a boolean")},
         {:ok, platform} <- platform(),
         {:ok, tools} <- tools(platform, confined, opts),
         {:ok, read} <- directories(opts[:read], "read"),
         {:ok, write} <- directories(opts[:write], "write"),
         {:ok, env} <- env(opts[:env]),
         :ok <- positive(opts, [:cpu, :memory, :wall, :output, :max_runs, :poll]) do
      system = Policy.system(Keyword.get(opts, :system, Policy.system_defaults(platform)))
      tmp = Path.join(System.tmp_dir!(), "glebe-sandbox")
      File.mkdir_p!(tmp)
      File.chmod!(tmp, 0o700)

      if not confined do
        Logger.warning(
          "Glebe.Sandbox started unconfined: its programs run with no operating system " <>
            "sandbox. Use this only in tests that already run inside a sandbox."
        )
      end

      {:ok,
       %{
         ctx:
           Map.merge(tools, %{
             platform: platform,
             system: system,
             tmp: tmp,
             poll: opts[:poll],
             owner: self(),
             confined: confined
           }),
         env: env,
         root: %{
           read: Enum.uniq(read ++ write),
           write: write,
           env: Map.keys(env) |> Enum.sort(),
           cpu: opts[:cpu],
           memory: opts[:memory],
           wall: opts[:wall],
           output: opts[:output]
         },
         max_runs: opts[:max_runs],
         pending: %{}
       }}
    end
  end

  defp platform do
    case :os.type() do
      {:unix, :darwin} -> {:ok, :macos}
      {:unix, :linux} -> {:ok, :linux}
      other -> {:error, sandbox("unavailable", "no sandbox for #{inspect(other)}")}
    end
  end

  # Returns the paths of the programs a run uses outside the sandbox.
  # An unconfined sandbox needs neither the sandbox program nor the
  # seccomp filter.
  defp tools(platform, confined, opts) do
    tool =
      case platform do
        _ when not confined -> nil
        :macos -> "/usr/bin/sandbox-exec"
        :linux -> Keyword.get_lazy(opts, :bwrap, fn -> System.find_executable("bwrap") end)
      end

    found =
      Map.new(
        [env_path: "env", ps: "ps", kill: "kill", cat: "cat", mkfifo: "mkfifo"],
        fn {key, name} -> {key, executable(name)} end
      )

    cond do
      confined and (tool == nil or not File.exists?(tool)) ->
        {:error, sandbox("unavailable", "the sandbox program #{inspect(tool)} wasn't found")}

      confined and platform == :linux and Policy.arch() == nil ->
        {:error, sandbox("unavailable", "no seccomp filter for this machine")}

      Enum.any?(found, fn {_, path} -> path == nil end) ->
        {:error, sandbox("unavailable", "env, ps, kill, cat or mkfifo wasn't found")}

      true ->
        seccomp = if confined and platform == :linux, do: Policy.seccomp(Policy.arch())
        {:ok, Map.merge(found, %{tool: tool, seccomp: seccomp})}
    end
  end

  # Prefer the system's copy in /bin or /usr/bin, whose flags we know.
  defp executable(name) do
    Enum.find(["/bin/" <> name, "/usr/bin/" <> name], &File.exists?/1) ||
      System.find_executable(name)
  end

  defp directories(paths, what) when is_list(paths) do
    Enum.reduce_while(paths, {:ok, []}, fn path, {:ok, acc} ->
      case is_binary(path) && Policy.directory(path) do
        {:ok, dir} -> {:cont, {:ok, [dir | acc]}}
        {:error, message} -> {:halt, {:error, type("#{what}: " <> message)}}
        false -> {:halt, {:error, type("#{what}: a directory is a string")}}
      end
    end)
    |> case do
      {:ok, dirs} -> {:ok, dirs |> Enum.reverse() |> Enum.uniq()}
      error -> error
    end
  end

  defp directories(_, what), do: {:error, type("#{what} is a list of directories")}

  defp env(map) when is_map(map) do
    if Enum.all?(map, fn {name, value} -> env_name?(name) and text?(value) end),
      do: {:ok, map},
      else: {:error, type("env maps names of letters, digits and _ to strings without NUL")}
  end

  defp env(_), do: {:error, type("env is a map from name to value")}

  defp env_name?(name), do: is_binary(name) and name =~ ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/

  defp text?(value),
    do: is_binary(value) and String.valid?(value) and not String.contains?(value, <<0>>)

  defp positive(opts, keys) do
    case Enum.find(keys, &(not (is_number(opts[&1]) and opts[&1] > 0))) do
      nil -> :ok
      key -> {:error, type("#{key} is a positive number")}
    end
  end

  # The pending map holds each waiting caller's `from`.
  @impl Native
  def references(state), do: Map.values(state.pending)

  @impl Native
  def handle_message({op, program, args, dir}, from, state) when op in [:run, :run_bytes] do
    scope = scope(state, from)

    with :ok <- command(program, args),
         {:ok, dir} <- reach_dir(dir, scope),
         :ok <- room(state) do
      env = Map.new(scope.env, &{&1, Map.fetch!(state.env, &1)})
      run_scope = %{scope | env: env}
      ctx = state.ctx
      bytes? = op == :run_bytes

      {_pid, monitor} =
        spawn_monitor(fn -> work(ctx, run_scope, program, args, dir, bytes?, from) end)

      {:noreply, put_in(state.pending[monitor], from)}
    else
      {:error, error} -> {:error, error, state}
    end
  end

  def handle_message({:within, narrower}, from, state) do
    case narrow(scope(state, from), narrower) do
      {:ok, scope} -> {:reply, Native.facet_ref({:scope, scope}), state}
      {:error, error} -> {:error, error, state}
    end
  end

  def handle_message({:allowed}, from, state) do
    scope = scope(state, from)

    {:reply,
     %{
       "read" => scope.read,
       "write" => scope.write,
       "system" => Enum.map(state.ctx.system, &elem(&1, 1)),
       "env" => scope.env,
       "cpu" => scope.cpu,
       "memory" => scope.memory,
       "wall" => scope.wall,
       "output" => scope.output,
       "confined" => state.ctx.confined
     }, state}
  end

  def handle_message(message, _from, state)
      when is_tuple(message) and elem(message, 0) in [:run, :run_bytes] do
    op = elem(message, 0)
    {:error, type("(:#{op}, program, args, dir) takes three arguments"), state}
  end

  def handle_message(_message, _from, state) do
    {:error,
     %{
       "kind" => "no_handler",
       "message" =>
         "a sandbox takes (:run, program, args, dir), (:run_bytes, program, args, dir), " <>
           "(:within, scope) and (:allowed,)"
     }, state}
  end

  @impl Native
  def handle_info({:DOWN, monitor, :process, _pid, reason}, state) do
    case Map.pop(state.pending, monitor) do
      {nil, _} ->
        {:noreply, state}

      {from, pending} ->
        # A worker that ended without replying failed before it could.
        if reason != :normal,
          do: Native.reply_error(from, sandbox("internal", "the run's worker ended"))

        {:noreply, %{state | pending: pending}}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  # A reference's facet is `{:scope, scope}`; one from `start/2` has
  # none, and reaches the host's whole scope.
  defp scope(state, from) do
    case Native.facet(from) do
      {:scope, scope} -> scope
      nil -> state.root
    end
  end

  defp command(program, args) do
    cond do
      not (is_binary(program) and byte_size(program) in 1..4096 and text?(program)) ->
        {:error, type("a program is a string of 1 to 4096 bytes without NUL")}

      not (is_list(args) and Enum.all?(args, &text?/1)) ->
        {:error, type("args is a list of strings without NUL")}

      true ->
        :ok
    end
  end

  defp reach_dir(dir, scope) do
    with true <- is_binary(dir) || {:error, type("a directory is a string")},
         {:ok, real} <- wrap(Policy.directory(dir)) do
      if Policy.inside_any?(real, scope.read),
        do: {:ok, real},
        else: {:error, sandbox("outside", "#{inspect(dir)} is outside what this reference reads")}
    end
  end

  defp wrap({:ok, value}), do: {:ok, value}
  defp wrap({:error, message}), do: {:error, sandbox("not_found", message)}

  defp room(state) do
    if map_size(state.pending) < state.max_runs,
      do: :ok,
      else: {:error, sandbox("busy", "#{state.max_runs} runs are already going")}
  end

  # Returns `{:ok, scope}` with `scope` narrowed by the guest map
  # `narrower`, or an error when it would allow anything `scope` doesn't.
  defp narrow(scope, narrower) when is_map(narrower) do
    keys = ["read", "write", "env" | Map.keys(@limits)]

    with [] <- Map.keys(narrower) -- keys,
         {:ok, read} <- narrow_dirs(narrower, "read", scope.read),
         {:ok, write} <- narrow_dirs(narrower, "write", scope.write),
         :ok <- writable_readable(write, read),
         {:ok, env} <- narrow_env(narrower, scope.env),
         {:ok, limits} <- narrow_limits(narrower, scope) do
      {:ok, Map.merge(%{scope | read: read, write: write, env: env}, limits)}
    else
      [key | _] when is_binary(key) ->
        {:error,
         type(
           "a scope takes \"read\", \"write\", \"env\", \"cpu\", \"memory\", \"wall\" and \"output\", not #{inspect(key)}"
         )}

      [key | _] ->
        {:error, type("a scope's keys are strings, not #{inspect(key)}")}

      {:error, error} ->
        {:error, error}
    end
  end

  defp narrow(_scope, _narrower), do: {:error, type("a scope is a map")}

  defp narrow_dirs(narrower, key, current) do
    case Map.fetch(narrower, key) do
      :error ->
        {:ok, current}

      {:ok, paths} ->
        with {:ok, dirs} <- directories(paths, key) do
          case Enum.find(dirs, &(not Policy.inside_any?(&1, current))) do
            nil ->
              {:ok, dirs}

            dir ->
              {:error,
               sandbox("outside", "#{key}: #{inspect(dir)} is outside what this reference allows")}
          end
        end
    end
  end

  defp writable_readable(write, read) do
    case Enum.find(write, &(not Policy.inside_any?(&1, read))) do
      nil ->
        :ok

      dir ->
        {:error,
         type(
           "#{inspect(dir)} is writable but not readable; narrow \"write\" along with \"read\""
         )}
    end
  end

  defp narrow_env(narrower, current) do
    case Map.fetch(narrower, "env") do
      :error ->
        {:ok, current}

      {:ok, names} when is_list(names) ->
        case Enum.find(names, &(not (is_binary(&1) and &1 in current))) do
          nil ->
            {:ok, names |> Enum.uniq() |> Enum.sort()}

          name when is_binary(name) ->
            {:error, sandbox("outside", "env: this reference doesn't pass #{inspect(name)}")}

          name ->
            {:error, type("env: a variable's name is a string, not #{inspect(name)}")}
        end

      {:ok, _} ->
        {:error, type("env is a list of names")}
    end
  end

  defp narrow_limits(narrower, scope) do
    Enum.reduce_while(@limits, {:ok, %{}}, fn {key, field}, {:ok, acc} ->
      current = Map.fetch!(scope, field)

      case Map.fetch(narrower, key) do
        :error ->
          {:cont, {:ok, Map.put(acc, field, current)}}

        {:ok, value} when is_number(value) and value > 0 and value <= current ->
          {:cont, {:ok, Map.put(acc, field, value)}}

        {:ok, value} when is_number(value) and value > 0 ->
          {:halt, {:error, over("#{key} #{value} is above this reference's #{current}")}}

        {:ok, _} ->
          {:halt, {:error, type("#{key} is a positive number")}}
      end
    end)
  end

  # Runs in a process of its own and answers the caller.
  defp work(ctx, scope, program, args, dir, bytes?, from) do
    case Run.run(ctx, scope, program, args, dir, bytes?) do
      {:ok, result} -> Native.reply(from, result)
      {:error, message} -> Native.reply_error(from, sandbox("failed", message))
    end
  end

  defp sandbox(reason, message),
    do: %{"kind" => "sandbox", "message" => message, "reason" => reason}

  defp over(message), do: %{"kind" => "limits", "message" => message}

  defp type(message), do: %{"kind" => "type", "message" => message}
end
