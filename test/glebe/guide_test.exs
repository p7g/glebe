defmodule Glebe.GuideTest do
  use ExUnit.Case, async: true

  test "the rules are the skill's body, without its front matter" do
    rules = Glebe.Guide.rules()
    assert rules =~ ~r/\A# Writing Glebe\n/
    refute rules =~ "description:"
    assert rules =~ "1. **An actor handles one message at a time.**"
    assert rules =~ "\n## How to lay out a program\n"
  end
end
