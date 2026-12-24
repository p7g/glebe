defmodule Glebe.Sandbox.Run do
  @moduledoc false
  # Runs one command in the sandbox and gathers its result. Runs in a
  # process of its own, which `Glebe.Sandbox` starts for each run.
  #
  # The command starts as `/bin/sh`, which sends stderr to a FIFO, sets
  # the CPU limit and then execs `env -i`, which execs `sandbox-exec` or
  # `bwrap` (or, unconfined, `/bin/sh`), which execs the program. Each
  # exec keeps the process, so the port's OS process is the program
  # itself, the leader of its own process group. A `cat` port reads the FIFO, so stdout and stderr
  # arrive apart.
  #
  # A poll every `poll` milliseconds lists the processes, sums the
  # resident memory of the program's process group and its descendants,
  # and kills them all once the sum passes the memory limit. It also
  # kills what is left of the group once the program itself has ended,
  # so a background process can't hold the output open. A run with ports
  # is also killed when it listens on one at an address the machine got
  # since the last poll (see Glebe.Sandbox.Ports).

  alias Glebe.Sandbox.{Policy, Ports}

  # Milliseconds to wait for the output to close once the program has
  # ended or been killed.
  @grace 2000

  # The script a command starts as. Its arguments are the FIFO, the
  # hard and soft CPU limits, the seccomp filter or "", and the command.
  #
  # It sends stderr to the FIFO and takes stdin from /dev/null before
  # anything can fail, so no error reaches the host's stderr. The hard
  # CPU limit is a second past the soft one: the program gets SIGXCPU
  # at the soft limit and SIGKILL at the hard. No process can raise the
  # hard limit it inherits, so both are capped under it. The soft limit
  # is lowered first, since a hard limit can't go below the soft one.
  @script """
  exec 2>"$1" </dev/null || exit 125
  hard="$2" soft="$3"
  max=$(ulimit -H -t)
  if [ "$max" != unlimited ] && [ "$hard" -gt "$max" ]; then
    hard=$max
    if [ "$soft" -ge "$hard" ]; then soft=$((hard > 1 ? hard - 1 : hard)); fi
  fi
  ulimit -S -t "$soft" && ulimit -H -t "$hard" || exit 125
  seccomp="$4"
  shift 4
  if [ -n "$seccomp" ]; then exec 3<"$seccomp" || exit 125; fi
  exec "$@"
  """

  @doc false
  # Returns the script, for its tests.
  def script, do: @script

  @doc false
  # Runs `program` with `args` in `dir` under `scope`, with the settings
  # in `ctx` and the ports `held`, and returns `{:ok, result}` with the
  # result map guest code sees, or `{:error, message}` when the command couldn't start.
  def run(ctx, scope, held, program, args, dir, bytes?) do
    tmp = Path.join(ctx.tmp, "run-" <> Integer.to_string(System.unique_integer([:positive])))
    File.mkdir_p!(tmp)
    File.chmod!(tmp, 0o700)

    try do
      scope = scope |> private_tmp(tmp) |> name_ports(held)
      start(ctx, scope, held, program, args, dir, bytes?, tmp)
    after
      File.rm_rf(tmp)
    end
  end

  # Give the program a temporary directory of its own, inside the run's
  # directory and beside the FIFO, which the program can't reach. Many
  # tools need one: Mix keeps its pub/sub port files there, and rustdoc
  # its test binaries. The run's directory is removed when the run
  # ends, so nothing the program leaves there outlives it. Use the real
  # path, since the sandbox resolves every directory it allows.
  defp private_tmp(scope, tmp) do
    dir = Path.join(tmp, "tmp")
    File.mkdir_p!(dir)
    {:ok, dir} = Policy.real_path(dir)

    %{
      scope
      | read: [dir | scope.read],
        write: [dir | scope.write],
        env: Map.put(scope.env, "TMPDIR", dir)
    }
  end

  defp name_ports(scope, %{ports: []}), do: scope

  defp name_ports(scope, %{ports: ports}),
    do: put_in(scope.env["SANDBOX_PORTS"], Enum.join(ports, " "))

  defp start(ctx, scope, held, program, args, dir, bytes?, tmp) do
    fifo = Path.join(tmp, "stderr")

    with {_, 0} <- System.cmd(ctx.mkfifo, ["-m", "600", fifo], stderr_to_stdout: true),
         {:ok, err} <- open(ctx.cat, [fifo], tmp),
         {:ok, out} <- open_command(ctx, scope, held, program, args, dir, fifo, tmp, err) do
      {:ok, os_pid} = os_pid(out)
      wall = Process.send_after(self(), :wall, round(scope.wall * 1000))
      send(self(), :poll)

      s = %{
        ctx: ctx,
        owner: Process.monitor(ctx.owner),
        scope: scope,
        held: held,
        out: out,
        err: err,
        pid: os_pid,
        known: MapSet.new([os_pid]),
        stdout: {[], 0, 0},
        stderr: {[], 0, 0},
        status: nil,
        err_done: false,
        killed: nil
      }

      s = collect(s)
      Process.cancel_timer(wall)
      {:ok, result(s, bytes?)}
    else
      {output, _status} when is_binary(output) ->
        {:error, "mkfifo failed: " <> String.trim(output)}

      {:error, message} ->
        {:error, message}
    end
  end

  # Open the command's port. Close the `cat` port and kill its process
  # if the command can't start, since `cat` waits to open the FIFO.
  defp open_command(ctx, scope, held, program, args, dir, fifo, tmp, err) do
    {sh_args, extra} = command(ctx, scope, held, program, args, dir, fifo, tmp)

    case open("/bin/sh", sh_args ++ extra, dir) do
      {:ok, out} ->
        {:ok, out}

      {:error, message} ->
        with {:ok, pid} <- os_pid(err), do: kill(ctx, [pid])
        Port.close(err)
        {:error, message}
    end
  end

  # Returns `{sh_args, command}`: the arguments of `/bin/sh` up to the
  # command, and the command it execs.
  defp command(ctx, scope, held, program, args, dir, fifo, tmp) do
    env = Enum.map(scope.env, fn {name, value} -> "#{name}=#{value}" end)
    cpu = max(1, ceil(scope.cpu))

    case ctx.platform do
      # Run the program with no sandbox. Exec it through `/bin/sh`
      # under the run's environment, so `env` can't take a program
      # whose name holds `=` for a variable, and `PATH` is the run's.
      _ when not ctx.confined ->
        {["-c", @script, "sandbox", fifo, "#{cpu + 1}", "#{cpu}", ""],
         [ctx.env_path, "-i" | env] ++ ["/bin/sh", "-c", "exec \"$@\"", "sh", program | args]}

      :macos ->
        sandbox = Policy.seatbelt(scope, held.ports, ctx.browser, ctx.system, program, args)

        {["-c", @script, "sandbox", fifo, "#{cpu + 1}", "#{cpu}", ""],
         [ctx.env_path, "-i" | env] ++ [ctx.tool | sandbox]}

      :linux ->
        filter = Path.join(tmp, "seccomp")
        File.write!(filter, ctx.seccomp)
        sandbox = Policy.bubblewrap(scope, ctx.system, program, args, dir)

        {["-c", @script, "sandbox", fifo, "#{cpu + 1}", "#{cpu}", filter],
         [ctx.env_path, "-i" | env] ++ [ctx.tool | sandbox]}
    end
  end

  defp open(executable, args, dir) do
    port =
      Port.open({:spawn_executable, executable}, [
        :binary,
        :exit_status,
        :use_stdio,
        :hide,
        args: args,
        cd: dir
      ])

    {:ok, port}
  rescue
    error in ErlangError -> {:error, "couldn't start #{executable}: #{inspect(error.original)}"}
  end

  defp os_pid(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} -> {:ok, pid}
      nil -> :error
    end
  end

  # Gathers output until the command has ended and stderr is closed.
  defp collect(%{status: status, err_done: true} = s) when status != nil, do: s

  defp collect(s) do
    out = s.out
    err = s.err

    receive do
      {^out, {:data, data}} ->
        collect(%{s | stdout: keep(s.stdout, data, s.scope.output)})

      {^err, {:data, data}} ->
        collect(%{s | stderr: keep(s.stderr, data, s.scope.output)})

      {^out, {:exit_status, status}} ->
        # Kill what the program left running, which may hold stderr open.
        s = kill_tree(s)
        Process.send_after(self(), :give_up, @grace)
        collect(%{s | status: status})

      {^err, {:exit_status, _}} ->
        collect(%{s | err_done: true})

      :wall ->
        Process.send_after(self(), :give_up, @grace)
        collect(kill_all(s, "wall"))

      :poll ->
        s |> poll_ports() |> poll() |> collect()

      :give_up ->
        give_up(s)

      # The sandbox actor ended, so nobody waits for this run.
      {:DOWN, ref, :process, _, _} when ref == s.owner ->
        s |> kill_all("stopped") |> give_up()
    end
  end

  # Stop waiting for a process that outlived its kill, such as one that
  # left the process group after its parent ended and holds the output
  # open. Kill the program if it hasn't ended and `cat` if it hasn't,
  # since `cat` may still wait to open the FIFO, and close both ports.
  # Kill neither once it has ended, since its id may name another
  # process by now.
  defp give_up(s) do
    running = if(s.status == nil, do: [s.out], else: []) ++ if(s.err_done, do: [], else: [s.err])
    for port <- running, {:ok, pid} <- [os_pid(port)], do: kill(s.ctx, [pid])
    for port <- [s.out, s.err], do: safe_close(port)
    %{s | err_done: true}
  end

  defp safe_close(port) do
    Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  # Keeps at most `limit` bytes of output, and counts the rest.
  defp keep({chunks, size, dropped}, data, limit) do
    room = max(0, limit - size)

    if byte_size(data) <= room,
      do: {[chunks, data], size + byte_size(data), dropped},
      else: {[chunks, binary_part(data, 0, room)], size + room, dropped + byte_size(data) - room}
  end

  # Holds the ports at any address the machine has got, and kills the run
  # when one is taken there: no socket but the run's should have it.
  defp poll_ports(%{status: status} = s) when status != nil, do: s

  defp poll_ports(s) do
    case Ports.refresh(s.held) do
      {:ok, held} -> %{s | held: held}
      {:taken, held} -> kill_all(%{s | held: held}, "ports")
    end
  end

  # Lists the processes, finds the command's, and kills them all when
  # their memory passes the limit. Once the program has ended, kills
  # what is left of its group.
  defp poll(%{status: status} = s) when status != nil, do: s

  defp poll(s) do
    table = processes(s.ctx)
    members = members(table, s)
    rss = members |> Enum.map(&elem(Map.fetch!(table, &1), 2)) |> Enum.sum()
    s = %{s | known: members}
    Process.send_after(self(), :poll, s.ctx.poll)

    cond do
      rss * 1024 > s.scope.memory -> kill_all(s, "memory")
      not Map.has_key?(table, s.pid) -> kill_tree(s)
      true -> s
    end
  end

  # Returns `%{pid => {ppid, pgid, rss_kib}}` for every process.
  defp processes(ctx) do
    {text, _} = System.cmd(ctx.ps, ["-A", "-o", "pid=,ppid=,pgid=,rss="], stderr_to_stdout: true)

    for line <- String.split(text, "\n", trim: true),
        [pid, ppid, pgid, rss] <- [String.split(line)],
        {pid, ""} <- [Integer.parse(pid)],
        {ppid, ""} <- [Integer.parse(ppid)],
        {pgid, ""} <- [Integer.parse(pgid)],
        {rss, ""} <- [Integer.parse(rss)],
        into: %{},
        do: {pid, {ppid, pgid, rss}}
  end

  # Returns the command's processes: those in its process group, every
  # descendant of them, and those found before whose parent is still
  # one of them or has ended. So a process that leaves the group is
  # found while its parent runs, and after the parent ends too, once a
  # poll has seen it. A process found before whose parent is now some
  # other process is one that reuses an ended process's id, and is left
  # alone.
  defp members(table, s) do
    seeds =
      for {pid, {ppid, pgid, _}} <- table,
          pgid == s.pid or
            (MapSet.member?(s.known, pid) and (ppid == 1 or MapSet.member?(s.known, ppid))),
          into: MapSet.new(),
          do: pid

    children = Enum.group_by(table, fn {_pid, {ppid, _, _}} -> ppid end, &elem(&1, 0))
    descend(MapSet.to_list(seeds), children, seeds)
  end

  defp descend([], _children, found), do: found

  defp descend([pid | rest], children, found) do
    new = Enum.reject(Map.get(children, pid, []), &MapSet.member?(found, &1))
    descend(new ++ rest, children, Enum.into(new, found))
  end

  defp kill_all(s, reason) do
    s = kill_tree(s)
    if s.killed, do: s, else: %{s | killed: reason}
  end

  # Kills the process group and every process found in it or below it.
  # Kill the group as a whole only while one of the listed processes is
  # in it: once it is empty, its id may name another process's group.
  defp kill_tree(s) do
    table = processes(s.ctx)
    members = members(table, s)
    group? = Enum.any?(table, fn {_pid, {_ppid, pgid, _}} -> pgid == s.pid end)
    targets = Enum.map(members, &Integer.to_string/1)
    targets = if group?, do: ["-#{s.pid}" | targets], else: targets
    if targets != [], do: kill(s.ctx, targets)
    %{s | known: members}
  end

  defp kill(ctx, targets) do
    targets = Enum.map(targets, &to_string/1)
    System.cmd(ctx.kill, ["-KILL", "--" | targets], stderr_to_stdout: true)
    :ok
  end

  defp result(s, bytes?) do
    {out, _, out_dropped} = s.stdout
    {err, _, err_dropped} = s.stderr

    %{
      "status" => s.status,
      "stdout" => text(IO.iodata_to_binary(out), bytes?),
      "stderr" => text(IO.iodata_to_binary(err), bytes?),
      "truncated" => out_dropped > 0 or err_dropped > 0,
      "killed" => s.killed
    }
  end

  defp text(data, true), do: %Glebe.Bytes{data: data}
  defp text(data, false), do: String.replace_invalid(data)
end
