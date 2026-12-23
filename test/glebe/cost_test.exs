defmodule Glebe.CostTest do
  use ExUnit.Case, async: true

  alias Glebe.TestRun

  # The fuel each program uses with version 11 of the price table. A change
  # to the compiler's charging or to a price changes these, and a
  # deliberate change updates them along with `Glebe.Cost.version/0`.
  @recorded [
    {"loop", "let s = 0\nfor i in 0..100 { s += i }\nreturn s", 408},
    {"calls",
     "fn f(x) { return x + 1 }\nfn main() { let s = 0\nwhile s < 50 { s = f(s) }\nreturn s }",
     658},
    {"lists",
     "let xs = []\nfor i in 0..1000 { List.push(xs, 1000 - i) }\nreturn List.sum(List.sort(xs))",
     16_787},
    {"strings",
     ~s|let s = String.repeat("ab ", 300)\nreturn List.join(String.split(s, " "), "-")|, 824},
    {"maps", "let m = {}\nfor i in 0..200 { m[i] = i * i }\nreturn List.len(Map.keys(m))", 2832},
    {"inspect", "return inspect([1, (2, \"three\"), {\"four\": [5]}])", 107},
    {"eval", ~s|let x = 2\nreturn (eval("x * 3", {"x": x}), bindings())|, 182},
    {"copies", "return (List.from((1, 2, 3)), Map.from_items(((1, 2), (3, 4))))", 61},
    {"json", ~s|return JSON.decode(JSON.encode({"a": [1, 2.5, nil, true], "b": "text"}))|, 107}
  ]

  describe "recorded fuel" do
    for {name, body, fuel} <- @recorded do
      test name do
        assert {:ok, _, unquote(fuel)} = TestRun.fuel(source(unquote(body)), "main")
      end
    end
  end

  test "every built-in that charges has a price" do
    body = ~S"""
    let xs = [3, 1, 2]
    let m = {"a": 1}
    let s = " Ab c "
    List.contains(xs, 1)
    List.index_of(xs, 1)
    List.reverse(xs)
    List.slice(xs, 0, 2)
    List.sum(xs)
    List.enumerate(xs)
    List.insert(xs, 0, 9)
    List.remove_at(xs, 0)
    List.pop(xs)
    List.map(xs, int)
    List.filter(xs, int)
    List.find(xs, int)
    List.any(xs, int)
    List.all(xs, int)
    List.count(xs, int)
    List.reduce(xs, 0, max)
    List.sort(xs)
    List.sort(xs, fn(x) => -x)
    List.concat(xs, xs)
    List.join(["a", "b"], ",")
    Map.keys(m)
    Map.values(m)
    Map.items(m)
    Map.merge(m, m)
    String.len(s)
    String.byte_len(s)
    String.is_empty(s)
    String.upper(s)
    String.lower(s)
    String.trim(s)
    String.split(s, "b")
    String.contains(s, "b")
    String.starts_with(s, "b")
    String.ends_with(s, "b")
    String.slice(s, 0, 2)
    String.codes(s)
    String.from_codes([97])
    String.replace(s, "b", "c")
    String.repeat(s, 2)
    JSON.decode(JSON.encode(m))
    let b = Bytes.from([1, 2, 3])
    Bytes.to_string(Bytes.from(s))
    Bytes.to_list(b)
    Bytes.concat([b, "x"])
    Bytes.xor(b, b)
    Bytes.index_of(b, "x")
    b + b
    Bytes.is_utf8(b)
    Bytes.from_hex(Bytes.to_hex(b))
    Bytes.from_base64(Bytes.to_base64(b))
    Bytes.from_base64url(Bytes.to_base64url(b))
    Bytes.hash(:sha256, b)
    Bytes.hmac(:sha256, "key", b)
    Bytes.hmac_verify(:sha256, "key", b, b)
    URL.decode(URL.encode(s))
    URL.decode_form(URL.encode_form({"a": s}))
    int("12")
    float("1.5")
    inspect(xs)
    string(xs)
    copy((xs, m))
    List.from((1, 2))
    Map.from_items((("a", 1),))
    eval("1 + x", {"x": 1})
    bindings()
    return s + s
    """

    assert {:ok, _} = TestRun.call(source(body), "main")
  end

  describe "built-ins charge for what they build" do
    test "doubling a string runs out of fuel before memory" do
      body = ~s|let s = "x"\nwhile true { s = s + s }|
      assert {:error, %{"kind" => "fuel"}} = TestRun.call(source(body), "main", [], 100_000)
    end

    test "joining a long string many times charges by the bytes built" do
      body =
        ~s|let s = String.repeat("x", 10000)\nreturn List.join([s, s, s, s, s, s, s, s, s, s], "")|

      assert {:error, %{"kind" => "fuel"}} = TestRun.call(source(body), "main", [], 20_000)
      assert {:ok, _} = TestRun.call(source(body), "main", [], 40_000)
    end

    test "replacing with a longer string charges by the bytes built" do
      body =
        ~s|let s = String.repeat("a", 10000)\nreturn String.len(String.replace(s, "a", String.repeat("b", 100)))|

      assert {:error, %{"kind" => "fuel"}} = TestRun.call(source(body), "main", [], 50_000)
    end

    test "inspecting shared structure stops when fuel runs out" do
      # The text of `x` is 2^40 copies of "1", though `x` holds 41 lists.
      body = "let x = [1]\nfor i in 0..40 { x = [x, x] }\nreturn inspect(x)"
      assert {:error, %{"kind" => "fuel"}} = TestRun.call(source(body), "main", [], 100_000)
    end

    test "int refuses a long string of digits before parsing it" do
      too_long = ~s|return int(String.repeat("7", 100000))|

      assert {:error, %{"kind" => "arithmetic"}} =
               TestRun.call(source(too_long), "main", [], 100_000)
    end
  end

  describe "comparisons charge for what they walk" do
    # Two tuples built apart, each holding the one before it twice, ten
    # times over: 11 tuples, and a size of 3,070, under the cap of 4,096.
    # Walking either visits 3,070 elements, at 2 fuel each.
    @shared "let t = (1,)\nlet u = (1,)\nfor i in 0..10 { t = (t, t)\nu = (u, u) }\n"

    test "== on shared tuples runs out of fuel" do
      assert {:error, %{"kind" => "fuel"}} =
               TestRun.call(source(@shared <> "return t == u"), "main", [], 5_000)
    end

    test "is on shared tuples runs out of fuel" do
      assert {:error, %{"kind" => "fuel"}} =
               TestRun.call(source(@shared <> "return t is u"), "main", [], 5_000)
    end

    test "ordering shared tuples runs out of fuel" do
      body = @shared <> "return (t, 1) < (u, 2)"
      assert {:error, %{"kind" => "fuel"}} = TestRun.call(source(body), "main", [], 5_000)
    end

    test "a shared tuple as a map key runs out of fuel" do
      body = @shared <> "let m = {}\nm[t] = 1"
      assert {:error, %{"kind" => "fuel"}} = TestRun.call(source(body), "main", [], 5_000)
    end

    test "comparing lists costs a unit per pair of elements" do
      base = "let xs = []\nlet ys = []\nfor i in 0..1000 { List.push(xs, i)\nList.push(ys, i) }\n"
      {:ok, true, equal} = TestRun.fuel(source(base <> "return xs == ys"), "main")
      {:ok, true, same} = TestRun.fuel(source(base <> "return xs == xs"), "main")
      assert equal - same == 1000 * Glebe.Cost.price("compare", 1)
    end

    test "comparing long strings costs a unit per 256 bytes" do
      base = ~s|let s = String.repeat("x", 25600)\nlet t = String.repeat("x", 25600)\n|
      {:ok, true, long} = TestRun.fuel(source(base <> "return s == t"), "main")
      {:ok, true, short} = TestRun.fuel(source(base <> "return 1 == 1"), "main")
      assert long - short == 100 * Glebe.Cost.price("compare", 1)
    end

    test "comparing scalars and symbols costs nothing extra" do
      {:ok, true, numbers} = TestRun.fuel(source("return 1 == 1"), "main")
      {:ok, true, symbols} = TestRun.fuel(source("return :a == :a"), "main")
      {:ok, true, strings} = TestRun.fuel(source(~s|return "a" == "a"|), "main")
      assert numbers == symbols and symbols == strings
    end
  end

  describe "tuples hold at most 4,096 elements" do
    test "a tuple that would pass the cap raises bad_value" do
      body = "let t = (1,)\nfor i in 0..40 { t = (t, t) }"
      assert {:error, %{"kind" => "bad_value"}} = TestRun.call(source(body), "main")
    end

    test "a tuple from Elixir past the cap has no Glebe equivalent" do
      big = Enum.reduce(1..11, {1}, fn _, t -> {t, t} end)

      assert {:error, %{"kind" => "bad_value"}} =
               TestRun.call("fn main(x) { return 1 }", "main", [big])
    end

    test "storing a tuple charges for its size" do
      base = "let t = (1,)\nfor i in 0..10 { t = (t, t) }\nlet xs = []\n"
      {:ok, nil, stored} = TestRun.fuel(source(base <> "List.push(xs, t)\nreturn nil"), "main")
      {:ok, nil, plain} = TestRun.fuel(source(base <> "List.push(xs, 1)\nreturn nil"), "main")
      assert stored - plain == Glebe.Cost.price("store", 3070)
    end

    test "a constant past the cap is a check error" do
      constants = Enum.map_join(1..11, "\n", fn i -> "let C#{i} = (C#{i - 1}, C#{i - 1})" end)
      source = "let C0 = (1,)\n#{constants}\nfn main() { return C11 == C11 }"
      assert {:error, [error]} = Glebe.load(%{"main" => source})
      assert error.message =~ "bad_value"
    end
  end

  describe "integers hold at most 1,024 bits" do
    test "arithmetic past the limit raises arithmetic" do
      doubled = fn n -> "let x = 1\nfor i in 0..#{n} { x = x * 2 }\nreturn x" end
      assert {:ok, n} = TestRun.call(source(doubled.(1023)), "main")
      assert n == Integer.pow(2, 1023)
      assert {:error, %{"kind" => "arithmetic"}} = TestRun.call(source(doubled.(1024)), "main")

      assert {:error, %{"kind" => "arithmetic"}} =
               TestRun.call(source(doubled.(1024) <> " - 1"), "main")
    end

    test "repeated squaring stops at the limit" do
      body = "let x = 3\nwhile true { x = x * x }"
      assert {:error, %{"kind" => "arithmetic"}} = TestRun.call(source(body), "main")
    end

    test "a literal past the limit is a check error" do
      big = "1" <> String.duplicate("0", 309)
      assert {:error, [error]} = Glebe.load(%{"main" => "fn main() { return #{big} }"})
      assert error.message =~ "larger than 1024 bits"
    end

    test "int parses up to the limit" do
      fits = ~s|return int("1" + String.repeat("0", 307))|
      assert {:ok, n} = TestRun.call(source(fits), "main")
      assert n == Integer.pow(10, 307)

      too_large = ~s|return int("1" + String.repeat("0", 309))|
      assert {:error, %{"kind" => "arithmetic"}} = TestRun.call(source(too_large), "main")

      zeros = ~s|return int(String.repeat("0", 1000) + "7")|
      assert {:ok, 7} = TestRun.call(source(zeros), "main")
    end

    test "a larger integer from Elixir has no Glebe equivalent" do
      assert {:error, %{"kind" => "bad_value"}} =
               TestRun.call("fn main(x) { return x }", "main", [Integer.pow(2, 1024)])
    end
  end

  test "an error message shows at most 200 bytes of a value" do
    body = ~s|let m = {}\nreturn m[(String.repeat("x", 10000),)]|

    assert {:error, %{"kind" => "missing_key", "message" => message}} =
             TestRun.call(source(body), "main")

    assert byte_size(message) < 300
    assert String.ends_with?(message, "...")
  end

  describe "eval's source charge" do
    alias Glebe.{Cost, Turn}

    # Returns the fuel `Cost.charge_source/1` charges for `source`.
    defp source_fuel(source) do
      {:ok, _, _, fuel} = Turn.run({}, 1_000_000, fn -> Cost.charge_source(source) end)
      fuel
    end

    test "a 23 KB literal costs the copy rate" do
      literal = ~s|let s = "#{String.duplicate("x", 23_000)}"\nreturn s|

      assert source_fuel(literal) ==
               Cost.price("eval", byte_size(literal) - 23_000) +
                 Cost.price("eval literal", 23_000)

      assert source_fuel(literal) < 3000
    end

    test "code of the same size costs the full price" do
      code = String.duplicate("let a = 1\n", 2300)
      assert source_fuel(code) == Cost.price("eval", byte_size(code))
      assert source_fuel(code) > 40_000
    end

    test "escapes count as written, and a closing quote ends the literal" do
      source = ~S|let a = "\"\\"; let b = 1|
      literal = 4

      assert source_fuel(source) ==
               Cost.price("eval", byte_size(source) - literal) +
                 Cost.price("eval literal", literal)
    end

    test "a triple-quoted literal costs the copy rate, line breaks included" do
      text = String.duplicate(~s(say "hi" // there\n), 1000)
      source = ~s|let s = """#{text}"""\nreturn s|

      assert source_fuel(source) ==
               Cost.price("eval", byte_size(source) - byte_size(text)) +
                 Cost.price("eval literal", byte_size(text))

      open = ~s|let s = """never closed "a"\nlet b = "c"|
      assert source_fuel(open) == Cost.price("eval", byte_size(open))
    end

    test "quotes in comments and unterminated strings start no literal" do
      comment = ~s|// say "hello there"\nlet a = 1|
      assert source_fuel(comment) == Cost.price("eval", byte_size(comment))
      open = ~s|let a = "never closed\nlet b = 1|
      assert source_fuel(open) == Cost.price("eval", byte_size(open))
    end

    test "a 23 KB literal passed through eval fits in a workspace's fuel" do
      text = ~s|let s = "#{String.duplicate("x", 23_000)}"\nreturn String.len(s)|

      assert {:ok, 23_000, fuel} =
               TestRun.fuel("fn main(text) { return eval(text, {}) }", "main", [text])

      assert fuel < 50_000
      assert fuel < 500_000
    end
  end

  defp source(body) do
    if String.starts_with?(body, "fn "), do: body, else: "fn main() {\n#{body}\n}"
  end
end
