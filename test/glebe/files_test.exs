defmodule Glebe.FilesTest do
  use ExUnit.Case, async: true

  alias Glebe.{Code, Files, Runtime}

  @agent """
  import "glebe/files"

  actor Agent {
    on log(files, lines) {
      let log = Files.append_only(files)
      let offsets = []
      for line in lines {
        List.push(offsets, Files.append(log, "entries", line))
      }
      return (offsets, Files.size(log, "entries"), Files.read(log, "entries", 0, 100))
    }

    on rewrite(files) {
      let log = Files.append_only(files)
      try {
        Files.write(log, "entries", "gone")
      } catch err {
        return err["kind"]
      }
    }
  }
  """

  setup do
    dir = Path.join(System.tmp_dir!(), "glebe-files-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, rt} = Runtime.start_link()
    {:ok, files} = Files.start(rt, dir: dir)
    %{rt: rt, files: files, dir: dir}
  end

  defp call(c, ref \\ nil, msg), do: Runtime.call(c.rt, ref || c.files, msg)

  test "appends return offsets, and reads take an explicit count", c do
    assert {:ok, 0} = call(c, {:append, "log", "one\n"})
    assert {:ok, 4} = call(c, {:append, "log", "two\n"})
    assert {:ok, 8} = call(c, {:size, "log"})
    assert {:ok, {"one\ntwo\n", 8}} = call(c, {:read, "log", 0, 100})
    assert {:ok, {"one\nt", 5}} = call(c, {:read, "log", 0, 5})
    assert {:ok, {"", 8}} = call(c, {:read, "log", 8, 10})
    assert File.read!(Path.join(c.dir, "log")) == "one\ntwo\n"
  end

  test "a missing file is empty", c do
    assert {:ok, 0} = call(c, {:size, "none"})
    assert {:ok, {"", 0}} = call(c, {:read, "none", 0, 10})
    assert {:ok, nil} = call(c, {:delete, "none"})
  end

  test "a read stops before a character it would cut", c do
    assert {:ok, 0} = call(c, {:append, "t", "a日本"})
    assert {:ok, {"a日", 4}} = call(c, {:read, "t", 0, 5})
    assert {:ok, {"日", 4}} = call(c, {:read, "t", 1, 4})
    assert {:ok, {"本", 7}} = call(c, {:read, "t", 4, 5})
    assert {:error, %{"kind" => "bad_value"}} = call(c, {:read, "t", 2, 4})
    assert {:error, %{"kind" => "type"}} = call(c, {:read, "t", 0, 3})
  end

  test "bytes write and append any data, and read_bytes reads it back", c do
    raw = <<0, 255, 0xE6, 10>>
    assert {:ok, nil} = call(c, {:write, "b", %Glebe.Bytes{data: raw}})
    assert {:ok, 4} = call(c, {:append, "b", %Glebe.Bytes{data: <<1>>}})
    assert {:ok, {%Glebe.Bytes{data: ^raw}, 4}} = call(c, {:read_bytes, "b", 0, 4})
    assert {:ok, {%Glebe.Bytes{data: <<0xE6, 10, 1>>}, 5}} = call(c, {:read_bytes, "b", 2, 10})
    assert {:ok, {%Glebe.Bytes{data: ""}, 9}} = call(c, {:read_bytes, "b", 9, 10})
    assert {:ok, {%Glebe.Bytes{data: ""}, 0}} = call(c, {:read_bytes, "none", 0, 10})
    assert {:error, %{"kind" => "type"}} = call(c, {:read_bytes, "b", 0, 0})
    assert {:error, %{"kind" => "bad_value"}} = call(c, {:read, "b", 0, 4})

    assert {:ok, log} = call(c, {:append_only})
    assert {:ok, {%Glebe.Bytes{data: <<0>>}, 1}} = call(c, log, {:read_bytes, "b", 0, 1})
  end

  test "write replaces and delete removes", c do
    assert {:ok, _} = call(c, {:append, "f", "old"})
    assert {:ok, nil} = call(c, {:write, "f", "new"})
    assert {:ok, {"new", 3}} = call(c, {:read, "f", 0, 10})
    assert {:ok, nil} = call(c, {:delete, "f"})
    assert {:ok, 0} = call(c, {:size, "f"})
    assert File.ls!(c.dir) == []
  end

  test "names can't leave the directory", c do
    outside =
      Path.join(Path.dirname(c.dir), "glebe-outside-#{System.unique_integer([:positive])}")

    File.write!(outside, "secret")
    on_exit(fn -> File.rm(outside) end)
    File.ln_s!(outside, Path.join(c.dir, "link"))
    File.mkdir!(Path.join(c.dir, "sub"))
    File.write!(Path.join(c.dir, "plain"), "")
    File.ln_s!(Path.dirname(outside), Path.join(c.dir, "dirlink"))
    File.ln_s!(Path.dirname(outside), Path.join([c.dir, "sub", "up"]))

    for name <- [
          "..",
          ".",
          "../x",
          "/etc/passwd",
          "a//b",
          "a/",
          "/a",
          "a/../b",
          "a/./b",
          "sub/.hidden",
          ".git/config",
          "dirlink/" <> Path.basename(outside),
          "sub/up/" <> Path.basename(outside),
          "plain/x",
          "a\\b",
          "",
          ".hidden",
          "a\0b",
          "a\nb",
          "link",
          "sub",
          String.duplicate("x", 256)
        ] do
      assert {:error, %{"kind" => "file_failed"}} = call(c, {:read, name, 0, 10}), inspect(name)
      assert {:error, %{"kind" => "file_failed"}} = call(c, {:append, name, "x"}), inspect(name)
      assert {:error, %{"kind" => "file_failed"}} = call(c, {:size, name}), inspect(name)
    end

    assert File.read!(outside) == "secret"
    assert {:error, %{"kind" => "type"}} = call(c, {:read, :name, 0, 10})

    for dir <- ["dirlink", "sub/up", "plain", "link", "missing", ".", "..", "/"] do
      assert {:error, %{"kind" => "file_failed"}} = call(c, {:list, dir}), inspect(dir)
      assert {:error, %{"kind" => "file_failed"}} = call(c, {:subdir, dir}), inspect(dir)
    end

    # Writes never follow a link out either, and make nothing outside.
    assert {:error, %{"kind" => "file_failed"}} =
             call(c, {:write, "dirlink/new", "x"})

    refute File.exists?(Path.join(Path.dirname(outside), "new"))
  end

  test "the append-only facet refuses anything but appends and reads", c do
    assert {:ok, _} = call(c, {:append, "log", "kept"})
    assert {:ok, log} = call(c, {:append_only})

    assert {:ok, 4} = call(c, log, {:append, "log", "!"})
    assert {:ok, {"kept!", 5}} = call(c, log, {:read, "log", 0, 10})
    assert {:ok, 5} = call(c, log, {:size, "log"})

    assert {:error, %{"kind" => "no_handler"}} = call(c, log, {:write, "log", "gone"})
    assert {:error, %{"kind" => "no_handler"}} = call(c, log, {:delete, "log"})
    assert {:error, %{"kind" => "no_handler"}} = call(c, log, {:truncate, "log"})

    # An append-only reference can't make a full one.
    assert {:ok, again} = call(c, log, {:append_only})
    assert {:error, %{"kind" => "no_handler"}} = call(c, again, {:delete, "log"})
    assert {:ok, {"kept!", 5}} = call(c, {:read, "log", 0, 10})
  end

  test "a one-file reference reaches only its file, and keeps its mode", c do
    assert {:ok, _} = call(c, {:append, "other", "secret"})
    assert {:ok, log} = call(c, {:only, "log"})
    assert {:ok, 0} = call(c, log, {:append, "log", "a"})
    assert {:ok, nil} = call(c, log, {:write, "log", "ab"})
    assert {:ok, {"ab", 2}} = call(c, log, {:read, "log", 0, 10})

    for message <- [
          {:read, "other", 0, 10},
          {:size, "other"},
          {:delete, "other"},
          {:only, "other"}
        ] do
      assert {:error, %{"kind" => "file_failed", "message" => message}} = call(c, log, message)
      assert message =~ "reaches only the file"
    end

    # Narrowing composes either way round, and nothing widens it.
    assert {:ok, appends} = call(c, log, {:append_only})
    assert {:ok, same} = call(c, appends, {:only, "log"})
    assert {:ok, 2} = call(c, same, {:append, "log", "c"})
    assert {:error, %{"kind" => "no_handler"}} = call(c, same, {:write, "log", ""})
    assert {:error, %{"kind" => "file_failed"}} = call(c, same, {:append, "other", "x"})
    assert {:ok, also} = call(c, {:append_only})
    assert {:ok, one} = call(c, also, {:only, "log"})
    assert {:error, %{"kind" => "no_handler"}} = call(c, one, {:delete, "log"})
    assert {:ok, {"secret", 6}} = call(c, {:read, "other", 0, 10})
  end

  test "names are paths, and writes make the directories they pass through", c do
    assert {:ok, nil} = call(c, {:write, "docs/notes/plan.md", "plan"})
    assert {:ok, 0} = call(c, {:append, "docs/log", "a"})
    assert File.read!(Path.join([c.dir, "docs", "notes", "plan.md"])) == "plan"
    assert {:ok, {"plan", 4}} = call(c, {:read, "docs/notes/plan.md", 0, 10})
    assert {:ok, 4} = call(c, {:size, "docs/notes/plan.md"})
    assert {:ok, {"", 0}} = call(c, {:read, "missing/dir/file", 0, 10})
    assert {:ok, 0} = call(c, {:size, "missing/file"})
    assert {:ok, nil} = call(c, {:delete, "missing/file"})

    File.write!(Path.join([c.dir, "docs", ".hidden"]), "")
    File.ln_s!("/etc", Path.join([c.dir, "docs", "etc"]))
    assert {:ok, ["docs/"]} = call(c, {:list, ""})
    assert {:ok, ["log", "notes/"]} = call(c, {:list, "docs"})

    assert {:ok, nil} = call(c, {:delete, "docs/notes/plan.md"})
    refute File.exists?(Path.join([c.dir, "docs", "notes", "plan.md"]))
    assert {:ok, []} = call(c, {:list, "docs/notes"})
  end

  test "a subdirectory reference reaches only what is below it", c do
    assert {:ok, nil} = call(c, {:write, "secret", "s"})
    assert {:ok, nil} = call(c, {:write, "tasks/a/main.glebe", "a"})
    assert {:ok, nil} = call(c, {:write, "tasks/b/main.glebe", "b"})
    assert {:ok, tasks} = call(c, {:subdir, "tasks"})
    assert {:ok, a} = call(c, tasks, {:subdir, "a"})

    assert {:ok, {"a", 1}} = call(c, a, {:read, "main.glebe", 0, 10})
    assert {:ok, ["main.glebe"]} = call(c, a, {:list, ""})
    assert {:ok, nil} = call(c, a, {:write, "src/new.glebe", "n"})
    assert File.read!(Path.join([c.dir, "tasks", "a", "src", "new.glebe"])) == "n"

    # Nothing climbs out of it, by name or by narrowing.
    for name <- ["../b/main.glebe", "../../secret", "/secret"] do
      assert {:error, %{"kind" => "file_failed"}} = call(c, a, {:read, name, 0, 10})
      assert {:error, %{"kind" => "file_failed"}} = call(c, a, {:subdir, name})
    end

    # It keeps the mode it was made with, and narrows further.
    assert {:ok, log} = call(c, a, {:append_only})
    assert {:ok, src} = call(c, log, {:subdir, "src"})
    assert {:error, %{"kind" => "no_handler"}} = call(c, src, {:write, "new.glebe", "x"})
    assert {:ok, 1} = call(c, src, {:append, "new.glebe", "x"})
    assert {:ok, one} = call(c, a, {:only, "src/new.glebe"})
    assert {:ok, {"nx", 2}} = call(c, one, {:read, "src/new.glebe", 0, 10})
    assert {:error, %{"kind" => "file_failed"}} = call(c, one, {:read, "main.glebe", 0, 10})
    assert {:error, %{"kind" => "file_failed"}} = call(c, one, {:list, ""})
    assert {:error, %{"kind" => "file_failed"}} = call(c, one, {:subdir, "src"})

    # A directory swapped for a link afterwards is refused too.
    File.rm_rf!(Path.join([c.dir, "tasks", "b"]))
    File.ln_s!(c.dir, Path.join([c.dir, "tasks", "b"]))
    assert {:error, %{"kind" => "file_failed"}} = call(c, tasks, {:subdir, "b"})
    assert {:error, %{"kind" => "file_failed"}} = call(c, tasks, {:read, "b/secret", 0, 10})
    assert {:error, %{"kind" => "file_failed"}} = call(c, tasks, {:list, "b"})

    # So is a reference made before the swap.
    File.rm_rf!(Path.join([c.dir, "tasks", "a"]))
    File.ln_s!(c.dir, Path.join([c.dir, "tasks", "a"]))
    assert {:error, %{"kind" => "file_failed"}} = call(c, a, {:read, "secret", 0, 10})
    assert {:error, %{"kind" => "file_failed"}} = call(c, a, {:list, ""})
    assert {:error, %{"kind" => "file_failed"}} = call(c, a, {:write, "secret", "x"})
    assert File.read!(Path.join(c.dir, "secret")) == "s"
  end

  test "guest code uses the library module", c do
    {:ok, _} = Code.load(c.rt, %{"agent" => @agent})
    {:ok, agent, _} = Runtime.spawn_root(c.rt, "agent.Agent")

    assert {:ok, {[0, 2], 5, {"a\nbc\n", 5}}} =
             Runtime.call(c.rt, agent, {:log, c.files, ["a\n", "bc\n"]})

    assert {:ok, "no_handler"} = Runtime.call(c.rt, agent, {:rewrite, c.files})
  end

  test "start needs a directory", c do
    assert {:error, %{"kind" => "file_failed"}} =
             Files.start(c.rt, dir: Path.join(c.dir, "missing"))
  end
end
