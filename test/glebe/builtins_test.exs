defmodule Glebe.BuiltinsTest do
  use ExUnit.Case, async: true

  alias Glebe.Builtins

  # The arities of every built-in before they were derived from
  # signatures. A change here is a change to the language.
  @modules %{
    "List" => %{
      "push" => [2],
      "pop" => [1],
      "insert" => [3],
      "remove_at" => [2],
      "len" => [1],
      "is_empty" => [1],
      "first" => [1],
      "last" => [1],
      "contains" => [2],
      "index_of" => [2],
      "sort" => [1, 2],
      "reverse" => [1],
      "slice" => [3],
      "concat" => [2],
      "from" => [1],
      "join" => [2],
      "map" => [2],
      "filter" => [2],
      "find" => [2],
      "any" => [2],
      "all" => [2],
      "count" => [2],
      "reduce" => [3],
      "sum" => [1],
      "enumerate" => [1]
    },
    "Map" => %{
      "get" => [2, 3],
      "has" => [2],
      "delete" => [2],
      "keys" => [1],
      "values" => [1],
      "items" => [1],
      "len" => [1],
      "is_empty" => [1],
      "merge" => [2],
      "from_items" => [1]
    },
    "String" => %{
      "len" => [1],
      "byte_len" => [1],
      "is_empty" => [1],
      "upper" => [1],
      "lower" => [1],
      "trim" => [1],
      "split" => [2],
      "contains" => [2],
      "starts_with" => [2],
      "ends_with" => [2],
      "replace" => [3],
      "slice" => [3],
      "repeat" => [2],
      "codes" => [1],
      "from_codes" => [1]
    },
    "Int" => %{
      "div" => [2],
      "and" => [2],
      "or" => [2],
      "xor" => [2],
      "shl" => [2],
      "shr" => [2]
    },
    "Bytes" => %{
      "len" => [1],
      "at" => [2],
      "slice" => [3],
      "from" => [1],
      "to_string" => [1],
      "to_list" => [1],
      "concat" => [1],
      "index_of" => [2, 3],
      "xor" => [2],
      "uint" => [3],
      "from_uint" => [2],
      "is_utf8" => [1],
      "to_hex" => [1],
      "from_hex" => [1],
      "to_base64" => [1],
      "from_base64" => [1],
      "to_base64url" => [1],
      "from_base64url" => [1],
      "hash" => [2],
      "hmac" => [3],
      "verify" => [4],
      "hmac_verify" => [4]
    },
    "URL" => %{
      "encode" => [1],
      "decode" => [1],
      "encode_form" => [1],
      "decode_form" => [1]
    },
    "Tuple" => %{"len" => [1]},
    "JSON" => %{"encode" => [1], "decode" => [1]}
  }

  @functions %{
    "spawn" => [1, 2],
    "spawn_at" => [2, 3],
    "call" => [2, 3],
    "send" => [3],
    "monitor" => [2],
    "revocable" => [1],
    "narrow" => [2],
    "describe" => [1],
    "docs" => [1],
    "bindings" => [0],
    "eval" => [2],
    "exit" => [0],
    "copy" => [1],
    "type" => [1],
    "inspect" => [1],
    "string" => [1],
    "int" => [1],
    "float" => [1],
    "min" => [2],
    "max" => [2]
  }

  test "the arities derived from the signatures are the declared ones" do
    for {module, functions} <- @modules, {name, arities} <- functions do
      assert Builtins.function(module, name) == arities, "#{module}.#{name}"
    end

    for {name, arities} <- @functions do
      assert Builtins.function(name) == arities, name
    end

    expected =
      Enum.sort(
        for(
          {module, functions} <- @modules,
          {name, arities} <- functions,
          a <- arities,
          do: {module, name, a}
        ) ++
          for({name, arities} <- @functions, a <- arities, do: {nil, name, a})
      )

    assert Builtins.all() == expected
  end

  test "every module and function has a doc" do
    for module <- [nil | Map.keys(@modules)] do
      {_path, doc, functions} = Builtins.declarations(module)
      assert String.trim(doc) != "", inspect(module)

      for {name, _params, _arities, doc} <- functions do
        assert String.trim(doc) != "", "#{module}.#{name}"
      end
    end
  end

  test "docs renders a path's declarations as Glebe-shaped text" do
    source = Builtins.docs("glebe/map")
    assert source =~ ~r/\A\/\/ The built-in module Map\. /
    assert source =~ "\n// A map holds values under keys"

    assert source =~
             "\n/// Returns the value for `key` in `map`, or `default` when there is\n" <>
               "/// none. `default` is nil when left out. Raises `bad_key` for a key\n" <>
               "/// that can change.\nfn get(map, key, default?)\n"

    for line <- String.split(source, "\n", trim: true) do
      assert String.starts_with?(line, "//") or line =~ ~r/\Afn [a-z_]+\([a-z_?, ]*\)\z/, line
    end

    assert Builtins.docs("glebe") =~ "\nfn call(ref, msg, seconds?)\n"
    assert Builtins.docs("glebe/Map") == nil
    assert Builtins.docs("glebe/builtins/map") == nil
  end

  test "every group of built-ins declares a path of its own" do
    paths = for module <- [nil | Map.keys(@modules)], do: elem(Builtins.declarations(module), 0)
    assert Enum.sort(paths) == Builtins.paths()
    assert "glebe" in paths and "glebe/bytes" in paths
  end
end
