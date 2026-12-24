defmodule Glebe.SandboxPolicyTest do
  use ExUnit.Case, async: true

  import Bitwise

  alias Glebe.Sandbox.Policy

  setup do
    dir = Path.join(System.tmp_dir!(), "glebe-policy-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "a/b"))
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, real} = Policy.real_path(dir)
    %{dir: dir, real: real}
  end

  test "real paths follow links and drop dot segments", c do
    File.ln_s!("a/b", Path.join(c.dir, "rel"))
    File.ln_s!(Path.join(c.real, "a"), Path.join(c.dir, "abs"))

    assert {:ok, real_b} = Policy.real_path(Path.join(c.dir, "a/b"))
    assert real_b == Path.join(c.real, "a/b")
    assert Policy.real_path(Path.join(c.dir, "rel")) == {:ok, real_b}
    assert Policy.real_path(Path.join(c.dir, "abs/b")) == {:ok, real_b}
    assert Policy.real_path(Path.join(c.dir, "a/./b/../b")) == {:ok, real_b}
    assert Policy.real_path(Path.join(c.dir, "rel/..")) == {:ok, Path.join(c.real, "a")}
    assert {:error, :enoent} = Policy.real_path(Path.join(c.dir, "none"))
    assert {:error, :relative} = Policy.real_path("a/b")

    File.ln_s!("loop", Path.join(c.dir, "loop"))
    assert {:error, :eloop} = Policy.real_path(Path.join(c.dir, "loop"))
  end

  test "a run's CPU limits are capped at the hard limit the host runs under" do
    # Runs the start script under a hard limit of `max` CPU seconds,
    # asking for `hard` and `soft`, and returns the limits its program
    # gets.
    limits = fn max, hard, soft ->
      outer = ~s(ulimit -S -t #{max} && ulimit -H -t #{max} && exec "$@")
      report = "ulimit -S -t; ulimit -H -t"
      start = ["/bin/sh", "-c", Glebe.Sandbox.Run.script(), "sandbox", "/dev/null"]
      command = start ++ ["#{hard}", "#{soft}", "", "/bin/sh", "-c", report]

      {output, 0} = System.cmd("/bin/sh", ["-c", outer, "outer" | command])
      String.split(output)
    end

    # Under the hard limit, a run gets what it asks for.
    assert limits.(30, 11, 10) == ["10", "11"]
    # Over it, the soft limit stays a second below the capped hard one.
    assert limits.(30, 601, 600) == ["29", "30"]
    assert limits.(30, 31, 30) == ["29", "30"]
    # A soft limit already under the cap is kept.
    assert limits.(30, 31, 20) == ["20", "30"]
    assert limits.(1, 601, 600) == ["1", "1"]
  end

  test "a directory is inside itself and its ancestors, not beside them" do
    assert Policy.inside?("/a/b", "/a")
    assert Policy.inside?("/a", "/a")
    assert Policy.inside?("/a", "/")
    refute Policy.inside?("/ab", "/a")
    refute Policy.inside?("/a", "/a/b")
  end

  @scope %{
    read: ["/srv/repo", "/srv/task"],
    write: ["/srv/task"],
    env: %{},
    cpu: 1,
    memory: 1,
    wall: 1,
    output: 1
  }

  test "the Seatbelt profile denies by default and names paths only as parameters" do
    args =
      Policy.seatbelt(@scope, [], nil, [{"/usr", "/usr"}, {"/etc", "/private/etc"}], "git", [
        "status"
      ])

    ["-p", profile | rest] = args

    assert profile =~ "(deny default)"

    # The only network rules are for Unix sockets in writable directories.
    network = for line <- String.split(profile, "\n"), line =~ "network", do: line

    assert network == [
             ~s{(allow network-bind (local unix-socket (subpath (param "W0"))))},
             ~s{(allow network-outbound (remote unix-socket (subpath (param "W0"))))}
           ]

    refute profile =~ "mach-lookup"
    refute profile =~ "/srv"
    refute profile =~ "/usr"
    assert profile =~ ~s{(allow file-read* file-write* (subpath (param "W0")))}

    # Ports add TCP rules for exactly those ports.
    ["-p", profile | _] = Policy.seatbelt(@scope, [21_000, 21_001], nil, [], "git", [])
    tcp = for line <- String.split(profile, "\n"), line =~ "localhost", do: line

    assert tcp == [
             ~s{(allow network-bind network-inbound (local tcp "localhost:21000") (local tcp "localhost:21001"))},
             ~s{(allow network-outbound (remote tcp "localhost:21000") (remote tcp "localhost:21001"))}
           ]

    {defines, ["--", "git", "status"]} = Enum.split_while(rest, &(&1 != "--"))

    params =
      defines
      |> Enum.chunk_every(2)
      |> Map.new(fn ["-D", kv] -> List.to_tuple(String.split(kv, "=", parts: 2)) end)

    assert params["S0"] == "/usr"
    assert params["S1"] == "/private/etc"
    # The writable directory is readable through its write rule.
    assert params["R0"] == "/srv/repo"
    refute Map.has_key?(params, "R1")
    assert params["W0"] == "/srv/task"
    assert "/srv" in Map.values(params)
    assert "/private" in Map.values(params)
  end

  test "Chrome adds four rules to the Seatbelt profile, and no window server" do
    lines = fn browser ->
      ["-p", profile | _] = Policy.seatbelt(@scope, [], browser, [], "git", [])
      String.split(profile, "\n")
    end

    assert Policy.browsers() == [:chrome]
    chrome = lines.(:chrome)
    assert lines.(nil) -- chrome == []

    assert chrome -- lines.(nil) == [
             ~S{(allow mach-lookup (global-name "com.apple.coreservices.launchservicesd"))},
             ~S{(allow mach-lookup (global-name-regex #"^com\.google\.Chrome\.MachPortRendezvousServer\.[0-9]+$"))},
             ~S{(allow mach-register (global-name-regex #"^com\.google\.Chrome\.MachPortRendezvousServer\.[0-9]+$"))},
             ~S{(allow sysctl-read (sysctl-name "kern.hv_vmm_present"))}
           ]
  end

  test "bubblewrap binds read-only directories, then the writable ones inside them" do
    scope = %{@scope | read: ["/srv", "/srv/task"], write: ["/srv/task"]}
    args = Policy.bubblewrap(scope, [{"/usr", "/usr"}], "git", ["status"], "/srv/task")

    assert ["--die-with-parent", "--new-session", "--unshare-all", "--seccomp", "3" | _] = args
    joined = Enum.join(args, " ")
    assert joined =~ "--ro-bind /usr /usr"
    assert joined =~ "--ro-bind /srv /srv --bind /srv/task /srv/task"
    refute joined =~ "--ro-bind /srv/task"
    refute joined =~ "--share-net"
    assert Enum.take(args, -5) == ["--chdir", "/srv/task", "--", "git", "status"]
  end

  # AF_UNIX and AF_INET, from sys/socket.h.
  @af_unix 1
  @af_inet 2

  for {arch, audit, socket, other} <- [
        {:x86_64, 0xC000003E, 41, 0xC00000B7},
        {:aarch64, 0xC00000B7, 198, 0xC000003E}
      ] do
    test "the #{arch} seccomp filter refuses Unix sockets and io_uring, and allows the rest" do
      filter = Policy.seccomp(unquote(arch))
      eperm = 0x00050000 ||| 1
      allow = 0x7FFF0000

      assert bpf(filter, unquote(audit), unquote(socket), [@af_unix]) == eperm
      assert bpf(filter, unquote(audit), unquote(socket), [@af_unix ||| 1 <<< 32]) == eperm
      assert bpf(filter, unquote(audit), unquote(socket), [@af_inet]) == allow
      assert bpf(filter, unquote(audit), 425, [0]) == eperm
      assert bpf(filter, unquote(audit), 0x40000000 + 41, [@af_unix]) == eperm
      assert bpf(filter, unquote(audit), 0, [@af_unix]) == allow
      assert bpf(filter, unquote(other), unquote(socket), [@af_inet]) == 0x80000000
    end
  end

  # Runs the classic BPF program `filter` on a seccomp_data for the
  # system call `nr` with `args`, and returns what it returns. Knows the
  # instructions the filter uses: load absolute, jeq, jge and ret.
  defp bpf(filter, arch, nr, args) do
    args = args ++ List.duplicate(0, 6 - length(args))

    data =
      <<nr::little-32, arch::little-32, 0::little-64>> <>
        for a <- args, into: <<>>, do: <<a::little-64>>

    run(filter, data, 0, 0)
  end

  defp run(filter, data, pc, acc) do
    <<code::little-16, jt::8, jf::8, k::little-32>> = binary_part(filter, pc * 8, 8)

    case code do
      0x20 ->
        <<_::binary-size(^k), value::little-32, _::binary>> = data
        run(filter, data, pc + 1, value)

      0x15 ->
        run(filter, data, pc + 1 + if(acc == k, do: jt, else: jf), acc)

      0x35 ->
        run(filter, data, pc + 1 + if(acc >= k, do: jt, else: jf), acc)

      0x06 ->
        k
    end
  end
end

defmodule Glebe.SandboxTest do
  use ExUnit.Case, async: true

  @moduletag :sandbox

  @macos match?({:unix, :darwin}, :os.type())

  alias Glebe.{Code, Runtime, Sandbox}
  alias Glebe.Sandbox.Policy

  @agent """
  import "glebe/sandbox"

  actor Agent {
    on build(sandbox, dir) {
      let narrow = Sandbox.within(sandbox, {"read": [dir], "write": [dir], "env": ["PATH"], "wall": 20})
      let made = Sandbox.run(narrow, "sh", ["-c", "echo built > out && cat out"], dir)
      let outside = Sandbox.run(narrow, "sh", ["-c", "echo x > ../escaped"], dir)
      return (made["status"], made["stdout"], outside["status"], Sandbox.allowed(narrow))
    }

    on refused(sandbox, dir) {
      try {
        Sandbox.within(sandbox, {"write": ["/"]})
      } catch err {
        return (err["kind"], err["reason"])
      }
    }
  }
  """

  setup do
    base = Path.join(System.tmp_dir!(), "glebe-sandbox-#{System.unique_integer([:positive])}")
    for d <- ["read", "write", "other"], do: File.mkdir_p!(Path.join(base, d))
    on_exit(fn -> File.rm_rf!(base) end)
    {:ok, base} = Policy.real_path(base)

    {:ok, rt} = Runtime.start_link()

    {:ok, sandbox} =
      Sandbox.start(rt,
        read: [Path.join(base, "read")],
        write: [Path.join(base, "write")],
        env: %{"PATH" => "/usr/bin:/bin", "A" => "1", "B" => "two words"},
        wall: 20
      )

    %{
      rt: rt,
      sandbox: sandbox,
      base: base,
      read: Path.join(base, "read"),
      write: Path.join(base, "write"),
      other: Path.join(base, "other")
    }
  end

  defp call(c, ref \\ nil, msg), do: Runtime.call(c.rt, ref || c.sandbox, msg, timeout: 30_000)

  defp run!(c, ref \\ nil, program, args, dir) do
    {:ok, result} = call(c, ref, {:run, program, args, dir})
    result
  end

  defp within!(c, scope) do
    {:ok, ref} = call(c, {:within, scope})
    ref
  end

  test "runs a program and returns its status, stdout and stderr", c do
    result = run!(c, "sh", ["-c", "echo out; echo err >&2; exit 3"], c.write)

    assert result == %{
             "status" => 3,
             "stdout" => "out\n",
             "stderr" => "err\n",
             "truncated" => false,
             "killed" => nil
           }

    assert %{"status" => 0, "stdout" => out} = run!(c, "pwd", [], c.write)
    assert out == c.write <> "\n"
  end

  test "writes outside the writable directories fail", c do
    File.write!(Path.join(c.read, "kept"), "original")
    File.ln_s!(c.other, Path.join(c.write, "link"))

    assert %{"status" => 0} = run!(c, "sh", ["-c", "echo inside > made"], c.write)
    assert File.read!(Path.join(c.write, "made")) == "inside\n"

    for target <- [
          Path.join(c.other, "made"),
          Path.join(c.read, "made"),
          Path.join(c.read, "kept"),
          Path.join(c.write, "link/made"),
          Path.join(c.base, "made")
        ] do
      result = run!(c, "sh", ["-c", "echo outside > \"$1\"", "sh", target], c.write)
      assert result["status"] != 0, target
      assert result["stderr"] =~ ~r/not permitted|Read-only|denied/i, target
    end

    assert %{"status" => s} = run!(c, "rm", [Path.join(c.read, "kept")], c.write)
    assert s != 0
    assert %{"status" => s} = run!(c, "mkdir", [Path.join(c.other, "d")], c.write)
    assert s != 0

    assert File.read!(Path.join(c.read, "kept")) == "original"
    assert File.ls!(c.other) == []
    assert Enum.sort(File.ls!(c.base)) == ["other", "read", "write"]
  end

  test "reads reach only the readable directories", c do
    File.write!(Path.join(c.read, "f"), "readable")
    File.write!(Path.join(c.other, "f"), "hidden")

    assert %{"status" => 0, "stdout" => "readable"} =
             run!(c, "cat", [Path.join(c.read, "f")], c.write)

    assert %{"status" => s, "stdout" => ""} = run!(c, "cat", [Path.join(c.other, "f")], c.write)
    assert s != 0
    assert %{"status" => s} = run!(c, "ls", [c.other], c.write)
    assert s != 0
  end

  # Perl programs that try the network and print "reached" when they
  # get through.
  @tcp ~S|use IO::Socket::INET; IO::Socket::INET->new(PeerAddr => $ARGV[0], Timeout => 3) or die "refused: $!\n"; print "reached"|
  @udp ~S|use IO::Socket::INET; my $s = IO::Socket::INET->new(PeerAddr => $ARGV[0], Proto => "udp") or die "refused: $!\n"; defined $s->send("x") or die "refused: $!\n"; print "reached"|
  @unix ~S|use IO::Socket::UNIX; IO::Socket::UNIX->new(Peer => $ARGV[0]) or die "refused: $!\n"; print "reached"|
  @resolve ~S|use Socket qw(getaddrinfo); my ($err) = getaddrinfo($ARGV[0], "http", {socktype => 1}); die "unresolved: $err\n" if $err; print "reached"|

  test "network connections are blocked: TCP, UDP, loopback, Unix sockets and DNS", c do
    {:ok, listener} = :gen_tcp.listen(0, ip: {127, 0, 0, 1}, active: false)
    {:ok, port} = :inet.port(listener)
    # A socket outside the writable directories; see the Unix socket
    # tests for those inside them.
    socket = Path.join(c.other, "s")
    {:ok, unix} = :gen_tcp.listen(0, ifaddr: {:local, socket}, active: false)

    # Each of these reaches its target from outside the sandbox.
    local = [
      {@tcp, "127.0.0.1:#{port}"},
      {@udp, "127.0.0.1:53"},
      {@unix, socket}
    ]

    # The system resolver's socket on macOS, which every lookup goes through.
    resolver =
      if File.exists?("/var/run/mDNSResponder"), do: [{@unix, "/var/run/mDNSResponder"}], else: []

    for {code, arg} <- local ++ resolver do
      assert {"reached", 0} = System.cmd("perl", ["-e", code, arg], stderr_to_stdout: true)
    end

    # These need the internet, which the host may not have, so only the
    # refusal inside the sandbox is checked.
    remote = [{@tcp, "1.1.1.1:443"}, {@udp, "1.1.1.1:53"}, {@resolve, "example.com"}]

    for {code, arg} <- local ++ resolver ++ remote do
      result = run!(c, "perl", ["-e", code, arg], c.write)
      assert result["status"] != 0, inspect({arg, result})
      assert result["stdout"] == "", inspect({arg, result})
      assert result["stderr"] =~ ~r/refused|unresolved/, inspect({arg, result})
    end

    :gen_tcp.close(listener)
    :gen_tcp.close(unix)
  end

  # A Perl program that listens on the Unix socket at $ARGV[0], then
  # runs a second program that connects to it, and prints what the
  # second one sent.
  @unix_pair ~S"""
  use IO::Socket::UNIX;
  my $l = IO::Socket::UNIX->new(Local => $ARGV[0], Listen => 1) or die "refused: $!\n";
  system("perl", "-MIO::Socket::UNIX", "-e",
    'my $c = IO::Socket::UNIX->new(Peer => $ARGV[0]) or die "refused: $!\n"; print $c "hello"',
    $ARGV[0]) == 0 or die "connect failed\n";
  my $s = $l->accept or die "accept: $!\n";
  print <$s>;
  """

  @unix_listen ~S|use IO::Socket::UNIX; IO::Socket::UNIX->new(Local => $ARGV[0], Listen => 1) or die "refused: $!\n"; print "listening"|
  @tcp_listen ~S|use IO::Socket::INET; IO::Socket::INET->new(LocalAddr => $ARGV[0], Listen => 1) or die "refused: $!\n"; print "listening"|

  # Linux refuses every Unix socket; see Glebe.SandboxLinuxTest.
  @tag skip: !@macos && "Unix sockets are refused on Linux"
  test "programs in a run talk over Unix sockets in the writable directories", c do
    assert %{"status" => 0, "stdout" => "hello"} =
             run!(c, "perl", ["-e", @unix_pair, Path.join(c.write, "s")], c.write)

    # A relative path and the run's own TMPDIR work too.
    assert %{"status" => 0, "stdout" => "hello"} =
             run!(c, "perl", ["-e", @unix_pair, "relative.s"], c.write)

    tmp =
      ~S|use IO::Socket::UNIX; IO::Socket::UNIX->new(Local => "$ENV{TMPDIR}/s", Listen => 1) or die "refused: $!\n"; print "listening"|

    assert %{"status" => 0, "stdout" => "listening"} = run!(c, "perl", ["-e", tmp], c.write)
  end

  test "Unix sockets outside the writable directories are refused", c do
    File.ln_s!(c.other, Path.join(c.write, "link"))

    for path <- [
          Path.join(c.other, "s"),
          Path.join(c.read, "s"),
          Path.join(c.write, "../other/s"),
          Path.join(c.write, "link/s")
        ] do
      result = run!(c, "perl", ["-e", @unix_listen, path], c.write)
      assert result["status"] != 0, inspect({path, result})
      assert result["stderr"] =~ "refused", inspect({path, result})
    end

    assert File.ls!(c.other) == []

    # A host process listens outside them; the run can't connect.
    socket = Path.join(c.other, "host.s")
    {:ok, unix} = :gen_tcp.listen(0, ifaddr: {:local, socket}, active: false)

    for path <- [socket, Path.join(c.write, "link/host.s")] do
      result = run!(c, "perl", ["-e", @unix, path], c.write)
      assert result["status"] != 0, inspect({path, result})
      assert result["stderr"] =~ "refused", inspect({path, result})
    end

    :gen_tcp.close(unix)
  end

  # On Linux a run has a network namespace of its own, so it may listen
  # on a loopback nobody else reaches. On macOS a listener on loopback
  # would be reachable from the host, and one on 0.0.0.0 from every
  # address of the machine.
  @tag skip: !@macos && "Linux isolates listeners in a network namespace"
  test "listening on TCP is refused, loopback included", c do
    for addr <- ["127.0.0.1:0", "0.0.0.0:0", "[::1]:0"] do
      result = run!(c, "perl", ["-e", @tcp_listen, addr], c.write)
      assert result["status"] != 0, inspect({addr, result})
      assert result["stdout"] == "", inspect({addr, result})
    end
  end

  test "a runaway process is killed at its CPU limit", c do
    sandbox = within!(c, %{"cpu" => 1})

    {time, {:ok, result}} =
      :timer.tc(fn -> call(c, sandbox, {:run, "sh", ["-c", "while :; do :; done"], c.write}) end)

    # SIGXCPU at the soft limit, or SIGKILL a second later.
    assert result["status"] in [128 + 24, 128 + 9]
    assert result["killed"] == nil
    assert time < 10_000_000
  end

  test "a run is killed at its wall-clock limit, with what it left running", c do
    sandbox = within!(c, %{"wall" => 1})
    marker = Path.join(c.write, "pids")

    {time, {:ok, result}} =
      :timer.tc(fn ->
        call(c, sandbox, {:run, "sh", ["-c", "sleep 60 & echo $! > pids; sleep 60"], c.write})
      end)

    assert %{"killed" => "wall", "status" => 137} = result
    assert time < 8_000_000
    assert_dead(marker)
  end

  test "a run is killed at its memory limit", c do
    sandbox = within!(c, %{"memory" => 50_000_000})
    result = run!(c, sandbox, "perl", ["-e", "$x = 'a' x 400_000_000; sleep 10"], c.write)
    assert %{"killed" => "memory", "status" => 137} = result
  end

  test "a process left behind after the program ends is killed", c do
    marker = Path.join(c.write, "pids")

    {time, result} =
      :timer.tc(fn ->
        run!(c, "sh", ["-c", "sleep 60 > /dev/null 2>&1 & echo $! > pids"], c.write)
      end)

    assert %{"status" => 0, "killed" => nil} = result
    assert time < 8_000_000
    assert_dead(marker)
  end

  test "output past the size limit is cut off, for stdout and stderr apart", c do
    sandbox = within!(c, %{"output" => 1000})

    script =
      "head -c 5000 /dev/zero | tr '\\0' a; head -c 10 /dev/zero | tr '\\0' e >&2; echo done > after"

    result = run!(c, sandbox, "sh", ["-c", script], c.write)

    assert %{"status" => 0, "truncated" => true, "killed" => nil} = result
    assert result["stdout"] == String.duplicate("a", 1000)
    assert result["stderr"] == String.duplicate("e", 10)
    # The program went on past the limit.
    assert File.read!(Path.join(c.write, "after")) == "done\n"
  end

  test "run_bytes keeps bytes that aren't UTF-8, and run replaces them", c do
    script = "printf 'a\\377b'"

    assert {:ok, %{"stdout" => %Glebe.Bytes{data: <<?a, 255, ?b>>}}} =
             call(c, {:run_bytes, "sh", ["-c", script], c.write})

    assert %{"stdout" => "a�b"} = run!(c, "sh", ["-c", script], c.write)
  end

  test "only the given environment variables reach the program", c do
    System.put_env("GLEBE_SANDBOX_HOST_ONLY", "leaked")
    on_exit(fn -> System.delete_env("GLEBE_SANDBOX_HOST_ONLY") end)

    assert %{"stdout" => out} = run!(c, "env", [], c.write)

    assert out |> String.split("\n", trim: true) |> Enum.sort() |> without_tmpdir() == [
             "A=1",
             "B=two words",
             "PATH=/usr/bin:/bin"
           ]

    sandbox = within!(c, %{"env" => ["A"]})
    assert %{"stdout" => out} = run!(c, sandbox, "/usr/bin/env", [], c.write)
    assert out |> String.split("\n", trim: true) |> without_tmpdir() == ["A=1"]

    none = within!(c, %{"env" => []})
    assert %{"stdout" => out, "status" => 0} = run!(c, none, "/usr/bin/env", [], c.write)
    assert out |> String.split("\n", trim: true) |> without_tmpdir() == []
  end

  defp without_tmpdir(lines) do
    assert [_] = Enum.filter(lines, &String.starts_with?(&1, "TMPDIR="))
    Enum.reject(lines, &String.starts_with?(&1, "TMPDIR="))
  end

  test "each run gets a temporary directory of its own, removed when it ends", c do
    # Print TMPDIR, write a file there, and list what is there first.
    script = ~S|ls "$TMPDIR"; echo "$TMPDIR"; echo x > "$TMPDIR/f" && cat "$TMPDIR/f"|
    none = within!(c, %{"env" => [], "read" => [c.write], "write" => [c.write]})

    assert %{"status" => 0, "stdout" => out1} = run!(c, none, "/bin/sh", ["-c", script], c.write)
    assert %{"status" => 0, "stdout" => out2} = run!(c, none, "/bin/sh", ["-c", script], c.write)
    assert [tmp1, "x"] = String.split(out1, "\n", trim: true)
    assert [tmp2, "x"] = String.split(out2, "\n", trim: true)

    # The second run sees an empty directory, not the first one's, and
    # neither outlives its run.
    assert tmp1 != tmp2
    refute File.exists?(tmp1)
    refute File.exists?(tmp2)
    refute Policy.inside?(tmp1, c.write)

    # A run can't write the directory around its own, which holds its
    # stderr FIFO, nor the sandbox's directory of runs.
    for probe <- [
          ~S|echo y > "$(dirname "$TMPDIR")/g"|,
          ~S|mkdir "$(dirname "$(dirname "$TMPDIR")")/g"|
        ] do
      result = run!(c, none, "/bin/sh", ["-c", probe], c.write)
      assert result["status"] != 0, probe
      assert result["stderr"] =~ ~r/not permitted|Read-only|denied|No such file/i, probe
    end
  end

  test "narrowing only shrinks what a reference allows", c do
    sub = Path.join(c.write, "sub")
    File.mkdir_p!(sub)

    narrow =
      within!(c, %{"read" => [sub], "write" => [sub], "env" => ["A"], "cpu" => 5, "wall" => 3})

    {:ok, allowed} = call(c, narrow, {:allowed})

    assert %{
             "read" => [^sub],
             "write" => [^sub],
             "env" => ["A"],
             "cpu" => 5,
             "wall" => 3,
             "confined" => true
           } = allowed

    assert {:error, %{"kind" => "sandbox", "reason" => "outside"}} =
             call(c, narrow, {:run, "pwd", [], c.write})

    assert %{"status" => s} = run!(c, narrow, "sh", ["-c", "echo x > ../x"], sub)
    assert s != 0
    refute File.exists?(Path.join(c.write, "x"))

    for scope <- [
          %{"write" => [c.write]},
          %{"read" => [c.read]},
          %{"read" => ["/"]},
          %{"env" => ["B"]}
        ] do
      assert {:error, %{"kind" => "sandbox", "reason" => "outside"}} =
               call(c, narrow, {:within, scope}),
             inspect(scope)
    end

    assert {:error, %{"kind" => "limits"}} = call(c, narrow, {:within, %{"cpu" => 6}})
    assert {:error, %{"kind" => "limits"}} = call(c, {:within, %{"memory" => 1.0e12}})
    assert {:error, %{"kind" => "type"}} = call(c, {:within, %{"cpu" => 0}})
    assert {:error, %{"kind" => "type"}} = call(c, {:within, %{"network" => true}})

    # No scope lets a browser run.
    assert %{"browser" => nil} = allowed

    for value <- ["chrome", nil, true] do
      assert {:error, %{"kind" => "type"}} = call(c, {:within, %{"browser" => value}})
    end

    # No scope turns the operating system sandbox off.
    for key <- ["confined", "dangerously_unconfined"], value <- [false, true] do
      assert {:error, %{"kind" => "type"}} = call(c, {:within, %{key => value}})
    end

    assert {:error, %{"kind" => "type"}} = call(c, {:within, %{"read" => [c.read]}})

    # A read-only reference to the writable directory.
    reader = within!(c, %{"write" => []})
    {:ok, %{"write" => [], "read" => read}} = call(c, reader, {:allowed})
    assert c.write in read
    assert %{"status" => s} = run!(c, reader, "sh", ["-c", "echo x > y"], c.write)
    assert s != 0

    # A link can't lead a narrower scope outside.
    File.ln_s!(c.other, Path.join(sub, "out"))

    assert {:error, %{"reason" => "outside"}} =
             call(c, narrow, {:within, %{"read" => [Path.join(sub, "out")]}})
  end

  test "a run's directory must exist and be readable, and arguments are checked", c do
    assert {:error, %{"reason" => "outside"}} = call(c, {:run, "pwd", [], c.other})

    assert {:error, %{"reason" => "not_found"}} =
             call(c, {:run, "pwd", [], Path.join(c.write, "none")})

    assert {:error, %{"reason" => "not_found"}} = call(c, {:run, "pwd", [], "relative"})
    assert {:error, %{"kind" => "type"}} = call(c, {:run, "pwd", "args", c.write})
    assert {:error, %{"kind" => "type"}} = call(c, {:run, "", [], c.write})
    assert {:error, %{"kind" => "type"}} = call(c, {:run, "echo", ["a\0b"], c.write})
    assert %{"status" => s, "stderr" => err} = run!(c, "no-such-program", [], c.write)
    assert s != 0 and err != ""
  end

  test "runs past the limit at once are refused", c do
    {:ok, sandbox} = Sandbox.start(c.rt, write: [c.write], max_runs: 1)

    task =
      Task.async(fn ->
        Runtime.call(c.rt, sandbox, {:run, "sleep", ["2"], c.write}, timeout: 10_000)
      end)

    Process.sleep(300)

    assert {:error, %{"reason" => "busy"}} =
             Runtime.call(c.rt, sandbox, {:run, "true", [], c.write})

    assert {:ok, %{"status" => 0}} = Task.await(task, 10_000)
  end

  test "the host's options are checked", c do
    assert {:error, %{"kind" => "type"}} = Sandbox.start(c.rt, write: [Path.join(c.base, "none")])
    assert {:error, %{"kind" => "type"}} = Sandbox.start(c.rt, env: %{"A=B" => "x"})
    assert {:error, %{"kind" => "type"}} = Sandbox.start(c.rt, cpu: 0)

    for browser <- ["chrome", :firefox, true, "(allow default)"] do
      assert {:error, %{"kind" => "type"}} = Sandbox.start(c.rt, browser: browser)
    end
  end

  @tag skip: @macos && "macOS takes the option"
  test "a sandbox for a browser is refused on Linux", c do
    assert {:error, %{"kind" => "sandbox", "reason" => "unavailable"}} =
             Sandbox.start(c.rt, browser: :chrome)
  end

  # Counts the applications running, and the screens that a program can
  # put windows on. Both are 0 when macOS refuses the service.
  @desktop """
  ObjC.import("AppKit");
  $.NSWorkspace.sharedWorkspace.runningApplications.count + " " + $.NSScreen.screens.count
  """

  @tag skip: !@macos && "a browser can run on macOS only"
  test "a sandbox for Chrome reaches launch services, and no window server", c do
    {:ok, chrome} = Sandbox.start(c.rt, write: [c.write], browser: :chrome)
    narrow = within!(c, %{"read" => [c.write], "write" => [c.write]})
    {:ok, chrome_narrow} = call(c, chrome, {:within, %{"wall" => 20}})

    assert {:ok, %{"browser" => "chrome", "confined" => true}} =
             call(c, chrome_narrow, {:allowed})

    desktop = fn ref ->
      args = ["-l", "JavaScript", "-e", @desktop]
      run!(c, ref, "/usr/bin/osascript", args, c.write)["stdout"] |> String.split()
    end

    assert desktop.(narrow) == ["0", "0"]
    assert [applications, "0"] = desktop.(chrome_narrow)
    assert String.to_integer(applications) > 0

    # The rest of the sandbox stays as it is.
    assert run!(c, chrome, "sh", ["-c", "echo x > ../other/x"], c.write)["status"] != 0
    assert run!(c, chrome, "/usr/bin/pbpaste", [], c.write)["status"] != 0
    refute File.exists?(Path.join(c.other, "x"))
  end

  @git Enum.find(
         ["/Library/Developer/CommandLineTools/usr/bin/git", "/usr/bin/git"],
         &File.exists?/1
       )

  @tag skip: !@git && "no git in the system directories"
  test "git works on a repository in a writable directory", c do
    sandbox =
      within!(c, %{"env" => ["PATH"]})

    script = """
    git init -q repo && cd repo &&
    echo a > f && git add f &&
    git -c user.name=t -c user.email=t@example.com commit -qm one &&
    git rm -q f && git -c user.name=t -c user.email=t@example.com commit -qm two &&
    git log --format=%s
    """

    path = Path.dirname(@git) <> ":/usr/bin:/bin"

    result =
      run!(
        c,
        sandbox,
        "/usr/bin/env",
        ["PATH=#{path}", "HOME=#{c.write}", "sh", "-c", script],
        c.write
      )

    assert %{"status" => 0, "stdout" => "two\none\n"} = result
  end

  test "guest code runs programs through the library module", c do
    {:ok, _} = Code.load(c.rt, %{"agent" => @agent})
    {:ok, agent, _} = Runtime.spawn_root(c.rt, "agent.Agent")
    dir = c.write

    assert {:ok, {0, "built\n", status, allowed}} =
             Runtime.call(c.rt, agent, {:build, c.sandbox, dir}, timeout: 30_000)

    assert status != 0

    assert %{
             "read" => [^dir],
             "write" => [^dir],
             "env" => ["PATH"],
             "wall" => 20,
             "confined" => true
           } = allowed

    refute File.exists?(Path.join(c.base, "escaped"))

    assert {:ok, {"sandbox", "outside"}} = Runtime.call(c.rt, agent, {:refused, c.sandbox, dir})

    docs = Glebe.Docs.docs("glebe/sandbox")
    assert docs =~ "fn run(sandbox, program, args, dir)"
    assert docs =~ "on run(program, args, dir)"
  end

  # Waits for the process whose id the file `marker` holds to end.
  defp assert_dead(marker) do
    pid = marker |> File.read!() |> String.trim()

    dead =
      Enum.any?(1..50, fn _ ->
        {_, status} = System.cmd("/bin/kill", ["-0", pid], stderr_to_stdout: true)
        status != 0 or (Process.sleep(100) && false)
      end)

    assert dead, "process #{pid} is still running"
  end
end

defmodule Glebe.SandboxPortsTest do
  # Not async: the tests of refused ports would see each other's.
  use ExUnit.Case, async: false

  @moduletag :sandbox

  alias Glebe.{Runtime, Sandbox}
  alias Glebe.Sandbox.{Policy, Ports}

  # On Linux each run has a loopback of its own, so its ports need no
  # holding and other ports aren't refused.
  @macos match?({:unix, :darwin}, :os.type())

  setup do
    base = Path.join(System.tmp_dir!(), "glebe-ports-#{System.unique_integer([:positive])}")
    File.mkdir_p!(base)
    on_exit(fn -> File.rm_rf!(base) end)
    {:ok, dir} = Policy.real_path(base)
    {:ok, rt} = Runtime.start_link()
    %{rt: rt, dir: dir, sandbox: start!(rt, dir)}
  end

  @env %{"PATH" => "/usr/bin:/bin"}

  defp start!(rt, dir, opts \\ []) do
    # A part of the range of its own for each test run, so that two at
    # once on a machine rarely meet.
    first = 20_000 + 200 * rem(String.to_integer(System.pid()), 50)
    defaults = [write: [dir], env: @env, wall: 20, ports: 2, port_range: first..(first + 199)]
    {:ok, sandbox} = Sandbox.start(rt, Keyword.merge(defaults, opts))
    sandbox
  end

  defp call(c, ref \\ nil, msg), do: Runtime.call(c.rt, ref || c.sandbox, msg, timeout: 30_000)

  defp perl(c, code, args \\ [], ref \\ nil) do
    {:ok, result} =
      call(c, ref, {:run, "perl", ["-e", code | Enum.map(args, &to_string/1)], c.dir})

    result
  end

  # Starts `code` in a run that prints its ports to the file `name`, and
  # returns `{task, ports}` once it has.
  defp background(c, name, code, ref \\ nil) do
    code = ~s|open my $f, ">", "#{name}.new"; print $f $ENV{SANDBOX_PORTS}; close $f; #{code}|
    code = code <> ~s|rename "#{name}.new", "#{name}"; sleep 30;|
    task = Task.async(fn -> perl(c, code, [], ref) end)
    {task, c.dir |> Path.join(name) |> await_file() |> ports()}
  end

  defp await_file(path, tries \\ 200) do
    case File.read(path) do
      {:ok, text} ->
        text

      _ when tries > 0 ->
        Process.sleep(25)
        await_file(path, tries - 1)
    end
  end

  defp ports(text), do: text |> String.split(" ") |> Enum.map(&String.to_integer/1)

  @listen ~S|use Socket; socket(my $s, PF_INET, SOCK_STREAM, 0); setsockopt($s, SOL_SOCKET, SO_REUSEADDR, 1);
    bind($s, sockaddr_in((split / /, $ENV{SANDBOX_PORTS} // 20000)[0], INADDR_LOOPBACK)) && listen($s, 5) or die "refused: $!\n";|

  defp connect(ip, port), do: :gen_tcp.connect(ip, port, [active: false], 1000)

  test "a run gets no ports unless the host gives them", c do
    {:ok, sandbox} = Sandbox.start(c.rt, write: [c.dir], env: @env)
    assert {:ok, %{"ports" => 0}} = call(c, sandbox, {:allowed})
    assert %{"stdout" => ""} = perl(c, ~S|print $ENV{SANDBOX_PORTS} // ""|, [], sandbox)
    assert {:error, %{"kind" => "limits"}} = call(c, sandbox, {:within, %{"ports" => 1}})
  end

  test "a run listens on its ports and connects to them", c do
    for {ip, family} <- [{"127.0.0.1", "INET"}, {"::1", "INET6"}] do
      code = ~s|
        use Socket qw(:all); my @p = split / /, $ENV{SANDBOX_PORTS}; @p == 2 or die "ports";
        for my \$p (@p) {
          my \$a = "#{family}" eq "INET" ? sockaddr_in(\$p, inet_aton("#{ip}")) : pack_sockaddr_in6(\$p, inet_pton(AF_INET6, "#{ip}"));
          socket(my \$l, PF_#{family}, SOCK_STREAM, 0); setsockopt(\$l, SOL_SOCKET, SO_REUSEADDR, 1);
          bind(\$l, \$a) && listen(\$l, 5) or die "listen: $!";
          socket(my \$c, PF_#{family}, SOCK_STREAM, 0); connect(\$c, \$a) or die "connect: $!";
          accept(my \$s, \$l) or die "accept: $!"; syswrite(\$c, "hello "); sysread(\$s, my \$got, 6); print \$got;
        }|

      assert %{"status" => 0, "stdout" => "hello hello "} = perl(c, code)
    end
  end

  # Tries every bind the sockets API offers at each of the addresses given
  # as "family,address,scope", and prints those that work.
  @attack ~S"""
  use Socket qw(:all);
  my ($port, @addresses) = @ARGV;
  $port = (split / /, $ENV{SANDBOX_PORTS})[0] if $port eq "own";
  # SO_REUSEADDR, SO_REUSEPORT and the private SO_REUSESHAREUID.
  for my $options ([], [4], [0x200], [4, 0x200], [4, 0x200, 0x1025]) {
    for (@addresses) {
      my ($family, $ip, $scope) = split /,/;
      my $v6 = $family eq "inet6";
      for my $only ($v6 ? (0, 1) : (0)) {
        for my $interface (0, $scope || ()) {
          socket(my $s, $v6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0) or die;
          setsockopt($s, SOL_SOCKET, $_, 1) for @$options;
          setsockopt($s, 41, 27, $only) if $v6;
          setsockopt($s, 41, 125, $interface) if $v6 && $interface;
          my $a = $v6 ? pack_sockaddr_in6($port, inet_pton(AF_INET6, $ip), $scope) : sockaddr_in($port, inet_aton($ip));
          print "$ip%$scope port $port options @$options only $only\n" if bind($s, $a) && listen($s, 1);
        }
      }
    }
  }
  print "done";
  """

  @tag skip: !@macos && "Linux isolates listeners in a network namespace"
  test "a run can't listen at any address that other machines reach", c do
    {:ok, interfaces} = :net.getifaddrs()

    addresses =
      for %{addr: %{family: family, addr: ip} = address} when family in [:inet, :inet6] <-
            interfaces,
          ip != {0, 0, 0, 0, 0, 0, 0, 1} and elem(ip, 0) != 127,
          do: {family, :inet.ntoa(ip), Map.get(address, :scope_id, 0)}

    wildcards = [{:inet, ~c"0.0.0.0", 0}, {:inet6, ~c"::", 0}, {:inet6, ~c"::ffff:0.0.0.0", 0}]
    mapped = for {:inet, ip, _} <- addresses, do: {:inet6, ~c"::ffff:" ++ ip, 0}
    all = for {f, ip, scope} <- wildcards ++ mapped ++ addresses, do: "#{f},#{ip},#{scope}"

    assert %{"status" => 0, "stdout" => "done"} = perl(c, @attack, ["own" | all])

    # The same binds work outside the sandbox, where nothing holds them.
    {out, 0} = System.cmd("perl", ["-e", @attack, "20001" | all])
    for {_, ip, _} <- addresses, do: assert(out =~ "#{ip}%")
    assert out =~ "0.0.0.0%0"
    assert out =~ ":::%0" or out =~ "::%0"
  end

  @tag skip: !@macos && "Linux isolates listeners in a network namespace"
  test "every other port, UDP and an unnamed port are refused", c do
    {:ok, listener} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, open} = :inet.port(listener)

    code = ~S"""
    use Socket qw(:all);
    my ($open) = @ARGV; my ($own) = split / /, $ENV{SANDBOX_PORTS};
    my $lo = INADDR_LOOPBACK;
    sub tcp { socket(my $s, PF_INET, SOCK_STREAM, 0); setsockopt($s, SOL_SOCKET, SO_REUSEADDR, 1); $s }
    sub udp { socket(my $s, PF_INET, SOCK_DGRAM, 0); $s }
    my %tries = (
      "bind port 0" => sub { bind(tcp(), sockaddr_in(0, $lo)) },
      "listen unbound" => sub { listen(tcp(), 1) },
      "bind another port" => sub { bind(tcp(), sockaddr_in(19999, $lo)) },
      "bind 4100" => sub { bind(tcp(), sockaddr_in(4100, $lo)) },
      "connect to another port" => sub { connect(tcp(), sockaddr_in($open, $lo)) },
      "connect to the internet" => sub { connect(tcp(), sockaddr_in(443, inet_aton("1.1.1.1"))) },
      "connect to its port elsewhere" => sub { connect(tcp(), sockaddr_in($own, inet_aton("1.1.1.1"))) },
      "bind UDP" => sub { bind(udp(), sockaddr_in($own, $lo)) },
      "send UDP" => sub { send(udp(), "x", 0, sockaddr_in($own, $lo)) },
      "resolve" => sub { my ($err) = getaddrinfo("example.com", "http"); !$err },
    );
    for my $name (sort keys %tries) {
      $! = 0;
      if ($tries{$name}->()) { print "$name worked\n" }
      elsif ($name ne "resolve" && !$!{EPERM}) { print "$name: $!\n" }
    }
    print "done";
    """

    assert %{"status" => 0, "stdout" => "done"} = perl(c, code, [open])
    :gen_tcp.close(listener)
  end

  test "runs at once get ports of their own", c do
    {one, [a | _] = first} = background(c, "one", @listen)
    {two, [b | _] = second} = background(c, "two", @listen)
    assert length(first) == 2 and length(second) == 2
    assert first -- second == first

    if @macos do
      # The host reaches both, and a third run neither.
      for port <- [a, b], do: assert({:ok, _} = connect({127, 0, 0, 1}, port))

      try_both = ~S"""
      use Socket;
      for my $p (@ARGV) {
        socket(my $s, PF_INET, SOCK_STREAM, 0); print "connected\n" if connect($s, sockaddr_in($p, INADDR_LOOPBACK));
        socket($s, PF_INET, SOCK_STREAM, 0); setsockopt($s, SOL_SOCKET, SO_REUSEPORT, 1);
        print "bound\n" if bind($s, sockaddr_in($p, INADDR_LOOPBACK));
        print "$!\n" unless $!{EPERM};
      }
      print "done";
      """

      assert %{"status" => 0, "stdout" => "done"} = perl(c, try_both, [a, b])
    end

    for task <- [one, two], do: Task.shutdown(task, :brutal_kill)
  end

  test "ports come back when a run ends or is killed, later than the others", c do
    # A range of two runs' ports, for one run at a time.
    first = 32_000 + 4 * rem(System.unique_integer([:positive]), 100)

    sandbox =
      start!(c.rt, c.dir, port_range: first..(first + 3), max_runs: 1, wall: 1)

    given =
      for code <- ["1;", "sleep 30;", "1;", @listen <> "sleep 30;", "1;", "1;"] do
        result = perl(c, "$| = 1; print $ENV{SANDBOX_PORTS};" <> code, [], sandbox)
        if code =~ "sleep", do: assert(result["killed"] == "wall")
        # The run's worker frees them after it replies.
        Process.sleep(50)
        ports(result["stdout"])
      end

    assert Enum.sort(Enum.uniq(List.flatten(given))) == Enum.to_list(first..(first + 3))
    for [a, b] <- Enum.chunk_every(given, 2, 1, :discard), do: assert(a != b)
  end

  @tag skip: !@macos && "runs on Linux share no ports with the host"
  test "a run gets no port that something else uses, and none when too few are left", c do
    first = 31_000 + 2 * rem(System.unique_integer([:positive]), 400)
    options = [port_range: first..(first + 1), max_runs: 1]

    for ip <- [{127, 0, 0, 1}, {0, 0, 0, 0}] do
      sandbox = start!(c.rt, c.dir, options)
      {:ok, taken} = :gen_tcp.listen(first, ip: ip, reuseaddr: true)

      assert {:error, %{"kind" => "sandbox", "reason" => "busy"}} =
               call(c, sandbox, {:run, "true", [], c.dir})

      :gen_tcp.close(taken)
      assert {:ok, %{"status" => 0}} = call(c, sandbox, {:run, "true", [], c.dir})
    end

    # Another sandbox, such as another host's, shares the range.
    [one, two] = for _ <- 1..2, do: start!(c.rt, c.dir, options)
    {task, _} = background(c, "one", "1;", one)
    assert {:error, %{"reason" => "busy"}} = call(c, two, {:run, "true", [], c.dir})
    Task.shutdown(task, :brutal_kill)
  end

  @tag skip: !@macos && "only macOS holds ports"
  test "an address the machine gets later is held, or found taken" do
    range = 30_000..30_499
    {:ok, held, _} = Ports.take(range, Enum.random(range), 1, [], true)
    [port] = held.ports

    # Forget one address, as if the machine got it just now.
    {{_, address} = key, socket} = Enum.find(held.sockets, fn {{_, a}, _} -> a.addr != :any end)
    :socket.close(socket)
    held = %{held | sockets: Map.delete(held.sockets, key)}
    assert {:ok, %{sockets: %{^key => again}} = held} = Ports.refresh(held)
    assert {:ok, ^held} = Ports.refresh(held)

    :socket.close(again)
    held = %{held | sockets: Map.delete(held.sockets, key)}
    {:ok, other} = :socket.open(address.family, :stream, :tcp)
    :ok = :socket.setopt(other, {:socket, :reuseaddr}, true)
    :ok = :socket.bind(other, Map.put(address, :port, port))
    assert {:taken, held} = Ports.refresh(held)
    :socket.close(other)
    Ports.release(held)
  end

  test "a reference's ports only shrink", c do
    assert {:ok, %{"ports" => 2}} = call(c, {:allowed})
    {:ok, one} = call(c, {:within, %{"ports" => 1}})
    assert {:ok, %{"ports" => 1}} = call(c, one, {:allowed})
    assert %{"stdout" => port} = perl(c, "print $ENV{SANDBOX_PORTS}", [], one)
    assert [_] = ports(port)

    assert {:error, %{"kind" => "limits"}} = call(c, one, {:within, %{"ports" => 2}})

    for value <- [-1, 1.0, "1", nil, [21_000]],
        do: assert({:error, %{"kind" => "type"}} = call(c, one, {:within, %{"ports" => value}}))

    {:ok, none} = call(c, one, {:within, %{"ports" => 0}})
    assert %{"status" => s, "stderr" => "refused" <> _} = perl(c, @listen, [], none)
    assert s != 0
    assert {:error, %{"kind" => "limits"}} = call(c, none, {:within, %{"ports" => 1}})
  end

  test "the host's range is checked", c do
    good = [ports: 2, port_range: 21_000..21_999, never_ports: [4100, 4101]]
    assert {:ok, _} = Sandbox.start(c.rt, good)

    for {bad, message} <- [
          {[port_range: nil], "is a range"},
          {[port_range: 21_000..21_999//2], "is a range"},
          {[port_range: 4000..4999], "holds 4100"},
          {[port_range: 1000..2000], "lies between"},
          {[port_range: 65_000..70_000], "lies between"},
          {[port_range: 21_000..21_006], "fewer"},
          {[port_range: 40_000..60_000], "overlaps"},
          {[never_ports: 4100], "never_ports"},
          {[ports: 65], "from 0 to 64"},
          {[ports: -1], "from 0 to 64"}
        ] do
      assert {:error, %{"kind" => "type", "message" => text}} =
               Sandbox.start(c.rt, Keyword.merge(good, bad))

      assert text =~ message
    end
  end
end

defmodule Glebe.SandboxLinuxTest do
  use ExUnit.Case, async: true

  # Bubblewrap runs only on Linux.
  @moduletag :linux
  @moduletag :sandbox

  alias Glebe.{Runtime, Sandbox}
  alias Glebe.Sandbox.Policy

  setup do
    dir = Path.join(System.tmp_dir!(), "glebe-sandbox-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, dir} = Policy.real_path(dir)
    {:ok, rt} = Runtime.start_link()
    {:ok, sandbox} = Sandbox.start(rt, write: [dir], wall: 20)
    %{rt: rt, sandbox: sandbox, dir: dir}
  end

  test "a process that leaves its group and parent still ends with the run", c do
    script = ~S"""
    use POSIX;
    exit if fork;
    POSIX::setsid();
    exit if fork;
    open my $f, ">", "pids"; print $f $$; close $f;
    sleep 60;
    """

    assert {:ok, %{"status" => 0}} =
             Runtime.call(c.rt, c.sandbox, {:run, "perl", ["-e", script], c.dir}, timeout: 30_000)

    Process.sleep(500)
    # The id is the process's in the run's PID namespace, so look for
    # the command instead.
    {out, _} = System.cmd("ps", ["-A", "-o", "args="])
    refute out =~ "sleep 60"
  end

  test "a Unix socket can't be made, even in a writable directory", c do
    code =
      ~S{use IO::Socket::UNIX; IO::Socket::UNIX->new(Local => "s", Listen => 1) or die "refused: $!\n"}

    assert {:ok, %{"status" => s, "stderr" => err}} =
             Runtime.call(c.rt, c.sandbox, {:run, "perl", ["-e", code], c.dir}, timeout: 30_000)

    assert s != 0
    assert err =~ "refused"
  end
end

defmodule Glebe.SandboxUnconfinedTest do
  # An unconfined sandbox needs no sandbox program, so these tests run
  # inside a sandbox too.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Glebe.{Code, Runtime, Sandbox}
  alias Glebe.Sandbox.Policy

  @agent """
  import "glebe/sandbox"

  actor Agent {
    on narrow(sandbox, dir) {
      let narrow = Sandbox.within(sandbox, {"read": [dir], "write": [dir]})
      return Sandbox.allowed(narrow)
    }

    on unconfine(sandbox) {
      try {
        Sandbox.within(sandbox, {"confined": true})
      } catch err {
        return err["kind"]
      }
    }
  }
  """

  setup do
    base = Path.join(System.tmp_dir!(), "glebe-unconfined-#{System.unique_integer([:positive])}")
    for d <- ["write", "other"], do: File.mkdir_p!(Path.join(base, d))
    on_exit(fn -> File.rm_rf!(base) end)
    {:ok, base} = Policy.real_path(base)
    {:ok, rt} = Runtime.start_link()

    {result, log} =
      with_log(fn ->
        Sandbox.start(rt,
          write: [Path.join(base, "write")],
          env: %{"PATH" => "/usr/bin:/bin", "A" => "1"},
          wall: 2,
          dangerously_unconfined: true
        )
      end)

    {:ok, sandbox} = result

    %{
      rt: rt,
      sandbox: sandbox,
      log: log,
      write: Path.join(base, "write"),
      other: Path.join(base, "other")
    }
  end

  defp call(c, ref \\ nil, msg), do: Runtime.call(c.rt, ref || c.sandbox, msg, timeout: 30_000)

  test "logs a warning when it starts", c do
    assert c.log =~ "[warning]"
    assert c.log =~ "unconfined"
  end

  test "runs a program with the run's directory, environment and TMPDIR", c do
    assert {:ok, %{"status" => 0, "stdout" => out}} =
             call(c, {:run, "sh", ["-c", "pwd; env | sort"], c.write})

    [pwd | env] = String.split(out, "\n", trim: true)
    assert pwd == c.write

    assert ["A=1", "PATH=/usr/bin:/bin", "TMPDIR=" <> tmp] =
             Enum.reject(env, &(&1 =~ ~r/^(PWD|SHLVL|_)=/))

    assert tmp =~ "glebe-sandbox/run-"
    refute File.exists?(tmp)
  end

  test "the operating system confines nothing", c do
    # Only an outer sandbox could stop this write.
    assert {:ok, %{"status" => 0}} =
             call(c, {:run, "sh", ["-c", "echo x > #{c.other}/x"], c.write})

    assert File.read!(Path.join(c.other, "x")) == "x\n"
  end

  test "keeps the limits", c do
    assert {:ok, %{"killed" => "wall"}} = call(c, {:run, "sleep", ["30"], c.write})
  end

  test "references still check directories and narrow", c do
    assert {:error, %{"kind" => "sandbox", "reason" => "outside"}} =
             call(c, {:run, "pwd", [], c.other})

    assert {:error, %{"kind" => "sandbox", "reason" => "outside"}} =
             call(c, {:within, %{"write" => [c.other]}})

    assert {:ok, %{"confined" => false}} = call(c, {:allowed})
    {:ok, narrow} = call(c, {:within, %{"write" => []}})
    assert {:ok, %{"confined" => false, "write" => []}} = call(c, narrow, {:allowed})
  end

  test "guest code sees it in allowed and can't change it", c do
    {:ok, _} = Code.load(c.rt, %{"agent" => @agent})
    {:ok, agent, _} = Runtime.spawn_root(c.rt, "agent.Agent")
    dir = c.write

    assert {:ok, %{"confined" => false, "read" => [^dir]}} =
             Runtime.call(c.rt, agent, {:narrow, c.sandbox, dir})

    assert {:ok, "type"} = Runtime.call(c.rt, agent, {:unconfine, c.sandbox})
  end

  test "only a boolean turns it on", c do
    assert {:error, %{"kind" => "type"}} = Sandbox.start(c.rt, dangerously_unconfined: "yes")
  end
end
