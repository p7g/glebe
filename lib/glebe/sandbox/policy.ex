defmodule Glebe.Sandbox.Policy do
  @moduledoc false
  # Turns what a sandbox reference reaches into the command line that
  # enforces it: a Seatbelt profile for `sandbox-exec` on macOS, and
  # bubblewrap arguments with a seccomp filter on Linux. Also resolves
  # directories to the real paths both of them match against.

  import Bitwise

  # The directories every run reads to load programs and libraries,
  # unless the host names its own. Those that don't exist are skipped.
  @system %{
    macos: [
      "/usr",
      "/bin",
      "/sbin",
      "/System",
      "/Library/Developer/CommandLineTools",
      "/etc",
      # /bin/sh and the developer tools' shims follow links here.
      "/var/select"
    ],
    linux: ["/usr", "/bin", "/sbin", "/lib", "/lib32", "/lib64", "/libx32", "/etc"]
  }

  # Sysctls a program reads to learn the machine it runs on. Leave out
  # kern.proc and kern.procargs, which describe other processes.
  @sysctls [
    {:prefix, "hw."},
    {:prefix, "machdep."},
    {:name, "kern.argmax"},
    {:name, "kern.hostname"},
    {:name, "kern.maxfiles"},
    {:name, "kern.maxfilesperproc"},
    {:name, "kern.ngroups"},
    {:name, "kern.osproductversion"},
    {:name, "kern.osrelease"},
    {:name, "kern.ostype"},
    {:name, "kern.osvariant_status"},
    {:name, "kern.osversion"},
    {:name, "kern.secure_kernel"},
    {:name, "kern.usrstack64"},
    {:name, "kern.version"},
    {:name, "security.mac.lockdown_mode_state"},
    {:name, "sysctl.proc_cputype"},
    {:name, "vm.loadavg"}
  ]

  # What each browser needs on macOS beyond the ordinary profile, as fixed
  # profile lines. The comment on "Browsers" in Glebe.Sandbox lists what
  # they expose, so keep the two in step.
  @browsers %{
    chrome: [
      # Chrome registers as an application when it starts, and aborts when
      # it can't.
      "(allow mach-lookup (global-name \"com.apple.coreservices.launchservicesd\"))",
      # Its processes find each other under a name that ends in the first
      # one's process id.
      ~S{(allow mach-lookup (global-name-regex #"^com\.google\.Chrome\.MachPortRendezvousServer\.[0-9]+$"))},
      ~S{(allow mach-register (global-name-regex #"^com\.google\.Chrome\.MachPortRendezvousServer\.[0-9]+$"))},
      # It aborts when it can't tell whether it runs in a virtual machine.
      "(allow sysctl-read (sysctl-name \"kern.hv_vmm_present\"))"
      # Leave out com.apple.windowserver.active. Headless Chrome driven over
      # --remote-debugging-pipe doesn't need it, and with it any program of
      # the run could draw on the desktop.
    ]
  }

  @doc false
  # Returns the browsers a sandbox can allow.
  def browsers, do: Map.keys(@browsers)

  @doc false
  # Returns the default system directories for `platform`.
  def system_defaults(platform), do: Map.fetch!(@system, platform)

  @doc false
  # Returns `{:ok, path}` with the absolute path `path` with every
  # symbolic link resolved and every `.` and `..` removed, or
  # `{:error, reason}` when some part of it doesn't exist or can't be
  # read.
  def real_path("/" <> _ = path), do: resolve("/", Path.split(path) |> tl(), 0)
  def real_path(_path), do: {:error, :relative}

  defp resolve(_prefix, _rest, links) when links > 40, do: {:error, :eloop}
  defp resolve(prefix, [], _links), do: {:ok, prefix}
  defp resolve(prefix, ["." | rest], links), do: resolve(prefix, rest, links)
  defp resolve(prefix, [".." | rest], links), do: resolve(Path.dirname(prefix), rest, links)

  defp resolve(prefix, [part | rest], links) do
    path = Path.join(prefix, part)

    case :file.read_link_all(path) do
      {:ok, target} ->
        # A relative target is resolved from the link's directory, which
        # `prefix` already is.
        case Path.split(IO.chardata_to_string(target)) do
          ["/" | parts] -> resolve("/", parts ++ rest, links + 1)
          parts -> resolve(prefix, parts ++ rest, links + 1)
        end

      {:error, :einval} ->
        # Not a link: check it exists, so a missing part fails here.
        case File.lstat(path) do
          {:ok, _} -> resolve(path, rest, links)
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc false
  # Returns `{:ok, dir}` with the real path of the directory `path`, or
  # `{:error, message}`.
  def directory(path) when is_binary(path) do
    with false <- String.contains?(path, <<0>>),
         {:ok, real} <- real_path(path),
         {:ok, %File.Stat{type: :directory}} <- File.stat(real) do
      {:ok, real}
    else
      true -> {:error, "a path can't hold NUL"}
      {:error, :relative} -> {:error, "#{inspect(path)} isn't an absolute path"}
      {:ok, _} -> {:error, "#{inspect(path)} isn't a directory"}
      {:error, reason} -> {:error, "#{inspect(path)}: #{:file.format_error(reason)}"}
    end
  end

  @doc false
  # Returns true when `path` is `dir` or lies inside it. Both are real
  # paths.
  def inside?(path, "/"), do: String.starts_with?(path, "/")
  def inside?(path, dir), do: path == dir or String.starts_with?(path, dir <> "/")

  @doc false
  # Returns true when `path` is inside one of `dirs`.
  def inside_any?(path, dirs), do: Enum.any?(dirs, &inside?(path, &1))

  @doc false
  # Returns the system entries for `paths`: `{path, real}` for each that
  # exists, where `real` is its real path. Linux binds a link as a link,
  # so a program finds `/bin/sh` where it expects it.
  def system(paths) do
    for path <- paths, {:ok, real} <- [real_path(path)], do: {path, real}
  end

  # ---------------------------------------------------------------------
  # macOS

  @doc false
  # Returns the arguments of `sandbox-exec` that run `program` with
  # `args` under a profile that reads the system directories, reads
  # `read`, writes `write`, binds and connects to Unix sockets under
  # `write`, listens on and connects to the loopback ports `ports` over
  # TCP, and denies everything else, the rest of the network included.
  # `browser`, nil or one of `browsers/0`, adds what that browser needs.
  # `Glebe.Sandbox.Ports` keeps the listeners off other addresses. Paths
  # go in as parameters, so no path is ever parsed as profile text.
  def seatbelt(scope, ports, browser, system, program, args) do
    # A program reaches /etc through the link /etc, so it reads the
    # link's metadata as well as the directory it leads to.
    links = for {path, real} <- system, path != real, do: path
    system = Enum.map(system, &elem(&1, 1))
    read = Enum.reject(scope.read, &inside_any?(&1, scope.write))
    metadata = Enum.uniq(links ++ ancestors(links ++ system ++ scope.read))

    params =
      Enum.with_index(system, &{"S#{&2}", &1}) ++
        Enum.with_index(read, &{"R#{&2}", &1}) ++
        Enum.with_index(scope.write, &{"W#{&2}", &1}) ++
        Enum.with_index(metadata, &{"A#{&2}", &1})

    rule = fn prefix, filter ->
      for {name, _} <- params,
          String.starts_with?(name, prefix),
          do: "(#{filter} (param \"#{name}\"))"
    end

    unix_sockets = fn side, filters ->
      Enum.map(filters, &"(#{side} unix-socket #{&1})")
    end

    tcp = fn side -> Enum.map(ports, &"(#{side} tcp \"localhost:#{&1}\")") end

    profile =
      Enum.join(
        [
          "(version 1)",
          "(deny default)",
          "(allow process-exec)",
          "(allow process-fork)",
          "(allow process-info* (target same-sandbox))",
          "(allow signal (target same-sandbox))",
          "(allow sysctl-read #{sysctls()})",
          # dyld reads the root itself before it maps a library.
          "(allow file-read* (literal \"/\"))",
          allow("file-read-metadata", rule.("A", "literal")),
          allow("file-read*", rule.("S", "subpath") ++ rule.("R", "subpath")),
          allow("file-read* file-write*", rule.("W", "subpath")),
          # Seatbelt matches a Unix socket's real path, so neither `..`
          # nor a link leads out of a writable directory.
          allow("network-bind", unix_sockets.("local", rule.("W", "subpath"))),
          allow("network-outbound", unix_sockets.("remote", rule.("W", "subpath"))),
          # "localhost" matches the wildcard address and every address of
          # this machine, and no narrower filter exists.
          allow("network-bind network-inbound", tcp.("local")),
          allow("network-outbound", tcp.("remote")),
          "(allow file-read* file-write-data file-ioctl (literal \"/dev/null\"))",
          "(allow file-read* (literal \"/dev/zero\") (literal \"/dev/random\") (literal \"/dev/urandom\"))"
          | if(browser, do: Map.fetch!(@browsers, browser), else: [])
        ],
        "\n"
      )

    defines = Enum.flat_map(params, fn {name, path} -> ["-D", "#{name}=#{path}"] end)
    ["-p", profile] ++ defines ++ ["--", program | args]
  end

  defp allow(_ops, []), do: ""
  defp allow(ops, filters), do: "(allow #{ops} #{Enum.join(filters, " ")})"

  defp sysctls do
    Enum.map_join(@sysctls, " ", fn
      {:prefix, name} -> "(sysctl-name-prefix \"#{name}\")"
      {:name, name} -> "(sysctl-name \"#{name}\")"
    end)
  end

  # Returns every proper ancestor of `dirs`, which a program stats when
  # it resolves a path such as its working directory.
  defp ancestors(dirs) do
    dirs
    |> Enum.flat_map(fn dir ->
      dir |> Stream.iterate(&Path.dirname/1) |> Enum.take_while(&(&1 != "/")) |> tl()
    end)
    |> Enum.uniq()
  end

  # ---------------------------------------------------------------------
  # Linux

  @doc false
  # Returns the arguments of `bwrap` that run `program` with `args` in
  # `dir`, in new namespaces with no network, seeing only the system
  # entries read-only, `read` read-only and `write` writable. The
  # seccomp filter comes from file descriptor 3.
  def bubblewrap(scope, system, program, args, dir) do
    system_args =
      Enum.flat_map(system, fn {path, real} ->
        case :file.read_link_all(path) do
          {:ok, target} -> ["--symlink", IO.chardata_to_string(target), path]
          _ -> ["--ro-bind", real, path]
        end
      end)

    # Bind outer directories before the ones inside them, so a writable
    # directory inside a read-only one stays writable.
    binds =
      (Enum.map(scope.write, &{&1, "--bind"}) ++
         for(r <- scope.read, not inside_any?(r, scope.write), do: {r, "--ro-bind"}))
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.flat_map(fn {path, flag} -> [flag, path, path] end)

    ["--die-with-parent", "--new-session", "--unshare-all", "--seccomp", "3"] ++
      ["--proc", "/proc", "--dev", "/dev"] ++
      system_args ++ binds ++ ["--chdir", dir, "--", program | args]
  end

  # seccomp_data offsets and BPF opcodes, from linux/seccomp.h and
  # linux/filter.h.
  @nr 0
  @arch 4
  @arg0 16
  @ld_abs 0x20
  @jeq 0x15
  @jge 0x35
  @ret 0x06
  @allow 0x7FFF0000
  @kill_process 0x80000000
  @errno_eperm 0x00050000 ||| 1

  @arches %{
    x86_64: %{audit: 0xC000003E, socket: 41, io_uring_setup: 425},
    aarch64: %{audit: 0xC00000B7, socket: 198, io_uring_setup: 425}
  }

  @doc false
  # Returns the machine `:erlang.system_info(:system_architecture)` names,
  # :x86_64 or :aarch64, or nil for another.
  def arch do
    case to_string(:erlang.system_info(:system_architecture)) do
      "x86_64" <> _ -> :x86_64
      "aarch64" <> _ -> :aarch64
      "arm64" <> _ -> :aarch64
      _ -> nil
    end
  end

  @doc false
  # Returns the seccomp filter for `arch`, as the bytes of the
  # `sock_filter` array bubblewrap's `--seccomp` reads. It refuses with
  # EPERM a `socket` call for AF_UNIX, which a new network namespace
  # doesn't isolate, and `io_uring_setup`, whose operations open sockets
  # without calling `socket`. It kills a process that makes a system
  # call for another architecture, and refuses the x32 numbers.
  def seccomp(arch) do
    %{audit: audit, socket: socket, io_uring_setup: io_uring} = Map.fetch!(@arches, arch)

    [
      {:ld, @arch},
      {:jeq, audit, :next, :kill},
      {:ld, @nr},
      {:jge, 0x40000000, :deny, :next},
      {:jeq, io_uring, :deny, :next},
      {:jeq, socket, :next, :allow},
      {:ld, @arg0},
      {:jeq, 1, :deny, :allow},
      {:label, :allow},
      {:ret, @allow},
      {:label, :deny},
      {:ret, @errno_eperm},
      {:label, :kill},
      {:ret, @kill_process}
    ]
    |> assemble()
  end

  # Returns the encoded `sock_filter` array for `program`, with each
  # jump to a label turned into the offset from the next instruction.
  defp assemble(program) do
    {labels, _} =
      Enum.reduce(program, {%{}, 0}, fn
        {:label, name}, {labels, at} -> {Map.put(labels, name, at), at}
        _, {labels, at} -> {labels, at + 1}
      end)

    program
    |> Enum.reject(&match?({:label, _}, &1))
    |> Enum.with_index()
    |> Enum.map(fn
      {{:ld, offset}, _} -> insn(@ld_abs, 0, 0, offset)
      {{:ret, value}, _} -> insn(@ret, 0, 0, value)
      {{:jeq, k, t, f}, at} -> insn(@jeq, jump(t, at, labels), jump(f, at, labels), k)
      {{:jge, k, t, f}, at} -> insn(@jge, jump(t, at, labels), jump(f, at, labels), k)
    end)
    |> IO.iodata_to_binary()
  end

  defp jump(:next, _at, _labels), do: 0
  defp jump(label, at, labels), do: Map.fetch!(labels, label) - at - 1

  defp insn(code, jt, jf, k), do: <<code::little-16, jt::8, jf::8, k::little-32>>
end
