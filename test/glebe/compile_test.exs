defmodule Glebe.CompileTest do
  use ExUnit.Case, async: true

  alias Glebe.TestRun

  # Runs `body` as the body of `fn main()` and returns its result.
  defp run(body, extra) do
    TestRun.call("fn main() {\n" <> body <> "\n}\n" <> extra, "main")
  end

  defp value(body, extra \\ "") do
    {:ok, value} = run(body, extra)
    value
  end

  defp error(body, extra \\ "") do
    {:error, error} = run(body, extra)
    {error["kind"], error["message"]}
  end

  defp outcome({:ok, value}), do: {:ok, value}
  defp outcome({:error, error}), do: {error["kind"], error["message"]}

  describe "expressions" do
    test "literals and operators" do
      assert value("return 1 + 2 * 3") == 7
      assert value(~s|return "a" + "b"|) == "ab"
      assert value("return 7 / 2") == 3.5
      assert value("return (1, :ok)") == {1, :ok}
      assert value("return [1, [2]]") == [1, [2]]
      assert value(~s|return {"a": 1}|) == %{"a" => 1}
      assert value("return 1 < 2 && 2 < 3") == true
      assert value("return !0") == true
    end

    test "&& and || return the operand that decided" do
      assert value(~s/return nil || "untitled"/) == "untitled"
      assert value(~s/return 0 && f()/, "fn f() { return 1 / 0 }") == 0
    end

    test "a function without return returns nil" do
      assert value("let x = 1") == nil
    end

    test "indexing, with negative indexes from the end" do
      assert value("let xs = [1, 2, 3]\nreturn xs[-1]") == 3
      assert value(~s|let m = {"a": 1}\nreturn m["a"]|) == 1
      assert value("return (1, 2)[1]") == 2
    end

    test "names of constants and functions" do
      extra = """
      let N = 5 * 60
      fn double(x) { return x * 2 }
      """

      assert value("return double(N)", extra) == 600
      assert value("let f = double\nreturn f(3)", extra) == 6
    end

    test "a tuple constant copied into a list gives each reader its own list" do
      extra = "let XS = (1,)"

      assert value("let a = List.from(XS)\nList.push(a, 2)\nreturn (XS, a)", extra) ==
               {{1}, [1, 2]}
    end

    test "recursion" do
      extra = "fn fib(n) { if n < 2 { return n }\nreturn fib(n - 1) + fib(n - 2) }"
      assert value("return fib(15)", extra) == 610
    end
  end

  describe "statements" do
    test "let, assignment and compound assignment" do
      assert value("let x = 1\nx += 2\nx *= 10\nreturn x") == 30
    end

    test "unpacking a tuple or list" do
      assert value("let a, b = (1, 2)\nreturn b - a") == 1
      assert value("let a, b = [1, 2]\nreturn a + b") == 3
      assert {"type", "can't unpack 3 values into 2 names"} = error("let a, b = (1, 2, 3)")
    end

    test "assigning into lists and maps" do
      assert value("let xs = [1, 2]\nxs[0] = 5\nxs[-1] += 1\nreturn xs") == [5, 3]
      assert value(~s|let m = {}\nm["a"] = 1\nm["a"] += 1\nreturn m|) == %{"a" => 2}
    end

    test "a list is shared, not copied, when assigned" do
      assert value("let a = [1]\nlet b = a\nList.push(b, 2)\nreturn a") == [1, 2]
    end

    test "if, else if and else" do
      grade = """
      fn grade(score) {
        if score > 90 { return "A" } else if score > 80 { return "B" } else { return "C" }
      }
      """

      assert value("return [grade(95), grade(85), grade(10)]", grade) == ["A", "B", "C"]
    end

    test "while with break and continue" do
      body = """
      let i = 0
      let seen = []
      while true {
        i += 1
        if i > 6 { break }
        if i % 2 == 0 { continue }
        List.push(seen, i)
      }
      return seen
      """

      assert value(body) == [1, 3, 5]
    end

    test "for over lists, ranges, map keys and tuples" do
      assert value("let s = 0\nfor x in [1, 2, 3] { s += x }\nreturn s") == 6
      assert value("let s = 0\nfor i in 0..4 { s += i }\nreturn s") == 6
      assert value("let s = 0\nfor i in 1..=4 { s += i }\nreturn s") == 10

      assert value(~s|let ks = []\nfor k in {"b": 1, "a": 2} { List.push(ks, k) }\nreturn ks|) ==
               ["b", "a"]

      assert value("let s = 0\nfor x in (1, 2) { s += x }\nreturn s") == 3
    end

    test "for unpacks each element" do
      body =
        ~s|let s = ""\nfor k, v in Map.items({"a": 1, "b": 2}) { s += k + string(v) }\nreturn s|

      assert value(body) == "a1b2"
    end

    test "for loops over a list as it was when the loop started" do
      assert value("let xs = [1, 2]\nfor x in xs { List.push(xs, x) }\nreturn xs") == [1, 2, 1, 2]
    end

    test "return from inside nested loops" do
      body = "for i in 0..10 { for j in 0..10 { if i * j == 12 { return (i, j) } } }"
      assert value(body) == {2, 6}
    end

    test "for over a number raises type" do
      assert {"type", "for takes a list, map, tuple, range or bytes, not a number"} =
               error("for x in 5 { }")
    end
  end

  describe "lambdas" do
    test "a lambda reads and assigns the locals it captures" do
      body = """
      let n = 0
      let inc = fn() { n += 1 }
      inc()
      inc()
      return n
      """

      assert value(body) == 2
    end

    test "a returned closure keeps its own state" do
      extra = """
      fn counter() {
        let n = 0
        return fn() { n += 1
        return n }
      }
      """

      assert value("let a = counter()\nlet b = counter()\na()\na()\nreturn (a(), b())", extra) ==
               {3, 1}
    end

    test "each loop iteration declares a new variable" do
      body = """
      let fs = []
      for i in 0..3 { List.push(fs, fn() => i) }
      return List.map(fs, fn(f) => f())
      """

      assert value(body) == [0, 1, 2]
    end

    test "nested lambdas capture through each other" do
      body = """
      let x = 1
      let f = fn(a) { return fn(b) => a + b + x }
      x = 10
      return f(2)(3)
      """

      assert value(body) == 15
    end

    test "built-ins as values" do
      assert value(~s|let f = String.upper\nreturn f("a")|) == "A"

      assert {"type", "the function takes 1 arguments, not 2"} =
               error(~s|let f = String.upper\nreturn f("a", "b")|)
    end

    test "calling something that isn't a function raises type" do
      assert {"type", "a number can't be called"} = error("let f = 1\nreturn f()")

      assert {"type", "the function takes 1 arguments, not 0"} =
               error("let f = fn(x) => x\nreturn f()")
    end
  end

  describe "errors" do
    test "operators and indexing raise their kinds" do
      assert {"arithmetic", "division by zero"} = error("return 1 / 0")
      assert {"missing_key", ~s|the map has no key "b"|} = error(~s|return {"a": 1}["b"]|)
      assert {"index", _} = error("return [1][3]")
      assert {"type", "a tuple can't change"} = error("let t = (1, 2)\nt[0] = 3")
    end

    test "raise takes a map with a kind" do
      assert error(~s|raise {"kind": "invalid", "message": "empty"}|) == {"invalid", "empty"}
      assert {"type", _} = error(~s|raise "oops"|)
      assert {"type", _} = error(~s|raise {"message": "no kind"}|)
    end

    test "catch receives built-in errors as maps" do
      body = """
      try { let x = 1 / 0 } catch err { return err }
      """

      assert value(body) == %{"kind" => "arithmetic", "message" => "division by zero"}
    end

    test "catch receives raised maps as they were" do
      body = """
      try { raise {"kind": "k", "extra": [1]} } catch err { return err["extra"] }
      """

      assert value(body) == [1]
    end

    test "a catch can raise again" do
      assert error(~s|try { 1 / 0 } catch err { raise err }|) ==
               {"arithmetic", "division by zero"}
    end

    test "assignments made in a try before it raised are kept" do
      body = """
      let n = 0
      try { n = 1
      n = 1 / 0 } catch err { }
      return n
      """

      assert value(body) == 1
    end

    test "finally runs after success, after catch and before an error leaves" do
      body = """
      let log = []
      try { List.push(log, "body") } finally { List.push(log, "finally") }
      try { 1 / 0 } catch e { List.push(log, "catch") } finally { List.push(log, "finally") }
      return log
      """

      assert value(body) == ["body", "finally", "catch", "finally"]

      extra = "fn f(log) { try { raise {\"kind\": \"k\"} } finally { List.push(log, 1) } }"
      body = "let log = []\ntry { f(log) } catch e { List.push(log, e[\"kind\"]) }\nreturn log"
      assert value(body, extra) == [1, "k"]
    end

    test "finally runs when the try returns, and keeps the return" do
      extra = """
      fn f(log) {
        try { return 1 } finally { List.push(log, "finally") }
        return 2
      }
      """

      assert value("let log = []\nreturn (f(log), log)", extra) == {1, ["finally"]}
    end

    test "break inside try leaves the loop after finally" do
      body = """
      let log = []
      for i in 0..5 {
        try { if i == 2 { break }
        List.push(log, i) } finally { List.push(log, "f") }
      }
      return log
      """

      assert value(body) == [0, "f", 1, "f", "f"]
    end
  end

  describe "fuel" do
    test "an endless loop runs out of fuel" do
      assert {:error, %{"kind" => "fuel"}} =
               TestRun.call("fn main() { while true { } }", "main", [], 10_000)
    end

    test "running out of fuel can't be caught" do
      source = """
      fn main() {
        try { while true { } } catch e { return "caught" } finally { return "finally" }
      }
      """

      assert {:error, %{"kind" => "fuel"}} = TestRun.call(source, "main", [], 10_000)
    end

    test "endless recursion runs out of fuel" do
      assert {:error, %{"kind" => "fuel"}} =
               TestRun.call("fn main() { return main() }", "main", [], 10_000)
    end

    test "fuel grows with the work done" do
      source = "fn main(n) { let s = 0\nfor i in 0..n { s += i }\nreturn s }"
      {:ok, _, small} = TestRun.fuel(source, "main", [10])
      {:ok, _, large} = TestRun.fuel(source, "main", [1000])
      assert large > 50 * small
    end
  end

  describe "locals" do
    test "a function can have more locals than a closure takes as arguments" do
      source = """
      fn sum(a, b, c, d, e, g, h, i, j, k) {
        let m = a + b
        let n = c + d
        let o = e + g
        let p = h + i
        let q = j + k
        for x in 0..3 {
          q += x
          m += q
        }
        return (m, n, o, p, q, a, k)
      }

      fn main() { return sum(1, 2, 3, 4, 5, 6, 7, 8, 9, 10) }
      """

      assert {:ok, {64, 7, 11, 15, 22, 1, 10}} = TestRun.call(source, "main")
    end

    test "a lambda with many parameters captures a local kept outside the arguments" do
      source = """
      fn main() {
        let a = 1
        let b = 2
        let c = 3
        let d = 4
        let e = 5
        let g = 6
        let h = 7
        let i = 8
        let total = 0
        let add = fn(p, q, r, s, t, u, v, w, x) { total += p + x + i }
        add(a, b, c, d, e, g, h, i, 10)
        add(20, 0, 0, 0, 0, 0, 0, 0, 30)
        return total
      }
      """

      assert {:ok, 77} = TestRun.call(source, "main")
    end

    test "assigning to a for loop's variable doesn't change what the loop visits" do
      assert value(
               "let seen = []\nfor i in 0..4 {\nList.push(seen, i)\ni = i + 10\n}\nreturn seen"
             ) ==
               [0, 1, 2, 3]

      assert value(
               "let seen = []\nfor x in [1, 2, 3] {\nList.push(seen, x)\nx = nil\n}\nreturn seen"
             ) ==
               [1, 2, 3]
    end

    test "a for loop over a range visits each integer once" do
      loop = fn range ->
        "let seen = []\nfor i in #{range} { List.push(seen, i) }\nreturn seen"
      end

      assert value(loop.("2..5")) == [2, 3, 4]
      assert value(loop.("2..=5")) == [2, 3, 4, 5]
      assert value(loop.("-2..1")) == [-2, -1, 0]
      assert value(loop.("5..5")) == []
      assert value(loop.("5..=5")) == [5]
      assert value(loop.("3..1")) == []
      assert error(loop.(~s|0.."a"|)) == {"type", "a range's ends must be integers"}

      # The range is worked out once, before the loop.
      assert value(
               "let n = 3\nlet seen = []\nfor i in 0..n {\nn = 10\nList.push(seen, i)\n}\nreturn seen"
             ) ==
               [0, 1, 2]

      # A range that isn't written in the loop itself.
      assert value("let r = 1..=3\nlet seen = []\nfor i in r { List.push(seen, i) }\nreturn seen") ==
               [1, 2, 3]
    end

    test "each pass of a for loop gives a lambda its own variable" do
      body = """
      let fns = []
      for i in 0..3 { List.push(fns, fn() { return i * 10 }) }
      let out = []
      for f in fns { List.push(out, f()) }
      return out
      """

      assert value(body) == [0, 10, 20]
    end

    test "break and continue in a for loop over a range" do
      body = """
      let seen = []
      for i in 0..10 {
        if i == 1 { continue }
        if i == 4 { break }
        for j in 0..i {
          if j == 1 { continue }
          List.push(seen, (i, j))
        }
      }
      return seen
      """

      assert value(body) == [{2, 0}, {3, 0}, {3, 2}]
    end

    test "an if without an else goes on to the statements after it" do
      body = """
      let out = []
      for i in 0..4 {
        if i == 1 { List.push(out, :one) } else if i == 2 { List.push(out, :two) }
        List.push(out, i)
        if i == 3 { List.push(out, :three) }
      }
      return out
      """

      assert value(body) == [0, :one, 1, :two, 2, 3, :three]
    end

    test "nested for loops keep their own places" do
      body = """
      let pairs = []
      for i in 0..3 {
        for j in [10, 20] {
          for k, v in [(i, j)] { List.push(pairs, k + v) }
        }
      }
      return pairs
      """

      assert value(body) == [10, 20, 11, 21, 12, 22]
    end

    test "a long loop doesn't grow the stack" do
      sources = [
        "fn main() { let i = 0\nwhile i < 2000000 { i += 1 }\nreturn i }",
        "fn main() { let s = 0\nfor i in 0..2000000 { if i % 2 == 0 { continue }\ns += 1 }\nreturn s }",
        "fn main() { let s = 0\nwhile true { s += 1\nif s == 2000000 { break } }\nreturn s }"
      ]

      for source <- sources do
        task =
          Task.async(fn ->
            # A frame left on the stack for each pass would need several
            # times this much.
            Process.flag(:max_heap_size, %{size: 1_000_000, kill: true, error_logger: false})
            TestRun.call(source, "main", [], 1_000_000_000)
          end)

        assert {:ok, n} = Task.await(task, 60_000)
        assert n in [1_000_000, 2_000_000]
      end
    end

    test "break, continue and return leave a try inside a loop through finally" do
      body = """
      let log = []
      for i in 0..10 {
        try {
          if i == 1 { continue }
          if i == 3 { break }
          List.push(log, i)
        } finally {
          List.push(log, -i)
        }
      }
      while true {
        try { return log } finally { List.push(log, 99) }
      }
      """

      assert value(body) == [0, 0, -1, 2, -2, -3, 99]
    end
  end

  describe "values that wait for another" do
    @note """
    fn note(log, x) {
      List.push(log, x)
      return x
    }

    fn pick(log, xs) {
      List.push(log, "pick")
      return xs
    }

    fn five(a, b, c, d, e) { return [a, b, c, d, e] }
    """

    test "operands, elements and arguments are worked out left to right" do
      body = """
      let log = []
      let a = note(log, 1) - note(log, 2)
      let b = [note(log, 3), note(log, 4), note(log, 5)]
      let c = five(note(log, 6), 7, note(log, 8), a, note(log, 9))
      let t = (note(log, 10), note(log, 11), note(log, 12), note(log, 13))
      let m = {note(log, "k"): note(log, 14)}
      return (a, b, c, t, m, log)
      """

      assert value(body, @note) ==
               {-1, [3, 4, 5], [6, 7, 8, -1, 9], {10, 11, 12, 13}, %{"k" => 14},
                [1, 2, 3, 4, 5, 6, 8, 9, 10, 11, 12, 13, "k", 14]}
    end

    test "three or more values mix locals, constants and worked-out values" do
      body = """
      let log = []
      let x = 1
      let y = 2
      let threes = [(x, note(log, 3), y), (note(log, 4), x, y), (x, y, note(log, 5)), (x, 7, y)]
      let both_ends = (note(log, 6), 0, note(log, 8))
      let four = [x, note(log, 9), 10, note(log, 11)]
      let six = [note(log, 12), x, note(log, 13), y, 14, note(log, 15)]
      let call = five(x, note(log, 16), y, 17, x)
      return (threes, both_ends, four, six, call, log)
      """

      assert value(body, @note) ==
               {[{1, 3, 2}, {4, 1, 2}, {1, 2, 5}, {1, 7, 2}], {6, 0, 8}, [1, 9, 10, 11],
                [12, 1, 13, 2, 14, 15], [1, 16, 2, 17, 1], [3, 4, 5, 6, 8, 9, 11, 12, 13, 15, 16]}
    end

    test "values that wait nest, whatever number of local arguments is free" do
      # A value that waits takes a local argument no local has, and the
      # head of `k` when none is left. Each count of other locals leaves
      # a different number free, down to none.
      expression = """
      (note(log, 1) - note(log, 2)) * (note(log, 3) + (note(log, 4) - note(log, 5))) +
        [note(log, 6), note(log, 7), note(log, 8)][note(log, 0)]
      """

      for others <- 0..9 do
        names = Enum.map(1..others//1, &"l#{&1}")
        lets = Enum.map_join(names, "\n", &"let #{&1} = 1")
        sum = Enum.join(["0" | names], " + ")

        body = """
        let log = []
        #{lets}
        let result = #{String.replace(expression, "\n", " ")}
        return (result, #{sum}, log)
        """

        assert value(body, @note) == {4, others, [1, 2, 3, 4, 5, 6, 7, 8, 0]}
      end
    end

    test "a waiting value survives loops, and a loop survives waiting values" do
      extra = """
      fn sum(n) {
        let total = 0
        let i = 0
        while i < n {
          total += i
          i += 1
        }
        return total
      }
      """

      body = """
      let total = 0
      for i in 0..4 {
        let j = 0
        while j < 2 {
          total = total + (sum(i) * (sum(j) + 1)) + [i, j, i + j][2]
          j += 1
        }
      }
      return total
      """

      sum = fn n -> div(n * (n - 1), 2) end

      expected =
        for i <- 0..3, j <- 0..1, reduce: 0, do: (acc -> acc + sum.(i) * (sum.(j) + 1) + i + j)

      assert value(body, extra) == expected
    end

    test "an error part way through an expression leaves the loop as it was" do
      body = """
      let total = 0
      for i in 0..3 {
        try {
          total = total + (i + 1) * (10 / (i - 1))
        } catch err {
          total += 100
        }
      }
      return total
      """

      assert value(body) == 120.0
    end

    test "an assignment with an operator reads a captured local after the assigned value" do
      body = """
      let x = 1
      let bump = fn() {
        x = 10
        return 5
      }
      x += bump()
      return x
      """

      assert value(body) == 15
    end

    test "an assignment with an operator reads a field after the assigned value" do
      source = """
      actor Counter {
        count = 1

        on run() {
          this.count += bump()
          return this.count
        }

        fn bump() {
          this.count = 10
          return 5
        }
      }
      """

      assert {:ok, 15, %{"count" => 15}} = TestRun.handle(source, "Counter", "run", [])
    end

    test "an assignment to an element works out the container, the key, then the value" do
      body = """
      let log = []
      let xs = [0, 0]
      pick(log, xs)[note(log, 1)] = note(log, 7)
      xs[note(log, 0)] += note(log, 3)
      xs[1] -= xs[0]
      return (xs, log)
      """

      assert value(body, @note) == {[3, 4], ["pick", 1, 7, 0, 3]}
    end

    test "a call of a function value works out its arguments before the function" do
      body = """
      let log = []
      let fs = [fn(a, b) { return a - b }]
      return (fs[note(log, 0)](note(log, 5), note(log, 2)), log)
      """

      assert value(body, @note) == {3, [5, 2, 0]}
    end

    test "a built-in with three arguments" do
      body = """
      let log = []
      let m = {"a": 1}
      let key = "b"
      return (
        Map.get(m, "a", 0),
        Map.get(m, key, [2][0]),
        Map.get(pick(log, m), "b" + "", note(log, 3)),
        Map.get(m, key, (4,)),
        log
      )
      """

      assert value(body, @note) == {1, 2, 3, {4}, ["pick", 3]}
      assert {"type", _} = error(~s|return Map.get(1, "a", 0)|)
    end

    test "&& and || in a condition, with operands that leave the quick path" do
      body = """
      let xs = [3, 2, 0, 5]
      let i = 0
      while i < List.len(xs) && xs[i] != 0 { i += 1 }
      let j = 0
      while !(j >= 10 || "ab" + "c" == "abc" && j == 4) { j += 1 }
      return (i, j)
      """

      assert value(body) == {2, 4}
    end
  end

  describe "operators on values other than small integers" do
    # A statement first tries a closure that only handles the cases with
    # no cost, and runs the general one when that gives up. These cases
    # make it give up part of the way through a loop.
    test "give the same results" do
      assert value(~s|let s = ""\nfor i in 0..3 { s += "ab" }\nreturn s|) == "ababab"

      assert value("let x = 1\nfor i in 0..70 { x = x * 2 }\nreturn x") ==
               1_180_591_620_717_411_303_424

      assert value("let x = 0\nfor i in 0..4 { x += 0.5 }\nreturn x") == 2.0
      assert value("let xs = [1, 2, 3]\nlet s = 0\nfor i in 1..4 { s += xs[-i] }\nreturn s") == 6

      assert value(
               ~s|let m = {"a": 1}\nlet n = 0\nfor k in ["a", "a"] { m[k] += 1\nn += m[k] }\nreturn n|
             ) == 5

      assert value("let xs = [1]\nfor i in 0..3 { xs[0] += (i,)[0] }\nreturn xs") == [4]

      body = """
      let m = {1: "one", "k": nil}
      let out = []
      for key in [1, 1.0, "k", "none", (1,)] {
        let a = Map.get(m, key)
        let b = Map.get(m, key, 0)
        let c = Map.has(m, key)
        List.push(out, (a, b, c))
      }
      return out
      """

      assert value(body) == [
               {"one", "one", true},
               {"one", "one", true},
               {nil, nil, true},
               {nil, 0, false},
               {nil, 0, false}
             ]
    end

    test "raise where the general code raises" do
      assert {"index", _} =
               error("let xs = [1, 2]\nlet s = 0\nfor i in 0..3 { s += xs[i] }\nreturn s")

      assert {"type", _} = error("let s = 0\nfor x in [1, nil] { s += x }\nreturn s")
      assert {"arithmetic", _} = error("let s = 0\nfor x in [1, 0] { s = 10 % x }\nreturn s")

      body = """
      let xs = [1, 2]
      let s = 0
      for i in 0..4 {
        try { s += xs[i] } catch e { s += 100 }
      }
      return s
      """

      assert value(body) == 203
    end

    test "charge the same fuel as small integers where the price is the same" do
      loop = fn first, step ->
        source =
          "fn main() { let s = #{first}\nfor i in 0..100 { s = s + #{step}\nif s < 0 { break } }\nreturn s }"

        {:ok, _, fuel} = TestRun.fuel(source, "main")
        fuel
      end

      assert loop.("0", "1") == loop.("0.5", "1.5")
      assert loop.("0", "1") == loop.("1152921504606846976", "1152921504606846976")
    end
  end

  describe "locals that share a slot" do
    # Returns `{lines, log, n}` for a block of random statements: its
    # source lines, what it appends to `log` when it runs, and the next
    # unused number. `scope` holds `{expression, value}` for each local in
    # scope. Statements here and there log the values of some of them, so
    # a local whose slot another local or a waiting value took while it
    # was still to be read shows up as a wrong log.
    defp random_block(scope, depth, n) do
      {lines, log, scope, n} =
        Enum.reduce(1..(2 + :rand.uniform(5)), {[], [], scope, n}, fn _, {lines, log, scope, n} ->
          {more, logged, scope, n} = random_stmt(:rand.uniform(11), scope, depth, n)
          {lines ++ more, log ++ logged, scope, n}
        end)

      {more, logged, _scope, n} = random_stmt(10, scope, depth, n)
      {lines ++ more, log ++ logged, n}
    end

    # Log some of the locals in scope.
    defp random_stmt(kind, scope, _depth, n) when kind >= 10 do
      {exprs, values} = scope |> Enum.filter(fn _ -> :rand.uniform(2) == 1 end) |> Enum.unzip()
      {["List.push(log, [#{Enum.join(exprs, ", ")}])"], [values], scope, n}
    end

    defp random_stmt(kind, scope, _depth, n) when kind <= 2,
      do: {["let v#{n} = #{n}"], [], [{"v#{n}", n} | scope], n + 1}

    # A value that waits while a call runs.
    defp random_stmt(3, scope, _depth, n),
      do: {["let v#{n} = id(#{n - 1}) + id(1)"], [], [{"v#{n}", n} | scope], n + 1}

    defp random_stmt(4, [], depth, n), do: random_stmt(1, [], depth, n)

    defp random_stmt(4, [{expr, value} | _] = scope, _depth, n) do
      line = "let f#{n} = fn() { return #{expr} }"
      {[line], [], [{"f#{n}()", value} | scope], n + 1}
    end

    defp random_stmt(_kind, scope, 0, n), do: random_stmt(1, scope, 0, n)

    defp random_stmt(5, scope, depth, n) do
      {yes, yes_log, n} = random_block(scope, depth - 1, n)
      {no, no_log, n} = random_block(scope, depth - 1, n)
      taken = :rand.uniform(2) - 1
      lines = ["if id(#{taken}) == 1 {"] ++ yes ++ ["} else {"] ++ no ++ ["}"]
      {lines, if(taken == 1, do: yes_log, else: no_log), scope, n}
    end

    defp random_stmt(6, scope, depth, n) do
      {body, log, next} = random_block(scope, depth - 1, n + 1)
      lines = ["let c#{n} = 0", "while c#{n} < 2 {"] ++ body ++ ["c#{n} += 1", "}"]
      {lines, log ++ log, [{"c#{n}", 2} | scope], next}
    end

    defp random_stmt(7, scope, depth, n) do
      {body, log, next} = random_block([{"e#{n}", n} | scope], depth - 1, n + 1)
      {["for e#{n} in [#{n}, #{n}] {"] ++ body ++ ["}"], log ++ log, scope, next}
    end

    defp random_stmt(8, scope, depth, n) do
      {body, log, next} = random_block(scope, depth - 1, n + 1)
      lines = ["for i#{n} in 0..3 {"] ++ body ++ ["if i#{n} == 1 { break }", "}"]
      {lines, log ++ log, scope, next}
    end

    defp random_stmt(9, scope, depth, n) do
      {body, body_log, e} = random_block(scope, depth - 1, n)
      caught_scope = [{~s|err#{e}["kind"]|, "x"} | scope]
      {caught, caught_log, n} = random_block(caught_scope, depth - 1, e + 1)
      {finally, finally_log, n} = random_block(scope, depth - 1, n)

      lines =
        ["try {"] ++
          body ++
          [~s|raise {"kind": "x"}|, "} catch err#{e} {"] ++
          caught ++ ["} finally {"] ++ finally ++ ["}"]

      {lines, body_log ++ caught_log ++ finally_log, scope, n}
    end

    test "every local in scope keeps its value in random nested blocks" do
      # The BEAM back end takes most of a second to compile each program.
      for seed <- 1..60 do
        :rand.seed(:exsss, {seed, 0, 0})
        {lines, log, _n} = random_block([], 3, 1)
        body = Enum.join(["let log = []"] ++ lines ++ ["return log"], "\n")
        assert {seed, value(body, "fn id(x) { return x }")} == {seed, log}
      end
    end

    test "a local used in a loop keeps its slot until the loop ends" do
      # `a` and `n` are last named before `b` and `c` are declared, and a
      # later iteration reads them again.
      body = """
      let a = 5
      let n = 3
      let sum = 0
      let i = 0
      while i < n {
        sum += a
        let b = i * 10
        let c = b + 1
        sum += c
        i += 1
      }
      for j in 0..3 {
        sum += a
        let d = j * 100
        let e = d + 1
        sum += e
      }
      return sum
      """

      assert value(body) == 15 + 33 + 15 + 303
    end

    test "a local used after a try keeps its slot through it" do
      body = """
      let a = 5
      let b = 6
      let log = []
      try {
        let c = a + 1
        let d = c + 1
        List.push(log, d)
        raise {"kind": "x"}
      } catch err {
        let e = 8
        let f = e + 1
        List.push(log, f)
      } finally {
        let g = 10
        let h = g + 1
        List.push(log, h + b)
      }
      let i = 20
      List.push(log, i + b)
      return log
      """

      assert value(body) == [7, 9, 17, 26]
    end

    test "locals of blocks that follow one another fit in the local arguments" do
      # Twelve locals, of which no statement has more than five in scope.
      body = """
      let sum = 0
      for i in 0..3 {
        if i == 0 {
          let a = 1
          let b = 2
          let c = 3
          sum += a + b + c
        }
        if i == 1 {
          let d = 4
          let e = 5
          let f = 6
          sum += d * e * f
        }
        if i == 2 {
          let g = 7
          let h = 8
          let j = 9
          sum += g + h * j
        }
      }
      return sum
      """

      assert value(body) == 6 + 120 + 79
    end
  end

  describe "built-ins" do
    test "lists" do
      assert value("let xs = [3, 1, 2]\nreturn (List.sort(xs), xs)") == {[1, 2, 3], [3, 1, 2]}

      assert value(~s|return List.sort(["bb", "a", "ccc"], fn(s) => String.len(s))|) == [
               "a",
               "bb",
               "ccc"
             ]

      assert value("return List.filter([1, 2, 3, 4], fn(x) => x % 2 == 0)") == [2, 4]
      assert value("return List.reduce([1, 2, 3], 0, fn(a, b) => a + b)") == 6
      assert value("let xs = [1, 2, 3]\nlet x = List.pop(xs)\nreturn (x, xs)") == {3, [1, 2]}

      assert value("let xs = [1, 3]\nList.insert(xs, 1, 2)\nList.insert(xs, 3, 4)\nreturn xs") ==
               [1, 2, 3, 4]

      assert value("return List.slice([1, 2, 3, 4], 1, -1)") == [2, 3]
      assert value("return List.enumerate([:a])") == [{0, :a}]
    end

    test "maps" do
      assert value(~s|return Map.get({"a": 1}, "b", 0)|) == 0
      assert value(~s|let m = {"a": 1}\nMap.delete(m, "a")\nreturn Map.is_empty(m)|) == true
      assert value(~s|return Map.merge({"a": 1}, {"a": 2, "b": 3})|) == %{"a" => 2, "b" => 3}
    end

    test "copying tuples and ranges into lists and maps" do
      assert value("return List.from((1, :a))") == [1, :a]
      assert value("return List.from(1..3)") == [1, 2]
      assert value("return List.from(1..=3)") == [1, 2, 3]
      assert value("return List.from(3..1)") == []

      # A copy of a list is a new list.
      assert value("let xs = [1]\nlet ys = List.from(xs)\nList.push(ys, 2)\nreturn (xs, ys)") ==
               {[1], [1, 2]}

      assert value(~s|return Map.from_items((("a", 1), ("b", 2), ("a", 3)))|) ==
               %{"a" => 3, "b" => 2}

      assert value(~s|return Map.from_items(Map.items({"a": 1}))|) == %{"a" => 1}
      assert value(~s|return Map.from_items((("a", (1, 2)),))|) == %{"a" => {1, 2}}
      assert {"type", _} = error("return Map.from_items((1, 2))")
      assert {"bad_key", _} = error("return Map.from_items((([1], 2),))")
      assert {"type", _} = error("return List.from(\"ab\")")
    end

    test "strings and conversions" do
      assert value(~s|return String.split("a,b", ",")|) == ["a", "b"]
      assert value(~s|return String.codes("aé")|) == [97, 233]
      assert value(~s|return String.from_codes([97, 233])|) == "aé"
      assert {"type", _} = error("return String.from_codes([55296])")
      assert value(~s|return string([1, "a"])|) == ~s|[1, "a"]|

      assert value(~s|return (int("42"), float(1), type([]), type(nil))|) ==
               {42, 1.0, "list", "nil"}

      assert value("return (Int.div(-7, 2), min(1, 2), max((1, 2), (1, 3)))") == {-4, 1, {1, 3}}
    end

    test "float refuses an integer no float holds, and slice errors name their function" do
      assert {"arithmetic", _} = error("return float(Int.shl(1, 1024))")
      assert value("return float(Int.shl(1, 1023))") == :math.pow(2, 1023)
      assert {"type", "List.slice " <> _} = error(~s|return List.slice([1], "a", 2)|)
      assert {"type", "String.slice " <> _} = error(~s|return String.slice("ab", 0, "b")|)
    end

    test "every built-in has a function for direct calls" do
      for {module, name, arity} <- Glebe.Builtins.all() do
        assert is_function(Glebe.Builtins.Impl.direct(module, name, arity), arity),
               "#{module}.#{name}/#{arity}"
      end

      assert Glebe.Builtins.Impl.direct("List", "first", 2) == nil
      assert Glebe.Builtins.Impl.direct("List", "nothing", 1) == nil
    end

    test "a direct call and a call through a value agree" do
      cases = [
        {"List.first", "[1, 2]"},
        {"List.first", "5"},
        {"List.push", "[1], 2"},
        {"Map.get", ~s|{"a": 1}, "a"|},
        {"Map.get", ~s|{"a": 1}, "b", 0|},
        {"Map.len", ~s|{"a": 1}|},
        {"String.upper", ~s|"ab"|},
        {"String.slice", ~s|"abc", 1, 5|},
        {"Int.and", "6, 3"},
        {"Int.shl", "1, :a"},
        {"Bytes.to_hex", ~s|Bytes.from("ab")|},
        {"min", "3, 2"},
        {"type", "nil"},
        {"int", ~s|"x"|}
      ]

      for {f, args} <- cases do
        direct = run("return #{f}(#{args})", "")
        through_value = run("let f = #{f}\nreturn f(#{args})", "")

        assert outcome(direct) == outcome(through_value), "#{f}(#{args})"
      end
    end

    test "String.slice cuts by character, as a list of its characters would" do
      # Characters of one to several bytes, and pairs that form one
      # character: "\r\n", "e" and a combining accent, and two regional
      # indicators.
      pieces = ["a", " ", "\r", "\n", "\r\n", "é", "e\u0301", "日", "🇫🇷", "\u0301"]
      :rand.seed(:exsss, {1, 2, 3})
      source = "fn main(s, a, b) { return String.slice(s, a, b) }"

      for _ <- 1..300 do
        s = Enum.map_join(1..:rand.uniform(12), fn _ -> Enum.random(pieces) end)
        {from, to} = {:rand.uniform(19) - 10, :rand.uniform(19) - 10}

        # Python's slice of the list of characters.
        chars = String.graphemes(s)
        n = length(chars)
        clamp = fn i -> if(i < 0, do: i + n, else: i) |> max(0) |> min(n) end
        {a, b} = {clamp.(from), clamp.(to)}
        expected = if b > a, do: chars |> Enum.slice(a, b - a) |> Enum.join(), else: ""

        assert TestRun.call(source, "main", [s, from, to]) == {:ok, expected},
               inspect({s, from, to})
      end
    end

    test "String.slice costs fuel for the bytes up to its end position" do
      source = "fn main(s, a, b) { return String.slice(s, a, b) }"
      long = String.duplicate("abcd", 25_000)
      {:ok, "a", near} = TestRun.fuel(source, "main", [long, 0, 1])
      {:ok, "d", far} = TestRun.fuel(source, "main", [long, 99_999, 100_000])
      {:ok, "d", from_end} = TestRun.fuel(source, "main", [long, -1, 100_000])

      walk = Glebe.Cost.price("String.slice", 100_000)
      count = Glebe.Cost.price("String.len", 100_000)
      assert far - near == walk - Glebe.Cost.price("String.slice", 1)
      assert from_end - far == count
    end

    test "copy copies deeply, keeping cycles" do
      body = """
      let a = [1, [2]]
      List.push(a, a)
      let b = copy(a)
      b[1][0] = 9
      return (a[1][0], b[2] is b, b[2] is a)
      """

      assert value(body) == {2, true, false}
    end
  end

  describe "actors" do
    @counter """
    actor Counter {
      count = 0
      log = []

      on inc(n) {
        bump(n)
        return this.count
      }

      fn bump(n) {
        this.count += n
        List.push(this.log, n)
      }
    }
    """

    test "fields start at their initial values and handlers change them" do
      assert {:ok, 5, %{"count" => 5, "log" => [5]}} =
               TestRun.handle(@counter, "Counter", "inc", [5])
    end
  end

  describe "symbols" do
    test "compare by name, whatever their length" do
      assert value("return :ok == :ok")
      assert value("return :upgrade_failed == :upgrade_failed")
      refute value("return :upgrade_failed == :upgrade_failex")
      refute value("return :ok == :okay")
      assert value("let a = :upgrade_failed\nlet b = :upgrade_failed\nreturn a == b")
      assert value("let a = :ok\nlet b = :no\nreturn a != b")
      refute value(~s|return :ok == "ok"|)
    end

    test "two names with the same number are different symbols" do
      {a, b} = Glebe.TestSymbols.colliding_names()

      assert value("return :#{a} == :#{a}")
      refute value("return :#{a} == :#{b}")
      refute value("let a = :#{a}\nlet b = :#{b}\nreturn a == b")

      assert value("let m = {}\nm[:#{a}] = 1\nm[:#{b}] = 2\nreturn m[:#{a}] + 10 * m[:#{b}]") ==
               21
    end

    test "are map keys" do
      source =
        "let m = {}\nm[:a] = 1\nm[:b] = 2\nm[:a] += 5\nreturn (m[:a], m[:b], Map.get(m, :c))"

      assert value(source) == {6, 2, nil}
    end
  end

  describe "values crossing to Elixir" do
    test "symbols become existing atoms, or Glebe.Value.Symbol" do
      assert value("return :ok") == :ok
      assert %Glebe.Value.Symbol{name: "no_such_atom_xyzzy"} = value("return :no_such_atom_xyzzy")
    end

    test "arguments convert from Elixir" do
      assert TestRun.call("fn main(m) { return m[:a] + 1 }", "main", [%{a: 1}]) == {:ok, 2}
    end

    test "a list that contains itself can't leave" do
      assert {"bad_value", _} = error("let a = []\nList.push(a, a)\nreturn a")
    end
  end
end
