defmodule Glebe.JSONTest do
  use ExUnit.Case, async: true

  alias Glebe.TestRun

  defp run(body, args \\ []) do
    params = Enum.map_join(Enum.with_index(args), ", ", fn {_, i} -> "a#{i}" end)
    TestRun.call("fn main(#{params}) {\n#{body}\n}", "main", args)
  end

  test "encodes values and keeps a map's key order" do
    assert {:ok, ~s|{"z":1,"a":[true,false,null,2.5,"q\\"\\n"],"m":{}}|} =
             run(~S|return JSON.encode({"z": 1, "a": [true, false, nil, 2.5, "q\"\n"], "m": {}})|)
  end

  test "decodes text and keeps an object's member order" do
    assert {:ok, ["z", "a"]} = run(~S|return Map.keys(JSON.decode(a0))|, [~s|{"z": 1, "a": 2}|])

    assert {:ok, ~s|{"z":1,"a":[1,2]}|} =
             run(~S|return JSON.encode(JSON.decode(a0))|, [~s| {"z":1, "a":[1, 2]}\n|])

    assert {:ok, "é ☃"} = run(~S|return JSON.decode(a0)|, [~s|"\\u00e9 \\u2603"|])
  end

  test "String.byte_len counts bytes where String.len counts characters" do
    assert {:ok, {3, 6}} = run(~S|return (String.len(a0), String.byte_len(a0))|, ["é☃a"])
  end

  test "refuses values JSON can't hold" do
    for {value, what} <- [{"(1, 2)", "(1, 2)"}, {"{1: 2}", "a map key 1"}, {":sym", ":sym"}] do
      assert {:error, %{"kind" => "type", "message" => message}} =
               run("return JSON.encode(#{value})")

      assert message =~ what
    end

    assert {:error, %{"kind" => "type", "message" => message}} =
             run("let xs = []\nList.push(xs, xs)\nreturn JSON.encode(xs)")

    assert message =~ "contains itself"
  end

  test "refuses text that isn't one JSON value" do
    for text <- ["", "{", "[1,]", "1 2", ~s|"\\x"|, "nul", "1e400"] do
      assert {:error, %{"kind" => "json"}} = run("return JSON.decode(a0)", [text]), text
    end

    assert {:error, %{"kind" => "type"}} = run("return JSON.decode(1)")

    assert {:error, %{"message" => "a number in the text is too large"}} =
             run("return JSON.decode(a0)", ["-1e400"])

    assert {:error, %{"message" => "the text has a string escape that isn't valid"}} =
             run("return JSON.decode(a0)", [~S|"\uZZZZ"|])
  end

  test "an integer past the limit has no Glebe equivalent" do
    assert {:error, %{"kind" => "bad_value"}} =
             run("return JSON.decode(a0)", [String.duplicate("9", 400)])
  end

  test "both charge for the size of the text" do
    source = "fn main(t) {\nreturn JSON.encode(JSON.decode(t))\n}"
    text = fn n -> JSON.encode!(List.duplicate("abcdefgh", n)) end

    {:ok, _, small} = TestRun.fuel(source, "main", [text.(100)])
    {:ok, _, large} = TestRun.fuel(source, "main", [text.(10_000)])

    # 10,000 strings of 11 bytes each, read once and written once.
    assert large - small > 99 * 110 * 2
  end
end
