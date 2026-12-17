defmodule Experiments.HarnessTest do
  use ExUnit.Case, async: true

  alias Experiments.{Exercises, Scenario, Variant}
  alias Experiments.Harness.{Answer, Grade, Judge, Prompt}

  setup_all do
    {:ok, modules: Scenario.modules()}
  end

  test "the system prompt includes the required reading only when asked" do
    refute Prompt.system() =~ "Required reading"
    assert Prompt.system(reading: true) =~ "# Required reading"
    assert Prompt.system(reading: true) =~ "the host's error handler instead"
  end

  test "an answer's files are read with their code block tags" do
    text = """
    Here is the change.

    ### tasks.src

    ```ruby
    let x = 1
    ```

    **limits.src**
    ```
    let y = 2
    ```

    ## pool

    ```
    let p = 3
    ```

    Some notes, then a stray block:

    ```
    z
    ```
    """

    assert Answer.parse(text) == %{
             files: [
               %{module: "tasks", source: "let x = 1\n", fence: "ruby"},
               %{module: "limits", source: "let y = 2\n", fence: ""},
               %{module: "pool", source: "let p = 3\n", fence: ""}
             ],
             stray_blocks: 1
           }
  end

  test "the first message shows every module and the exercise", %{modules: modules} do
    v = Variant.fetch!("do_end/methods")
    message = Prompt.first(Scenario.render(modules, v), Exercises.fetch!(:tag_counts))

    for m <- ["app", "digest", "gateway", "tasks"], do: assert(message =~ "### #{m}.src\n\n```\n")
    assert message =~ "Add a handler `tag_counts`"
    assert message =~ "Leave out files you don't change."
    refute message =~ "braces"
  end

  defp answer_with_handler(modules, variant, handler) do
    {_, tasks} = modules |> Scenario.render(variant) |> List.keyfind("tasks", 0)
    closing = if variant.style == :braces, do: "}\n", else: "end\n"
    tasks = String.replace_suffix(tasks, closing, handler <> closing)
    "### tasks.src\n\n```\n#{tasks}```\n"
  end

  test "a correct answer passes the mechanical grade", %{modules: modules} do
    v = Variant.fetch!("braces/functions")

    handler = """

      // Returns how many open tasks have each tag.
      on tag_counts() {
        let counts = {}
        for task in Map.values(tasks) {
          if !task["done"] {
            for tag in task["tags"] {
              counts[tag] = Map.get(counts, tag, 0) + 1
            }
          }
        }
        return counts
      }
    """

    grade =
      Grade.run(
        answer_with_handler(modules, v, handler),
        Exercises.fetch!(:tag_counts),
        v,
        modules
      )

    assert grade.problems == []
    assert Map.keys(grade.forms.let) == ["let"]
  end

  test "problems name the file and line, and missing definitions", %{modules: modules} do
    v = Variant.fetch!("braces/functions")

    handler = """

      on tag_count() {
        let counts = {}
        for task in tasks.values() {
          counts[task] = 1
        }
        counts
      }
    """

    grade =
      Grade.run(
        answer_with_handler(modules, v, handler),
        Exercises.fetch!(:tag_counts),
        v,
        modules
      )

    assert [implicit, method, missing] = grade.problems
    assert implicit =~ ~r/^tasks\.src:\d+: handler tag_count ends in a value it doesn't return/
    assert method =~ ~r/^tasks\.src:\d+: this variant has no methods: \.values/
    assert missing == "tasks.src: TaskList has no handler tag_counts"
  end

  test "an answer without files is a format problem", %{modules: modules} do
    v = Variant.fetch!("braces/functions")
    grade = Grade.run("I would add a handler.", Exercises.fetch!(:tag_counts), v, modules)
    assert [no_files, _missing] = grade.problems
    assert no_files =~ "no files found"
  end

  test "the judge's reference follows the variant" do
    braces = Judge.reference(Variant.fetch!("braces/methods"))
    curly = Judge.reference(Variant.fetch!("do_end/functions/curly"))
    shorthand = Judge.reference(Variant.fetch!("do_end/methods/shorthand"))

    assert braces =~ "returns nil"
    assert braces =~ "`xs.push(4)`"
    assert curly =~ "last expression"
    assert curly =~ "{:name, a, b}"
    assert shorthand =~ ":name(a, b), short for (:name, a, b)"
    assert Judge.reference(Variant.fetch!("do_end/methods/ivars")) =~ "written `@name`"
    assert Judge.reference(Variant.fetch!("braces/methods/self")) =~ "written `self.name`"
    assert Judge.reference(Variant.fetch!("braces/methods/this")) =~ "as `this.name`"
    refute Judge.reference(Variant.fetch!("braces/methods/this")) =~ "spawn` waits"
  end

  test "the judge sees criteria and spec_only criteria numbered" do
    e = Exercises.fetch!(:timeout_question)
    message = Judge.message(e, Variant.fetch!("braces/methods"), [{"app", "x\n"}], "An answer.")
    assert message =~ "1. The digest's call to the model times out"
    assert message =~ "# spec_only criteria"
    assert message =~ "\n# The answer\n\nAn answer.\n"
  end
end
