defmodule Glebe.Files do
  @moduledoc """
  A native actor that keeps files in one directory.

      {:ok, files} = Glebe.Files.start(rt, dir: "data/log")

  Guest code sends it these messages, or calls the functions of the
  library module `glebe/files`, which send them:

    * `(:append, name, data)` - adds `data`, a string or bytes, to the
      end of the file `name`, creating it if it doesn't exist, and
      returns the byte offset at which `data` begins.
    * `(:read, name, offset, count)` - returns `(text, next)`: at most
      `count` bytes of the file from byte `offset`, cut back to whole
      UTF-8 characters, and the offset just after them. `text` is `""`
      at or past the end. `count` is an integer from 4 to the host's
      `:max_read`, so a read always takes at least one character.
    * `(:read_bytes, name, offset, count)` - returns `(bytes, next)`: at
      most `count` bytes of the file from byte `offset`, as a bytes
      value whatever they hold, and the offset just after them. `count`
      is an integer from 1 to the host's `:max_read`.
    * `(:size, name)` - returns the file's size in bytes.
    * `(:write, name, data)` - replaces the file's contents with `data`,
      a string or bytes, atomically: a reader sees the old contents or
      the new. Returns nil.
    * `(:delete, name)` - removes the file. Returns nil.
    * `(:append_only,)` - returns a reference to the same directory that
      takes only `:append`, `:read`, `:read_bytes`, `:size`,
      `:append_only` and `:only`, so it can't change what is already
      written.
    * `(:only, name)` - returns a reference to the same directory that
      reaches only the file `name`, with the same messages as the
      reference it came from. A reference that reaches one file can
      only make another to that same file.

  A file that doesn't exist has size 0 and reads as `""`. Deleting one
  does nothing.

  A name is one path segment: 1 to 255 bytes, with no `/`, `\\`, NUL or
  other control character, and not starting with `.`, which also rules
  out `.` and `..`. A name that is a symbolic link or anything but a
  regular file is refused, so a name can't reach outside the directory.
  The host's own processes could still swap a file for a link between
  the check and the open; guest code can't make links.

  A read that starts inside a character raises `bad_value`, since its
  bytes aren't text. Offsets from `:append` and from a read's `next`
  never do.

  Errors: a malformed argument raises `type`; a refused name, a name a
  reference doesn't reach, or a failure of the file system, raises
  `file_failed` with the name and the system's reason.

  `:append` and `:write` wait until the data is on disk (`fsync`)
  before they reply, unless the host passes `sync: false`.
  """

  @behaviour Glebe.Native

  alias Glebe.Native

  @max_read 1024 * 1024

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
  def describe do
    %{
      "name" => "Files",
      "doc" => "Keeps files in one directory. The module glebe/files wraps these messages.",
      "handlers" => [
        %{
          "name" => "append",
          "params" => ["name", "data"],
          "doc" =>
            "Adds `data`, a string or bytes, to the end of the file `name` and returns the byte offset where it begins."
        },
        %{
          "name" => "read",
          "params" => ["name", "offset", "count"],
          "doc" =>
            "Returns (text, next): at most `count` bytes from `offset`, in whole characters, and the offset after them."
        },
        %{
          "name" => "read_bytes",
          "params" => ["name", "offset", "count"],
          "doc" =>
            "Returns (bytes, next): at most `count` bytes from `offset` as a bytes value, and the offset after them."
        },
        %{
          "name" => "size",
          "params" => ["name"],
          "doc" => "Returns the file's size in bytes, 0 if it doesn't exist."
        },
        %{
          "name" => "write",
          "params" => ["name", "data"],
          "doc" =>
            "Replaces the file's contents with `data`, a string or bytes. Not on an append-only reference."
        },
        %{
          "name" => "delete",
          "params" => ["name"],
          "doc" => "Removes the file. Not on an append-only reference."
        },
        %{
          "name" => "append_only",
          "params" => [],
          "doc" => "Returns a reference to this directory that only appends, reads and sizes."
        },
        %{
          "name" => "only",
          "params" => ["name"],
          "doc" => "Returns a reference to this directory that reaches only the file `name`."
        }
      ]
    }
  end

  @impl Native
  def handle_message(message, from, state) do
    # A reference's facet is `{append_only?, only}`, where `only` is the
    # one name it reaches, or nil. One from `start/2` has none.
    {append_only?, only} = Native.facet(from) || {false, nil}
    reach = fn name, fun -> reach(state, only, name, fun) end

    result =
      case data(message) do
        {:append, name, data} when is_binary(name) and is_binary(data) ->
          reach.(name, &append(&1, data, state))

        {:read, name, offset, count}
        when is_binary(name) and is_integer(offset) and offset >= 0 and is_integer(count) ->
          if count >= 4 and count <= state.max_read,
            do: reach.(name, &read(&1, name, offset, count)),
            else: {:error, type("a read's count is an integer from 4 to #{state.max_read}")}

        {:read_bytes, name, offset, count}
        when is_binary(name) and is_integer(offset) and offset >= 0 and is_integer(count) ->
          if count >= 1 and count <= state.max_read,
            do: reach.(name, &read_bytes(&1, name, offset, count)),
            else: {:error, type("a read's count is an integer from 1 to #{state.max_read}")}

        {:size, name} when is_binary(name) ->
          reach.(name, &size/1)

        {:append_only} ->
          {:ok, Native.facet_ref({true, only})}

        {:only, name} when is_binary(name) ->
          reach.(name, fn _path -> {:ok, Native.facet_ref({append_only?, name})} end)

        {:write, _, _} when append_only? ->
          {:error, no_handler(append_only?)}

        {:delete, _} when append_only? ->
          {:error, no_handler(append_only?)}

        {:write, name, data} when is_binary(name) and is_binary(data) ->
          reach.(name, &write(&1, data, state))

        {:delete, name} when is_binary(name) ->
          reach.(name, &delete/1)

        {op, _, _} when op in [:append, :write] ->
          {:error, type("(:#{op}, name, data) takes a name and a string or bytes")}

        {op, _, _, _} when op in [:read, :read_bytes] ->
          {:error,
           type("(:#{op}, name, offset, count) takes a name and two integers, offset at least 0")}

        {op, _} when op in [:size, :delete, :only] ->
          {:error, type("a file name is a string")}

        _ ->
          {:error, no_handler(append_only?)}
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
          "(:read_bytes, name, offset, count), (:size, name), (:append_only,) and (:only, name)"
    }
  end

  defp no_handler(false) do
    %{
      "kind" => "no_handler",
      "message" =>
        "a files reference takes (:append, name, data), (:read, name, offset, count), " <>
          "(:read_bytes, name, offset, count), (:size, name), (:write, name, data), " <>
          "(:delete, name), (:append_only,) and (:only, name)"
    }
  end

  # Returns `message` with the data of an append or write as a binary,
  # whether the guest sent a string or bytes.
  defp data({op, name, %Glebe.Bytes{data: data}}) when op in [:append, :write],
    do: {op, name, data}

  defp data(message), do: message

  # Calls `fun` as `with_path/3` does, once `name` is checked against
  # `only`, the one name a reference reaches, or nil.
  defp reach(state, only, name, fun) do
    if only == nil or only == name,
      do: with_path(state, name, fun),
      else:
        {:error,
         failed("this reference reaches only the file #{inspect(only)}, not #{inspect(name)}")}
  end

  # Calls `fun` with the path of `name` in the directory once the name
  # and what it names are checked.
  defp with_path(state, name, fun) do
    with :ok <- valid_name(name),
         path = Path.join(state.dir, name),
         :ok <- regular_or_missing(path, name) do
      fun.(path)
    end
  end

  defp valid_name(name) do
    cond do
      byte_size(name) == 0 or byte_size(name) > 255 ->
        {:error, failed("a file name is 1 to 255 bytes")}

      String.starts_with?(name, ".") ->
        {:error, failed("the file name #{inspect(name)} starts with a dot")}

      name =~ ~r/[\/\\\x00-\x1f\x7f]/ ->
        {:error, failed("the file name #{inspect(name)} holds a slash or a control character")}

      true ->
        :ok
    end
  end

  defp regular_or_missing(path, name) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular}} ->
        :ok

      {:error, :enoent} ->
        :ok

      {:ok, %File.Stat{type: type}} ->
        {:error, failed("#{inspect(name)} is a #{type}, not a regular file")}

      {:error, reason} ->
        {:error, failed(name, reason)}
    end
  end

  defp append(path, data, state) do
    with {:ok, file} <- open(path, [:append]) do
      try do
        with {:ok, offset} <- :file.position(file, :eof),
             :ok <- :file.write(file, data),
             :ok <- if(state.sync, do: :file.datasync(file), else: :ok) do
          {:ok, offset}
        else
          {:error, reason} -> {:error, failed(Path.basename(path), reason)}
        end
      after
        :file.close(file)
      end
    end
  end

  defp read(path, name, offset, count) do
    with {:ok, bytes} <- pread(path, name, offset, count), do: text(bytes, name, offset)
  end

  defp read_bytes(path, name, offset, count) do
    with {:ok, bytes} <- pread(path, name, offset, count),
         do: {:ok, {%Glebe.Bytes{data: bytes}, offset + byte_size(bytes)}}
  end

  # Returns `{:ok, bytes}` with at most `count` bytes of the file at
  # `path` from `offset`, none at or past its end or when it doesn't
  # exist.
  defp pread(path, name, offset, count) do
    case open(path, [:read]) do
      {:ok, file} ->
        try do
          case :file.pread(file, offset, count) do
            :eof -> {:ok, ""}
            {:ok, bytes} -> {:ok, bytes}
            {:error, reason} -> {:error, failed(name, reason)}
          end
        after
          :file.close(file)
        end

      {:error, %{"reason" => "enoent"}} ->
        {:ok, ""}

      error ->
        error
    end
  end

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

  defp size(path) do
    case File.lstat(path) do
      {:ok, stat} -> {:ok, stat.size}
      {:error, :enoent} -> {:ok, 0}
      {:error, reason} -> {:error, failed(Path.basename(path), reason)}
    end
  end

  # Write a temporary file beside the target and rename it over the
  # target, so a reader sees the old contents or the new. The temporary
  # name starts with a dot, which no guest name can.
  defp write(path, data, state) do
    temp =
      Path.join(
        Path.dirname(path),
        ".tmp-" <> Integer.to_string(System.unique_integer([:positive]))
      )

    result =
      with {:ok, file} <- open(temp, [:write, :exclusive]) do
        try do
          with :ok <- :file.write(file, data),
               :ok <- if(state.sync, do: :file.datasync(file), else: :ok) do
            :ok
          end
        after
          :file.close(file)
        end
      end

    with :ok <- result_ok(result, path),
         :ok <- rename(temp, path) do
      {:ok, nil}
    else
      error ->
        File.rm(temp)
        error
    end
  end

  defp result_ok(:ok, _path), do: :ok
  defp result_ok({:error, %{} = error}, _path), do: {:error, error}
  defp result_ok({:error, reason}, path), do: {:error, failed(Path.basename(path), reason)}

  defp rename(temp, path) do
    case :file.rename(temp, path) do
      :ok -> :ok
      {:error, reason} -> {:error, failed(Path.basename(path), reason)}
    end
  end

  defp delete(path) do
    case File.rm(path) do
      :ok -> {:ok, nil}
      {:error, :enoent} -> {:ok, nil}
      {:error, reason} -> {:error, failed(Path.basename(path), reason)}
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
