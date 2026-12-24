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
  any TCP or UDP address, and no DNS. The one exception is a few loopback
  ports, when the host allows them; see "Ports".

  On macOS a run may bind and connect to Unix sockets whose real path
  lies in its writable directories, `TMPDIR` included, so the programs
  of one run can talk to each other. It reaches no other Unix socket.
  On Linux a seccomp filter refuses every Unix socket, since a network
  namespace doesn't cover them and a read-only mount doesn't stop a
  connection to a socket inside it.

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

  ## Ports

  With the start option `ports: 8`, each run gets 8 TCP ports of its own
  from `:port_range`, named by the environment variable `SANDBOX_PORTS`,
  separated by spaces. Its programs may listen on them at `127.0.0.1` and
  `::1`, and connect to them there. No other run going on at the same
  time gets the same ports or reaches them. Every other port, port 0
  included, stays refused, as do UDP and DNS.

  Other programs on the machine can connect to what a run listens on, and
  a run can connect to whatever else listens on its ports. We give a run
  only ports that nothing uses when it starts, so choose a range that no
  service starts in later. `:never_ports` makes the start fail when the
  range holds a port a run must never have.

  On macOS a program must set `SO_REUSEADDR` before it binds, as Node, Go
  and most servers do. A bind without it fails with `EADDRINUSE`, since
  the host holds each port at every address but the loopback ones. That
  hold keeps other machines out: Seatbelt can't tell `127.0.0.1` from
  the wildcard address or from the machine's address on a network. When
  the machine gets a new address, such as by joining a network, the host
  holds the ports there at the next poll. A run that listened there first
  is killed, and `"killed"` is then `"ports"`. Until that poll, `:poll`
  milliseconds away, other machines can connect to it.

  A process that escaped the kill, as described above, keeps its
  permission for its run's ports, and the host holds them no longer. It
  can then listen on them where other machines connect, until it ends, and
  reach a later run that gets the same ports. A range far larger than `:ports` times `:max_runs`
  makes that later run come late, since ports are given out in turn.

  Each run with ports opens about a socket per port and address of the
  machine, which count against the host's limit on open files.

  On Linux a run has a network namespace, whose loopback no other run or
  program shares. It may listen on any port there and gets
  `SANDBOX_PORTS` all the same. We haven't tested this on Linux.

  ## Browsers

  With the start option `browser: :chrome`, headless Chrome starts in a
  run on macOS. The option adds a fixed set of four Seatbelt rules, which
  we found by removing rules until Chrome 159 stopped working. The host
  can't pass rules of its own. Add Chrome's own directory,
  `/Applications/Google Chrome.app`, to `:read`, and give runs `:ports`
  if a page should load anything over HTTP.

  Every program of a run gets what the rules allow, not Chrome alone, so
  start a separate sandbox for browser tests and leave the option off
  elsewhere. A run can then also:

    * list the applications that are running, with their names, paths and
      process ids, and see which one is in front, through macOS's launch
      services. We found no way to start, change or end one.
    * look up and claim the names under which Chrome's processes find each
      other. A run that claims many of them could keep the user's own
      Chrome from starting while it lasts.
    * learn whether this is a virtual machine.

  It can't open a window, take a picture of the screen or list the open
  windows, since we leave out macOS's window server. So Chrome works
  only when a program drives it with `--remote-debugging-pipe`; with
  `--dump-dom` it crashes. It also needs `--headless=new`,
  `--no-sandbox`, because macOS refuses a sandbox inside a sandbox,
  `--use-mock-keychain`, and a `--user-data-dir` that the run may write,
  such as one in `TMPDIR`. Without Chrome's own sandbox, a page that
  breaks out of a renderer reaches what the run reaches.

  A sandbox on Linux refuses the option, since nobody has tried Chrome
  there. `allowed()` returns the browser's name under `"browser"`, or nil.
  Only the start option sets it: no guest message, scope or library
  function can.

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
    with no network but a few loopback ports when the host gives them.
    Guest code reaches it through the functions of the library module
    glebe/sandbox, whose docs describe runs, scopes and errors.
    """,
    handlers: [
      {"run(program, args, dir)", "Runs a program; see `Sandbox.run`."},
      {"run_bytes(program, args, dir)", "Runs a program; see `Sandbox.run_bytes`."},
      {"within(scope)", "Returns a reference that allows less; see `Sandbox.within`."},
      {"allowed()", "Returns what the reference allows; see `Sandbox.allowed`."}
    ]

  require Logger

  alias Glebe.Native
  alias Glebe.Sandbox.{Policy, Ports, Run}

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
    ports: 0,
    port_range: nil,
    never_ports: [],
    browser: nil,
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
    * `:ports` - how many loopback TCP ports each run gets, at most 64;
      see "Ports". 0 by default.
    * `:port_range` - the range the ports come from, such as
      `21000..21999`. Required when `:ports` isn't 0. It must lie above
      1023 and outside the range the system picks ports from, which starts
      at 49152 on macOS and usually at 32768 on Linux, and hold at least
      `:ports` times `:max_runs` ports.
    * `:never_ports` - a list of ports that `:port_range` must not hold.
      Name every port that a run must never reach or listen on.
    * `:browser` - `:chrome` to let headless Chrome run, on macOS only;
      see "Browsers" for what that exposes. nil by default.
    * `:poll` - milliseconds between checks of a run's memory and of the
      machine's addresses. 100 by default.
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
         :ok <- browser(opts[:browser], platform),
         {:ok, tools} <- tools(platform, confined, opts),
         {:ok, read} <- directories(opts[:read], "read"),
         {:ok, write} <- directories(opts[:write], "write"),
         {:ok, env} <- env(opts[:env]),
         :ok <- positive(opts, [:cpu, :memory, :wall, :output, :max_runs, :poll]),
         {:ok, range} <- port_range(opts, platform, confined) do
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
             browser: opts[:browser],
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
           output: opts[:output],
           ports: opts[:ports]
         },
         max_runs: opts[:max_runs],
         port_range: range,
         # Start anywhere, so that a restarted host doesn't give out the
         # ports of the runs before it first.
         next_port: range && Enum.random(range),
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

  defp browser(nil, _platform), do: :ok

  defp browser(browser, platform) do
    cond do
      browser not in Policy.browsers() ->
        {:error, type("browser is nil or one of #{inspect(Policy.browsers())}")}

      platform != :macos ->
        {:error, sandbox("unavailable", "a browser can run in a sandbox on macOS only")}

      true ->
        :ok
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

  # Returns `{:ok, range}`, or `{:ok, nil}` when runs get no ports.
  defp port_range(opts, platform, confined) do
    case opts[:ports] do
      0 ->
        {:ok, nil}

      count when count in 1..64 ->
        # An unconfined run reaches every port anyway, and an outer
        # sandbox may hide the system's range.
        ephemeral = if confined, do: Ports.ephemeral(platform), else: {:ok, []}

        with {:ok, ephemeral} <- ephemeral,
             {:ok, range} <-
               Ports.range(
                 opts[:port_range],
                 count,
                 opts[:max_runs],
                 opts[:never_ports],
                 ephemeral
               ) do
          {:ok, range}
        else
          :error -> {:error, sandbox("unavailable", "can't read the system's port range")}
          {:error, message} -> {:error, type(message)}
        end

      _ ->
        {:error, type("ports is an integer from 0 to 64")}
    end
  end

  # The pending map holds `{from, ports}` for each run: its waiting
  # caller and the ports it has.
  @impl Native
  def references(state), do: for({_, {from, _}} <- state.pending, do: from)

  @impl Native
  def handle_message({op, program, args, dir}, from, state) when op in [:run, :run_bytes] do
    scope = scope(state, from)

    with :ok <- command(program, args),
         {:ok, dir} <- reach_dir(dir, scope),
         :ok <- room(state),
         {:ok, held, state} <- take_ports(state, scope.ports) do
      env = Map.new(scope.env, &{&1, Map.fetch!(state.env, &1)})
      run_scope = %{scope | env: env}
      ctx = state.ctx
      bytes? = op == :run_bytes

      {pid, monitor} =
        spawn_monitor(fn -> work(ctx, run_scope, held, program, args, dir, bytes?, from) end)

      Ports.give(held, pid)
      {:noreply, put_in(state.pending[monitor], {from, held.ports})}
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
       "ports" => scope.ports,
       "browser" => state.ctx.browser && Atom.to_string(state.ctx.browser),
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

      {{from, _ports}, pending} ->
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

  # Returns `{:ok, held, state}` with `count` ports for a run.
  defp take_ports(state, 0), do: {:ok, Ports.none(), state}

  defp take_ports(state, count) do
    used = for {_, {_, ports}} <- state.pending, port <- ports, into: MapSet.new(), do: port
    # Linux gives each run a loopback of its own, and an unconfined run
    # may itself be inside a sandbox that refuses our sockets.
    hold? = state.ctx.confined and state.ctx.platform == :macos

    case Ports.take(state.port_range, state.next_port, count, used, hold?) do
      {:ok, held, next} -> {:ok, held, %{state | next_port: next || state.port_range.first}}
      {:error, message} -> {:error, sandbox("busy", message)}
    end
  end

  # Returns `{:ok, scope}` with `scope` narrowed by the guest map
  # `narrower`, or an error when it would allow anything `scope` doesn't.
  defp narrow(scope, narrower) when is_map(narrower) do
    keys = ["read", "write", "env", "ports" | Map.keys(@limits)]

    with [] <- Map.keys(narrower) -- keys,
         {:ok, read} <- narrow_dirs(narrower, "read", scope.read),
         {:ok, write} <- narrow_dirs(narrower, "write", scope.write),
         :ok <- writable_readable(write, read),
         {:ok, env} <- narrow_env(narrower, scope.env),
         {:ok, ports} <- narrow_ports(narrower, scope.ports),
         {:ok, limits} <- narrow_limits(narrower, scope) do
      {:ok, Map.merge(%{scope | read: read, write: write, env: env, ports: ports}, limits)}
    else
      [key | _] when is_binary(key) ->
        {:error,
         type(
           "a scope takes \"read\", \"write\", \"env\", \"cpu\", \"memory\", \"wall\", \"output\" and \"ports\", not #{inspect(key)}"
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

  defp narrow_ports(narrower, current) do
    case Map.fetch(narrower, "ports") do
      :error ->
        {:ok, current}

      {:ok, count} when is_integer(count) and count in 0..current//1 ->
        {:ok, count}

      {:ok, count} when is_integer(count) and count > current ->
        {:error, over("ports #{count} is above this reference's #{current}")}

      {:ok, _} ->
        {:error, type("ports is an integer that is 0 or more")}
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
  defp work(ctx, scope, held, program, args, dir, bytes?, from) do
    case Run.run(ctx, scope, held, program, args, dir, bytes?) do
      {:ok, result} -> Native.reply(from, result)
      {:error, message} -> Native.reply_error(from, sandbox("failed", message))
    end
  end

  defp sandbox(reason, message),
    do: %{"kind" => "sandbox", "message" => message, "reason" => reason}

  defp over(message), do: %{"kind" => "limits", "message" => message}

  defp type(message), do: %{"kind" => "type", "message" => message}
end
