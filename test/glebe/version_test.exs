defmodule Glebe.VersionTest do
  use ExUnit.Case, async: true

  alias Glebe.Check

  defp hashes(sources) do
    {:ok, modules} = Check.run(sources)
    Map.new(modules, fn {path, m} -> {path, m.hash} end)
  end

  @source """
  // Adds one.
  fn inc(x) {
    return x + 1
  }
  """

  test "a hash is 32 bytes" do
    assert byte_size(hashes(%{"a" => @source})["a"]) == 32
  end

  test "comments, blank lines and spacing don't change the hash" do
    reformatted = "\n\n// Something else.\nfn inc(x) { return x+1 }\n"
    assert hashes(%{"a" => @source}) == hashes(%{"a" => reformatted})
  end

  test "the same string in triple quotes keeps the hash" do
    assert hashes(%{"a" => ~S|let S = "say \"hi\"\n"|}) ==
             hashes(%{"a" => ~s|let S = """say "hi"\n"""|})
  end

  test "any change to code changes the hash" do
    refute hashes(%{"a" => @source})["a"] ==
             hashes(%{"a" => String.replace(@source, "1", "2")})["a"]

    refute hashes(%{"a" => @source})["a"] ==
             hashes(%{"a" => String.replace(@source, "1", "1.0")})["a"]
  end

  test "a change to an imported module changes the importer's hash" do
    importer = ~s[import "a"\nfn f() { return A.inc(1) }]
    before = hashes(%{"a" => @source, "b" => importer})
    after_change = hashes(%{"a" => String.replace(@source, "1", "2"), "b" => importer})

    refute before["b"] == after_change["b"]
  end

  test "the hash doesn't depend on which other modules are loaded" do
    assert hashes(%{"a" => @source})["a"] == hashes(%{"a" => @source, "z" => "fn z() {}"})["a"]
  end
end
