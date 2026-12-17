defmodule Experiments.Syntax.FormsTest do
  use ExUnit.Case, async: true

  alias Experiments.Syntax.Forms

  test "counts each form of a group and reports mixed groups" do
    source = """
    // a comment
    if a && b or c { x = {"k": 1, "j" => 2}; }
    let f = fn(x) => x
    # another comment
    """

    counts = Forms.count(source, :braces)

    assert counts.and == %{"&&" => 1}
    assert counts.or == %{"or" => 1}
    assert counts.comment == %{"//" => 1, "#" => 1}
    assert counts.map_entry == %{":" => 1, "=>" => 1}
    refute Map.has_key?(counts, :line_end)
    assert Enum.sort(Forms.mixed(counts)) == [:comment, :map_entry]
  end

  test "counts semicolons that end a line" do
    assert Forms.count("let x = 1;\nlet y = 2; let z = 3", :braces).line_end == %{";" => 1}
  end

  test "counts header and lambda forms in the do/end style" do
    source = """
    if a do
      xs.map(fn x -> x end)
    end
    while b
      ys.map(fn(y) -> y end)
    end
    """

    counts = Forms.count(source, :do_end)

    assert counts.header_end == %{"do" => 1, "newline" => 1}
    assert counts.lambda_params == %{"fn(x)" => 1, "fn x" => 1}
  end

  test "works on a source that doesn't parse" do
    assert Forms.count("xs |> map(fn(x) => x && y", :braces).and == %{"&&" => 1}
  end
end
