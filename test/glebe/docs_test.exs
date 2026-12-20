defmodule Glebe.DocsTest do
  # Not async: the tests change the :native_actors setting, which every
  # load reads.
  use ExUnit.Case, async: false

  alias Glebe.{Code, Docs, Native, Registry, Runtime, TestRun}

  defmodule Greeter do
    @moduledoc """
    A native actor for these tests.
    """

    use Glebe.Native,
      path: "docs_test/greeter",
      doc: """
      Greets people. Everything here is for tests.
      """,
      handlers: [
        {"hello(name)", "Returns a greeting for `name`."},
        {"count(n?)",
         """
         Returns `n`, or 1 without it. A second line of doc, to show the
         lines stay together.
         """},
        {"_hidden()", "Isn't shown by describe."}
      ]

    @impl Native
    def init(_opts), do: {:ok, nil}

    @impl Native
    def handle_message({:hello, name}, _from, state), do: {:reply, "hello " <> name, state}
    def handle_message({:count}, _from, state), do: {:reply, 1, state}
    def handle_message({:count, n}, _from, state), do: {:reply, n, state}
  end

  @guest """
  import "glebe/registry"

  actor Reader {
    on docs_of(path) {
      return docs(path)
    }

    on describe_it(ref) {
      return describe(ref)
    }

    on docs_of_ref(ref) {
      return docs(describe(ref)["module"])
    }

    on load(registry, sources) {
      try {
        Registry.load(registry, sources)
      } catch err {
        return (err["kind"], err["issues"][0]["module"], err["issues"][0]["message"])
      }
    }
  }
  """

  setup do
    Application.put_env(:glebe, :native_actors, [Greeter])
    on_exit(fn -> Application.delete_env(:glebe, :native_actors) end)

    {:ok, rt} = Runtime.start_link()
    {:ok, _} = Code.load(rt, %{"reader" => @guest})
    {:ok, reader, _} = Runtime.spawn_root(rt, "reader.Reader")
    %{rt: rt, reader: reader}
  end

  test "a declaration renders in describe", c do
    {:ok, greeter} = Native.start(c.rt, Greeter)

    assert Runtime.call(c.rt, c.reader, {:describe_it, greeter}) ==
             {:ok,
              %{
                "name" => "Greeter",
                "module" => "docs_test/greeter",
                "doc" => "Greets people. Everything here is for tests.",
                "handlers" => [
                  %{
                    "name" => "hello",
                    "params" => ["name"],
                    "doc" => "Returns a greeting for `name`."
                  },
                  %{
                    "name" => "count",
                    "params" => ["n?"],
                    "doc" =>
                      "Returns `n`, or 1 without it. A second line of doc, to show the\n" <>
                        "lines stay together."
                  }
                ]
              }}
  end

  test "a declaration renders in docs, and describe gives the path to read", c do
    {:ok, greeter} = Native.start(c.rt, Greeter)
    assert {:ok, text} = Runtime.call(c.rt, c.reader, {:docs_of_ref, greeter})
    assert {:ok, ^text} = Runtime.call(c.rt, c.reader, {:docs_of, "docs_test/greeter"})

    assert String.starts_with?(
             text,
             ~s|// docs("docs_test/greeter"): the native actor Greeter.\n|
           )

    assert text =~ "// Greets people. Everything here is for tests.\nactor Greeter {\n"
    assert text =~ "  /// Returns a greeting for `name`.\n  on hello(name)\n"

    assert text =~
             "  /// Returns `n`, or 1 without it. A second line of doc, to show the\n" <>
               "  /// lines stay together.\n  on count(n?)\n}\n"

    assert text =~ "A parameter that ends in `?` may be\n// left out."
    refute text =~ "_hidden"
  end

  test "a declaration renders in the module's Elixir docs" do
    # A module compiled from a test file has no docs chunk, so read a
    # native actor of Glebe's own.
    {:docs_v1, _, _, _, %{"en" => doc}, _, _} = Elixir.Code.fetch_docs(Glebe.Store)
    assert doc =~ "A native actor that keeps values by key"
    assert doc =~ ~s|## Messages\n\nGuest code reads what follows with `docs("glebe/store")`.|
    assert doc =~ "\nKeeps values by string key"
    assert doc =~ "  * `(:get, key)` - Returns the value under `key`; see `Store.get`.\n"
    assert doc =~ "  * `(:keys, prefix?)` - Returns the keys"
  end

  test "docs go by kind, so no actor need be running" do
    text = Docs.docs("docs_test/greeter")
    assert text =~ "actor Greeter {"

    Application.delete_env(:glebe, :native_actors)
    assert Docs.docs("docs_test/greeter") == nil
  end

  test "a path holds every kind of code documented at it", c do
    assert {:ok, http} = Runtime.call(c.rt, c.reader, {:docs_of, "glebe/http"})
    assert http =~ "the library module and the native actor HTTP."
    assert http =~ ~r/\n\/\/\/ .*\nfn request\(http, req\)\n/
    assert http =~ "\nactor HTTP {\n"
    assert http =~ "  on request(req)\n"

    assert {:ok, sockets} = Runtime.call(c.rt, c.reader, {:docs_of, "glebe/socket"})
    assert sockets =~ "the native actors Socket and Connection"
    assert sockets =~ "\nactor Connection {\n"

    assert {:ok, bytes} = Runtime.call(c.rt, c.reader, {:docs_of, "glebe/bytes"})

    assert bytes ==
             Enum.join(
               [
                 "// docs(\"glebe/bytes\"): the built-in module Bytes.\n",
                 Glebe.Builtins.docs("glebe/bytes")
               ],
               "\n"
             )

    assert {:ok, globals} = Runtime.call(c.rt, c.reader, {:docs_of, "glebe"})
    assert globals =~ "\nfn docs(path)\n"

    # A library module's actors show their handlers, without helpers or
    # handlers whose names start with an underscore.
    websocket = Docs.docs("glebe/websocket")
    assert websocket =~ "\nactor Client {\n"
    assert websocket =~ "\n  on write(data)\n"
    refute websocket =~ "fn parse(buffer)"
    assert websocket =~ "\n// A WebSocket client"
  end

  test "docs(\"\") lists every documented path", c do
    assert {:ok, index} = Runtime.call(c.rt, c.reader, {:docs_of, ""})
    lines = index |> String.split("\n", trim: true) |> Enum.reject(&String.starts_with?(&1, "//"))
    paths = Enum.map(lines, &(&1 |> String.split(" - ") |> hd()))

    assert paths == Docs.paths()

    for path <- ["glebe", "glebe/bytes", "glebe/http", "glebe/websocket", "docs_test/greeter"],
        do: assert(path in paths, path)

    assert "docs_test/greeter - the native actor Greeter. Greets people." in lines

    assert "glebe/bytes - the built-in module Bytes. " <> _ =
             Enum.find(lines, &(&1 =~ "glebe/bytes -"))

    for path <- paths, do: assert(is_binary(Docs.docs(path)), path)
  end

  test "docs returns nil for an undocumented path and raises type for a non-string", c do
    assert {:ok, nil} = Runtime.call(c.rt, c.reader, {:docs_of, "nope"})
    assert {:ok, nil} = Runtime.call(c.rt, c.reader, {:docs_of, "glebe/builtins"})
    assert {:error, %{"kind" => "type"}} = Runtime.call(c.rt, c.reader, {:docs_of, 3})
  end

  test "docs charges per byte returned" do
    {:ok, _, none} = TestRun.fuel(~s|fn main() { return docs("nope") }|, "main")
    {:ok, text, some} = TestRun.fuel(~s|fn main() { return docs("glebe/http") }|, "main")
    assert some - none == Glebe.Cost.price("docs", byte_size(text))
  end

  describe "a source at a documented path" do
    test "is refused by Code.load, naming the path", c do
      for path <- ["docs_test/greeter", "glebe/http", "glebe/bytes", "glebe"] do
        assert {:error, [%{module: ^path, line: 1, message: message}]} =
                 Code.load(c.rt, %{path => "fn f() { return 1 }"})

        assert message =~ ~s("#{path}")
      end

      assert {:error, [%{message: message}]} =
               Code.load(c.rt, %{"docs_test/greeter" => "fn f() { return 1 }"})

      assert message ==
               ~s(the path "docs_test/greeter" is declared by native code, so no module can take it)
    end

    test "is refused by Registry.load with an eval issue", c do
      {:ok, registry} = Registry.start(c.rt)

      assert {:ok, {"eval", "docs_test/greeter", message}} =
               Runtime.call(
                 c.rt,
                 c.reader,
                 {:load, registry, %{"docs_test/greeter" => "fn f() { return 1 }"}}
               )

      assert message =~ "declared by native code"
    end

    test "is allowed once no native code declares it", c do
      Application.delete_env(:glebe, :native_actors)
      assert {:ok, _} = Code.load(c.rt, %{"docs_test/greeter" => "fn f() { return 1 }"})
    end
  end

  test "use Glebe.Native refuses a malformed declaration" do
    assert_raise ArgumentError, ~r/:path must be a module path/, fn ->
      Native.declare(Greeter, path: "Bad/Path", doc: "x", handlers: [])
    end

    assert_raise ArgumentError, ~r/:doc must be a string/, fn ->
      Native.declare(Greeter, path: "a/b", doc: " ", handlers: [])
    end

    assert_raise ArgumentError, ~r/isn't a signature/, fn ->
      Native.declare(Greeter, path: "a/b", doc: "x", handlers: [{"Hello()", "y"}])
    end

    assert_raise ArgumentError, ~r/declared twice/, fn ->
      Native.declare(Greeter, path: "a/b", doc: "x", handlers: [{"a()", "y"}, {"a(b)", "y"}])
    end
  end
end
