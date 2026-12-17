defmodule Experiments.CheckTest do
  use ExUnit.Case, async: true

  alias Experiments.{Check, Variant}

  # Returns the categories of the issues found in `source`, in order.
  defp categories(source, variant_id, opts \\ []) do
    opts = Keyword.put_new(opts, :context, :eval)
    %{issues: issues} = Check.run(source, Variant.fetch!(variant_id), opts)
    Enum.map(issues, & &1.category)
  end

  test "fields written this.x are declared with literals and set up by a handler" do
    v = Variant.fetch!("braces/methods/this")

    source = """
    actor A(x) {
      count = 0
      bad = len(x)
      let y = 1

      on inc(by) {
        count = by
        this.cont += by
        self.count = 1
        let r = spawn(A, 1)
        return this.count
      }
    }
    """

    assert Enum.map(Check.run(source, v).issues, & &1.category) == [
             :actor_body,
             :actor_body,
             :actor_body,
             :handler_scope,
             :unknown_state,
             :state_syntax,
             :spawn_args
           ]
  end

  test "there are twelve variants with distinct ids" do
    ids = Enum.map(Variant.all(), & &1.id)
    assert length(ids) == 12
    assert length(Enum.uniq(ids)) == 12
    assert "braces/methods/this" in ids
    assert "do_end/methods/ivars" in ids
    assert "braces/methods/self" in ids
    assert "do_end/functions/curly" in ids
  end

  test "methods and module functions each belong to their own variants" do
    assert categories("let xs = [1]\nxs.push(4)", "braces/methods") == []
    assert categories("let xs = [1]\nList.push(xs, 4)", "braces/functions") == []

    assert categories("let xs = [1]\nList.push(xs, 4)", "braces/methods") == [:unknown_module]
    assert categories("let xs = [1]\nxs.push(4)", "braces/functions") == [:method_call]
    assert categories("let xs = [1]\nlen(xs)", "braces/methods") == [:unknown_function]
    assert categories("let xs = [1]\nxs.append(4)", "braces/methods") == [:unknown_method]
    assert categories("let xs = [1]\nList.push(xs)", "braces/functions") == [:arity]
  end

  test "issues carry hints toward the variant's own form" do
    %{issues: [issue]} =
      Check.run("let xs = [1]\nxs.push(4)", Variant.fetch!("braces/functions"), context: :eval)

    assert issue.message =~ "List.push(x, ...)"
    assert issue.line == 2
  end

  test "the message shorthand is an issue only where the variant lacks it" do
    source = "let c = 1\ncall(c, :inc(5))"
    assert categories(source, "braces/methods") == [:message_shorthand]
    assert categories(source, "braces/methods/shorthand") == []
    assert categories("let c = 1\ncall(c, (:inc, 5))", "braces/methods") == []
  end

  test "the hint for a bare symbol message uses the variant's form" do
    hint = fn id ->
      %{issues: [issue]} =
        Check.run("let c = 1\nsend(c, :flush, nil)", Variant.fetch!(id), context: :eval)

      issue.message
    end

    assert hint.("braces/methods") =~ "(:flush,)"
    assert hint.("braces/methods/shorthand") =~ ":flush()"
    assert hint.("do_end/functions/curly") =~ "{:flush}"
  end

  test "a message must be a tuple starting with a symbol" do
    assert categories("let c = 1\ncall(c, :get)", "braces/methods") == [:bare_symbol_message]
    assert categories("let c = 1\nsend(c, \"get\", nil)", "braces/methods") == [:message_form]
    assert categories("let c = 1\ncall(c, (1, 2))", "braces/methods") == [:message_form]
  end

  test "the braces style reports bodies that don't return their value" do
    implicit = """
    actor Counter() {
      let count = 0
      on get() {
        count
      }
    }
    """

    missing = """
    fn sign(x) {
      if x > 0 {
        return 1
      }
    }
    """

    assert categories(implicit, "braces/methods") == [:implicit_return]
    assert categories(missing, "braces/methods") == [:missing_return]
  end

  test "the do/end style returns a body's last expression" do
    source = """
    actor Counter()
      let count = 0
      on get()
        count
      end
    end
    """

    assert categories(source, "do_end/methods") == []
  end

  test "tuple and map literals follow the variant" do
    assert categories("let t = {:ok, 1}", "do_end/functions/curly") == []
    assert categories(~s(let m = %{"a" => 1}), "do_end/functions/curly") == []
    assert categories(~s(let m = {"a": 1}), "do_end/functions/curly") == [:map_literal]
    assert categories("let t = (1, 2)", "do_end/functions/curly") == [:tuple_literal]

    assert categories(~s(let m = {"a": 1}), "do_end/functions") == []
    assert categories("let t = {1, 2}", "do_end/functions") == [:tuple_literal]
    assert categories(~s(let m = %{"a" => 1}), "do_end/functions") == [:map_literal]
  end

  test "names must be defined, and assignment without let is counted" do
    %{issues: issues, forms: forms} =
      Check.run("total = 0\ntotal += 1\nlet x = y", Variant.fetch!("braces/methods"),
        context: :eval
      )

    assert Enum.map(issues, & &1.category) == [:unknown_name]
    assert forms.let == %{"bare assignment" => 1, "let" => 1}
  end

  test "an actor's body runs at spawn, in order, and can't return" do
    source = """
    actor Pool(size) {
      if size < 1 {
        raise {"kind": "invalid_input", "message": "empty pool"}
      }
      let workers = []
      for i in 0..size {
        List.push(workers, spawn_one(i))
      }

      fn spawn_one(i) {
        return (i, next)
      }

      let next = 0
      log(next)
    }
    """

    assert categories(source, "braces/functions") == [:unknown_function]

    assert categories(String.replace(source, "log(next)", "return next"), "braces/functions") ==
             [:actor_body]

    # A statement can't use state declared after it.
    early = String.replace(source, "let workers = []", "let workers = [next]")
    assert categories(early, "braces/functions") == [:unknown_name, :unknown_function]
  end

  test "string interpolation is reported" do
    assert categories(~S(let s = "count: #{n}"), "braces/methods") == [:string_interpolation]
  end

  test "a module holds only imports and definitions, and imports bind an alias" do
    modules = %{"tasks/task_list" => %{"new" => [0]}}

    source = """
    import "tasks/task_list"
    fn make() {
      return TaskList.new()
    }
    make()
    """

    assert categories(source, "braces/methods", context: :module, modules: modules) ==
             [:top_level_statement]

    assert categories("import \"nope\"", "braces/methods", context: :module) == [:unknown_import]
  end

  test "names in scope and actor-local names resolve" do
    source = """
    actor Cache(store) {
      let hits = 0
      fn bump() {
        hits += 1
      }
      on get(key) {
        bump()
        return call(store, (:get, key))
      }
    }
    let c = spawn(Cache, store)
    """

    assert categories(source, "braces/methods", names: ["store"]) == []
  end

  test "a syntax error is one issue, and forms are still counted" do
    %{issues: [issue], forms: forms} =
      Check.run("let x = a && b |> f()", Variant.fetch!("braces/methods"))

    assert issue.category == :syntax
    assert forms.and == %{"&&" => 1}
  end
end
