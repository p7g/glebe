defmodule Glebe.Files do
  @moduledoc """
  A native actor that keeps files in one directory and the directories
  below it.

      {:ok, files} = Glebe.Files.start(rt, dir: "data/log")

  A name is a path relative to the directory, such as `"log"` or
  `"docs/notes.md"`. No segment starts with a dot, and no segment, nor
  any directory the path passes through, may be a symbolic link, so a
  name can't reach outside the directory.

  Something else, such as a sandboxed program that writes the same
  directory, may swap a directory for a link while a message is
  handled. Reads, writes, appends and sizes check the file they opened
  against the name once it is open, and refuse a file reached through a
  link, so their data never comes from or goes to a file outside. A
  delete, and a listing of a directory, can't be checked that way: a
  swap at the wrong moment deletes the file of that name, or lists the
  directory, at the link's target. An append that loses such a race
  may leave an empty file at the link's target.

  `:append` and `:write` wait until the data is on disk (`fsync`)
  before they reply, unless the host passes `sync: false`.
  """

  use Glebe.Native,
    path: "glebe/files",
    doc: """
    Keeps files in one directory and the directories below it. Guest
    code reaches it through the functions of the library module
    glebe/files.
    """,
    handlers: [
      {"append(name, data)", "Adds to a file; see `Files.append`."},
      {"read(name, offset, count)", "Reads text from a file; see `Files.read`."},
      {"read_bytes(name, offset, count)", "Reads bytes from a file; see `Files.read_bytes`."},
      {"size(name)", "Returns a file's size; see `Files.size`."},
      {"write(name, data)", "Replaces a file's contents; see `Files.write`."},
      {"delete(name)", "Removes a file; see `Files.delete`."},
      {"list(dir)", "Lists a directory; see `Files.list`."},
      {"append_only()", "Returns an append-only reference; see `Files.append_only`."},
      {"only(name)", "Returns a reference to one file; see `Files.only`."},
      {"subdir(dir)", "Returns a reference to a directory below; see `Files.subdir`."}
    ]

  alias Glebe.Native

  @max_read 1024 * 1024
  @max_name 4096
  @max_depth 64

  # The facet of a reference from `start/2`: it appends, writes and
  # deletes, reaches every file, and starts at the directory itself.
  @root %{append_only: false, only: nil, base: []}

  @doc """
  Starts a files actor over the directory `:dir`, which must exist, in
  the runtime `rt`. Takes `:max_read`, the largest `count` a read may
  ask for (1 MiB by default), and `:sync` (true by default). Returns
  what `Glebe.Native.start/3` returns.
  """
  def start(rt, opts), do: Native.start(rt, __MODULE__, opts)

  @impl Native
  def init(opts) do
    dir = Keyword.fetch!(opts, :dir)

    case File.lstat(dir) do
      {:ok, %File.Stat{type: :directory}} ->
        {:ok,
         %{
           dir: Path.expand(dir),
           max_read: Keyword.get(opts, :max_read, @max_read),
           sync: Keyword.get(opts, :sync, true)
         }}

      _ ->
        {:error, failed("the directory #{inspect(dir)} doesn't exist or isn't a directory")}
    end
  end

  # A files actor holds no guest values.
  @impl Native
  def references(_state), do: nil

  @impl Native
  def handle_message(message, from, state) do
    facet = Native.facet(from) || @root
    reach = fn name, fun -> reach(state, facet, name, fun) end

    result =
      case data(message) do
        {:append, name, data} when is_binary(name) and is_binary(data) ->
          reach.(name, &append(state, &1, data))

        {:read, name, offset, count}
        when is_binary(name) and is_integer(offset) and offset >= 0 and is_integer(count) ->
          if count >= 4 and count <= state.max_read,
            do: reach.(name, &read(state, &1, offset, count)),
            else: {:error, type("a read's count is an integer from 4 to #{state.max_read}")}

        {:read_bytes, name, offset, count}
        when is_binary(name) and is_integer(offset) and offset >= 0 and is_integer(count) ->
          if count >= 1 and count <= state.max_read,
            do: reach.(name, &read_bytes(state, &1, offset, count)),
            else: {:error, type("a read's count is an integer from 1 to #{state.max_read}")}

        {:size, name} when is_binary(name) ->
          reach.(name, &size(state, &1))

        {:append_only} ->
          {:ok, Native.facet_ref(%{facet | append_only: true})}

        {:only, name} when is_binary(name) ->
          reach.(name, fn file ->
            {:ok, Native.facet_ref(%{facet | only: Enum.join(file.only, "/")})}
          end)

        {:list, dir} when is_binary(dir) ->
          within(state, facet, dir, &list(state, &1))

        {:subdir, dir} when is_binary(dir) ->
          within(state, facet, dir, &subdir(facet, &1))

        {:write, _, _} when facet.append_only ->
          {:error, no_handler(facet.append_only)}

        {:delete, _} when facet.append_only ->
          {:error, no_handler(facet.append_only)}

        {:write, name, data} when is_binary(name) and is_binary(data) ->
          reach.(name, &write(state, &1, data))

        {:delete, name} when is_binary(name) ->
          reach.(name, &delete(state, &1))

        {op, _, _} when op in [:append, :write] ->
          {:error, type("(:#{op}, name, data) takes a name and a string or bytes")}

        {op, _, _, _} when op in [:read, :read_bytes] ->
          {:error,
           type("(:#{op}, name, offset, count) takes a name and two integers, offset at least 0")}

        {op, _} when op in [:size, :delete, :only] ->
          {:error, type("a file name is a string")}

        {op, _} when op in [:list, :subdir] ->
          {:error, type("a directory is a string")}

        _ ->
          {:error, no_handler(facet.append_only)}
      end

    case result do
      {:ok, value} -> {:reply, value, state}
      {:error, error} -> {:error, error, state}
    end
  end

  defp no_handler(true) do
    %{
      "kind" => "no_handler",
      "message" =>
        "an append-only files reference takes (:append, name, data), (:read, name, offset, count), " <>
          "(:read_bytes, name, offset, count), (:size, name), (:list, dir), (:append_only,), " <>
          "(:only, name) and (:subdir, dir)"
    }
  end

  defp no_handler(false) do
    %{
      "kind" => "no_handler",
      "message" =>
        "a files reference takes (:append, name, data), (:read, name, offset, count), " <>
          "(:read_bytes, name, offset, count), (:size, name), (:write, name, data), " <>
          "(:delete, name), (:list, dir), (:append_only,), (:only, name) and (:subdir, dir)"
    }
  end

  # Returns `message` with the data of an append or write as a binary,
  # whether the guest sent a string or bytes.
  defp data({op, name, %Glebe.Bytes{data: data}}) when op in [:append, :write],
    do: {op, name, data}

  defp data(message), do: message

  # Calls `fun` with the file `name` names under the reference's facet,
  # once the name and the directories it passes through are checked. The
  # file is a map: `name`, the name the guest gave, `segments`, its path
  # from the actor's directory, and `path`, its absolute path.
  defp reach(state, facet, name, fun) do
    with {:ok, segments} <- segments(name),
         :ok <- only(facet, segments, name),
         segments = facet.base ++ segments,
         :ok <- parents(state, segments, name),
         path = Path.join([state.dir | segments]),
         :ok <- regular_or_missing(path, name) do
      fun.(%{
        name: name,
        segments: segments,
        path: path,
        only: Enum.drop(segments, length(facet.base))
      })
    end
  end

  # A one-file reference keeps the segments of its one file.
  defp only(%{only: nil}, _segments, _name), do: :ok

  defp only(%{only: only}, segments, name) do
    if Enum.join(segments, "/") == only,
      do: :ok,
      else:
        {:error,
         failed("this reference reaches only the file #{inspect(only)}, not #{inspect(name)}")}
  end

  # Calls `fun` with the segments of directory `dir`, "" for the
  # reference's own, once it is checked to be a directory.
  defp within(_state, %{only: only}, _dir, _fun) when only != nil,
    do: {:error, failed("this reference reaches only the file #{inspect(only)}")}

  defp within(state, facet, dir, fun) do
    with {:ok, segments} <- if(dir == "", do: {:ok, []}, else: segments(dir)),
         segments = facet.base ++ segments,
         :ok <- directories(state, segments, dir, false) do
      fun.(segments)
    end
  end

  # Returns `{:ok, segments}` for the path `name`, or a `file_failed`
  # error when it isn't a valid relative path.
  defp segments(name) do
    parts = String.split(name, "/")

    cond do
      byte_size(name) > @max_name ->
        {:error, failed("a name is at most #{@max_name} bytes")}

      length(parts) > @max_depth ->
        {:error, failed("a name has at most #{@max_depth} segments")}

      true ->
        Enum.reduce_while(parts, {:ok, []}, fn part, {:ok, acc} ->
          case valid_segment(part, name) do
            :ok -> {:cont, {:ok, [part | acc]}}
            error -> {:halt, error}
          end
        end)
        |> case do
          {:ok, acc} -> {:ok, Enum.reverse(acc)}
          error -> error
        end
    end
  end

  defp valid_segment(part, name) do
    cond do
      byte_size(part) == 0 ->
        {:error, failed("the name #{inspect(name)} is empty, or starts, ends or doubles a slash")}

      byte_size(part) > 255 ->
        {:error, failed("a segment of a name is at most 255 bytes")}

      String.starts_with?(part, ".") ->
        {:error, failed("the name #{inspect(name)} has a segment that starts with a dot")}

      part =~ ~r/[\\\x00-\x1f\x7f]/ ->
        {:error, failed("the name #{inspect(name)} holds a backslash or a control character")}

      true ->
        :ok
    end
  end

  # Checks the directories file `segments` passes through, creating the
  # missing ones only when the file is written. A missing directory is
  # fine otherwise: the file doesn't exist.
  defp parents(state, segments, name),
    do: directories(state, Enum.drop(segments, -1), name, :missing_ok)

  # Checks that each prefix of `segments` under the actor's directory is
  # a directory and not a link. `missing` says what a missing one means:
  # false refuses it, `:missing_ok` stops there, and `:create` makes it.
  defp directories(state, segments, name, missing) do
    segments
    |> Enum.scan(state.dir, &Path.join(&2, &1))
    |> Enum.reduce_while(:ok, fn path, :ok ->
      case File.lstat(path) do
        {:ok, %File.Stat{type: :directory}} ->
          {:cont, :ok}

        {:error, :enoent} when missing == :missing_ok ->
          {:halt, :ok}

        {:error, :enoent} when missing == :create ->
          case File.mkdir(path) do
            :ok -> {:cont, :ok}
            # Something made it meanwhile; the checks that follow see what.
            {:error, :eexist} -> {:cont, :ok}
            {:error, reason} -> {:halt, {:error, failed(name, reason)}}
          end

        {:error, :enoent} ->
          {:halt, {:error, failed("#{inspect(name)}: no such directory")}}

        {:ok, %File.Stat{type: type}} ->
          {:halt,
           {:error, failed("#{inspect(name)} passes through a #{type}, which isn't a directory")}}

        {:error, reason} ->
          {:halt, {:error, failed(name, reason)}}
      end
    end)
  end

  defp regular_or_missing(path, name) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular}} ->
        :ok

      {:error, :enoent} ->
        :ok

      {:error, :enotdir} ->
        :ok

      {:ok, %File.Stat{type: type}} ->
        {:error, failed("#{inspect(name)} is a #{type}, not a regular file")}

      {:error, reason} ->
        {:error, failed(name, reason)}
    end
  end

  # Returns :ok when the open `fd` is the regular file `segments` names
  # now, reached through directories only. Run it once a file is open:
  # an open file stays the same file, so once this passes, no later
  # swap of a directory for a link moves what the descriptor reaches.
  defp same_file(state, fd, segments, name) do
    with {:ok, opened} <- stat(:file.read_file_info(fd)),
         :ok <- directories(state, Enum.drop(segments, -1), name, false),
         {:ok, now} <- File.lstat(Path.join([state.dir | segments])),
         true <- now.type == :regular and opened.type == :regular,
         true <- {now.major_device, now.inode} == {opened.major_device, opened.inode} do
      :ok
    else
      {:error, %{} = error} ->
        {:error, error}

      _ ->
        {:error,
         failed(
           "#{inspect(name)} changed while it was opened, through a link or a move; try again"
         )}
    end
  end

  defp stat({:ok, record}), do: {:ok, File.Stat.from_record(record)}
  defp stat(error), do: error

  # Opens the file `file` with `modes` and calls `fun` with the
  # descriptor once `same_file/4` passes, closing it after.
  defp opened(state, file, modes, fun) do
    with {:ok, fd} <- open(file.path, modes) do
      try do
        with :ok <- same_file(state, fd, file.segments, file.name), do: fun.(fd)
      after
        :file.close(fd)
      end
    end
  end

  defp list(state, segments) do
    dir = Path.join([state.dir | segments])

    case File.ls(dir) do
      {:ok, names} ->
        entries =
          for name <- Enum.sort(names),
              not String.starts_with?(name, "."),
              entry = entry(Path.join(dir, name), name),
              entry != nil,
              do: entry

        {:ok, entries}

      {:error, reason} ->
        {:error, failed(Enum.join(segments, "/"), reason)}
    end
  end

  # Lists a regular file by its name, and a directory by its name and a
  # slash. Anything else is left out.
  defp entry(path, name) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular}} -> name
      {:ok, %File.Stat{type: :directory}} -> name <> "/"
      _ -> nil
    end
  end

  defp subdir(facet, segments), do: {:ok, Native.facet_ref(%{facet | base: segments})}

  defp append(state, file, data) do
    with :ok <- directories(state, Enum.drop(file.segments, -1), file.name, :create) do
      opened(state, file, [:append], fn fd ->
        with {:ok, offset} <- :file.position(fd, :eof),
             :ok <- :file.write(fd, data),
             :ok <- if(state.sync, do: :file.datasync(fd), else: :ok) do
          {:ok, offset}
        else
          {:error, reason} -> {:error, failed(file.name, reason)}
        end
      end)
    end
  end

  defp read(state, file, offset, count) do
    with {:ok, bytes} <- pread(state, file, offset, count),
         do: text(bytes, file.name, offset)
  end

  defp read_bytes(state, file, offset, count) do
    with {:ok, bytes} <- pread(state, file, offset, count),
         do: {:ok, {%Glebe.Bytes{data: bytes}, offset + byte_size(bytes)}}
  end

  # Returns `{:ok, bytes}` with at most `count` bytes of `file` from
  # `offset`, none at or past its end or when it doesn't exist.
  defp pread(state, file, offset, count) do
    result =
      opened(state, file, [:read], fn fd ->
        case :file.pread(fd, offset, count) do
          :eof -> {:ok, ""}
          {:ok, bytes} -> {:ok, bytes}
          {:error, reason} -> {:error, failed(file.name, reason)}
        end
      end)

    if missing?(result), do: {:ok, ""}, else: result
  end

  defp missing?({:error, %{"reason" => reason}}), do: reason in ["enoent", "enotdir"]
  defp missing?(_), do: false

  # Returns `(text, next)` for `bytes` read at `offset`, without the
  # bytes of a character cut off at the end.
  defp text(bytes, name, offset) do
    whole = whole_characters(bytes)

    if String.valid?(whole),
      do: {:ok, {whole, offset + byte_size(whole)}},
      else:
        {:error,
         %{
           "kind" => "bad_value",
           "message" =>
             "#{inspect(name)} from offset #{offset} isn't UTF-8 text; read from a character's start"
         }}
  end

  # Drop a character the read cut off: up to three trailing bytes that
  # begin a sequence longer than what follows them.
  defp whole_characters(bytes) do
    size = byte_size(bytes)

    cut =
      Enum.find(1..min(3, size)//1, 0, fn back ->
        <<byte>> = binary_part(bytes, size - back, 1)

        needed =
          cond do
            byte >= 0xF0 -> 4
            byte >= 0xE0 -> 3
            byte >= 0xC0 -> 2
            true -> nil
          end

        needed != nil and needed > back
      end)

    binary_part(bytes, 0, size - cut)
  end

  defp size(state, file) do
    result =
      opened(state, file, [:read], fn fd ->
        case stat(:file.read_file_info(fd)) do
          {:ok, info} -> {:ok, info.size}
          {:error, reason} -> {:error, failed(file.name, reason)}
        end
      end)

    if missing?(result), do: {:ok, 0}, else: result
  end

  # Write a temporary file beside the target and rename it over the
  # target, so a reader sees the old contents or the new. The temporary
  # name starts with a dot, which no guest name can. Check the temporary
  # file once it is open, so the data never lands outside; the rename
  # then names a file only this directory holds.
  defp write(state, file, data) do
    temp_name = ".tmp-" <> Integer.to_string(System.unique_integer([:positive]))
    temp = %{file | segments: Enum.drop(file.segments, -1) ++ [temp_name]}
    temp = %{temp | path: Path.join([state.dir | temp.segments])}

    result =
      with :ok <- directories(state, Enum.drop(file.segments, -1), file.name, :create) do
        opened(state, temp, [:write, :exclusive], fn fd ->
          with :ok <- :file.write(fd, data),
               :ok <- if(state.sync, do: :file.datasync(fd), else: :ok) do
            :ok
          else
            {:error, reason} -> {:error, failed(file.name, reason)}
          end
        end)
      end

    with :ok <- result,
         :ok <- rename(temp.path, file.path, file.name) do
      {:ok, nil}
    else
      error ->
        File.rm(temp.path)
        error
    end
  end

  defp rename(temp, path, name) do
    case :file.rename(temp, path) do
      :ok -> :ok
      {:error, reason} -> {:error, failed(name, reason)}
    end
  end

  defp delete(_state, file) do
    case File.rm(file.path) do
      :ok -> {:ok, nil}
      {:error, reason} when reason in [:enoent, :enotdir] -> {:ok, nil}
      {:error, reason} -> {:error, failed(file.name, reason)}
    end
  end

  defp open(path, modes) do
    case :file.open(path, [:raw, :binary | modes]) do
      {:ok, file} -> {:ok, file}
      {:error, reason} -> {:error, failed(Path.basename(path), reason)}
    end
  end

  defp failed(message), do: %{"kind" => "file_failed", "message" => message}

  defp failed(name, reason) do
    %{
      "kind" => "file_failed",
      "message" => "#{inspect(name)}: #{:file.format_error(reason)}",
      "reason" => if(is_atom(reason), do: Atom.to_string(reason), else: inspect(reason))
    }
  end

  defp type(message), do: %{"kind" => "type", "message" => message}
end
