defmodule Glebe.BytesTest do
  use ExUnit.Case, async: true

  alias Glebe.{Bytes, TestRun}

  defp run(body, args \\ []) do
    params = args |> Enum.with_index() |> Enum.map_join(", ", fn {_, i} -> "a#{i}" end)
    TestRun.call("fn main(#{params}) {\n#{body}\n}", "main", args)
  end

  defp bytes(data), do: %Bytes{data: data}

  describe "bytes" do
    test "cross between Elixir and Glebe without a copy of their data" do
      data = :crypto.strong_rand_bytes(200)
      assert {:ok, %Bytes{data: ^data}} = run("return a0", [bytes(data)])

      assert run("return (type(a0), Bytes.len(a0))", [bytes(<<0, 255, 128>>)]) ==
               {:ok, {"bytes", 3}}
    end

    test "index like lists, and can't change" do
      assert run("return (a0[0], a0[-1], Bytes.at(a0, 1))", [bytes(<<7, 200, 255>>)]) ==
               {:ok, {7, 255, 200}}

      assert {:error, %{"kind" => "index"}} = run("return a0[3]", [bytes(<<1, 2, 3>>)])
      assert {:error, %{"kind" => "type"}} = run("a0[0] = 1", [bytes(<<1>>)])
    end

    test "slice by byte positions, clamped as List.slice is" do
      assert run("return Bytes.slice(a0, 1, 3)", [bytes("abcdef")]) == {:ok, bytes("bc")}
      assert run("return Bytes.slice(a0, -2, 100)", [bytes("abcdef")]) == {:ok, bytes("ef")}
      assert run("return Bytes.slice(a0, 4, 2)", [bytes("abcdef")]) == {:ok, bytes("")}
    end

    test "convert from and to strings and lists" do
      assert run(~s|return Bytes.from("hé")|) == {:ok, bytes("hé")}
      assert run("return Bytes.from([104, 105])") == {:ok, bytes("hi")}
      assert run("return Bytes.to_string(a0)", [bytes("hé")]) == {:ok, "hé"}
      assert run("return Bytes.to_list(a0)", [bytes(<<1, 2, 255>>)]) == {:ok, [1, 2, 255]}

      assert {:error, %{"kind" => "bad_value"}} =
               run("return Bytes.to_string(a0)", [bytes(<<255>>)])

      assert {:error, %{"kind" => "type"}} = run("return Bytes.from([256])")
    end

    test "concat joins bytes and strings" do
      assert run(~s|return Bytes.concat([a0, "b", Bytes.from([99])])|, [bytes("a")]) ==
               {:ok, bytes("abc")}
    end

    test "index_of finds a pattern from a position" do
      assert run(
               ~s|return (Bytes.index_of(a0, "\\r\\n"), Bytes.index_of(a0, "\\r\\n", 3), Bytes.index_of(a0, "x"))|,
               [
                 bytes("a\r\nb\r\n")
               ]
             ) == {:ok, {1, 4, nil}}
    end

    test "xor repeats its key" do
      key = <<0x37, 0xFA, 0x21, 0x3D>>
      masked = :crypto.exor("Hello", <<0x37, 0xFA, 0x21, 0x3D, 0x37>>)
      assert run("return Bytes.xor(a0, a1)", [bytes("Hello"), bytes(key)]) == {:ok, bytes(masked)}

      assert run("return Bytes.xor(Bytes.xor(a0, a1), a1)", [bytes("Hello"), bytes(key)]) ==
               {:ok, bytes("Hello")}
    end

    test "uint and from_uint read and write big-endian integers" do
      assert run("return (Bytes.uint(a0, 0, 2), Bytes.uint(a0, 2, 1))", [bytes(<<1, 2, 3>>)]) ==
               {:ok, {258, 3}}

      assert run("return Bytes.from_uint(65535, 8)") ==
               {:ok, bytes(<<0, 0, 0, 0, 0, 0, 255, 255>>)}

      assert {:error, %{"kind" => "index"}} =
               run("return Bytes.uint(a0, 2, 2)", [bytes(<<1, 2, 3>>)])

      assert {:error, %{"kind" => "type"}} = run("return Bytes.from_uint(256, 1)")
    end

    test "compare by content, show in hexadecimal, and are false when empty" do
      assert run(~s|return (Bytes.from("ab") == Bytes.from([97, 98]), Bytes.from("ab") == "ab")|) ==
               {:ok, {true, false}}

      assert run(~s|return string(Bytes.from("ab"))|) == {:ok, "<bytes 2: 6162>"}
      assert run(~s|if Bytes.from("") { return 1 }\nreturn 2|) == {:ok, 2}
    end

    test "join with + only to other bytes, and charge per byte as strings do" do
      assert run(~s|return Bytes.from("ab") + Bytes.from([99])|) == {:ok, bytes("abc")}
      assert {:error, %{"kind" => "type"}} = run(~s|return Bytes.from("ab") + "c"|)
      assert {:error, %{"kind" => "type"}} = run(~s|return "c" + Bytes.from("ab")|)

      assert {:error, %{"kind" => "fuel"}} =
               TestRun.call(
                 ~s|fn main() { let b = Bytes.from("x")\nwhile true { b = b + b } }|,
                 "main",
                 [],
                 100_000
               )
    end

    test "order byte by byte, a prefix first" do
      assert run("return (a0 < a1, a1 < a0, a0 < a0, a2 < a0)", [
               bytes(<<1, 255>>),
               bytes(<<2>>),
               bytes(<<1>>)
             ]) == {:ok, {true, false, false, true}}

      assert run("return List.sort([a0, a1, a2])", [bytes(<<2>>), bytes(<<1, 9>>), bytes(<<1>>)]) ==
               {:ok, [bytes(<<1>>), bytes(<<1, 9>>), bytes(<<2>>)]}

      assert {:error, %{"kind" => "type"}} = run(~s|return Bytes.from("a") < "b"|)
    end

    test "for loops over the bytes as integers" do
      assert run("let s = 0\nfor b in a0 { s += b }\nreturn s", [bytes(<<1, 2, 255>>)]) ==
               {:ok, 258}

      body = "let seen = []\nfor b in a0 { if b == 0 { break }\nList.push(seen, b) }\nreturn seen"
      assert run(body, [bytes(<<5, 6, 0, 7>>)]) == {:ok, [5, 6]}
      assert run("for b in a0 { return 1 }\nreturn 2", [bytes("")]) == {:ok, 2}
    end

    test "pass between actors and can be map keys" do
      assert run(~s|let m = {}\nm[Bytes.from("k")] = 1\nreturn m[Bytes.from([107])]|) == {:ok, 1}
      assert run("return copy([a0])", [bytes("x")]) == {:ok, [bytes("x")]}
    end
  end

  describe "encodings and hashes" do
    test "hex encodes lowercase and decodes either case" do
      assert run("return Bytes.to_hex(a0)", [bytes(<<0, 171, 255>>)]) == {:ok, "00abff"}
      assert run(~s|return Bytes.from_hex("00AbfF")|) == {:ok, bytes(<<0, 171, 255>>)}
      assert run(~s|return Bytes.to_hex("hi")|) == {:ok, "6869"}
      assert {:error, %{"kind" => "bad_value"}} = run(~s|return Bytes.from_hex("abc")|)
      assert {:error, %{"kind" => "bad_value"}} = run(~s|return Bytes.from_hex("zz")|)
      assert {:error, %{"kind" => "type"}} = run("return Bytes.from_hex(a0)", [bytes("00")])
    end

    test "base64 pads, base64url doesn't, and both decode with or without padding" do
      data = <<251, 255, 0>> <> "ab"
      assert run("return Bytes.to_base64(a0)", [bytes(data)]) == {:ok, Base.encode64(data)}

      assert run("return Bytes.to_base64url(a0)", [bytes(data)]) ==
               {:ok, Base.url_encode64(data, padding: false)}

      for encoded <- [Base.encode64(data), Base.encode64(data, padding: false)] do
        assert run("return Bytes.from_base64(a0)", [encoded]) == {:ok, bytes(data)}
      end

      for encoded <- [Base.url_encode64(data), Base.url_encode64(data, padding: false)] do
        assert run("return Bytes.from_base64url(a0)", [encoded]) == {:ok, bytes(data)}
      end

      assert run(~s|return Bytes.to_base64("user:pw")|) == {:ok, "dXNlcjpwdw=="}
      assert {:error, %{"kind" => "bad_value"}} = run(~s|return Bytes.from_base64("a b")|)
      assert {:error, %{"kind" => "bad_value"}} = run(~s|return Bytes.from_base64url("+/")|)
    end

    test "hash and hmac match OTP's" do
      assert run(~s|return Bytes.hash(:sha256, "abc")|) ==
               {:ok, bytes(:crypto.hash(:sha256, "abc"))}

      assert run(~s|return Bytes.hash(:sha1, a0)|, [bytes(<<0>>)]) ==
               {:ok, bytes(:crypto.hash(:sha, <<0>>))}

      assert run(~s|return Bytes.hmac(:sha512, "key", "msg")|) ==
               {:ok, bytes(:crypto.mac(:hmac, :sha512, "key", "msg"))}

      mac = :crypto.mac(:hmac, :sha, "key", "msg")

      assert run(~s|return Bytes.hmac_verify(:sha1, "key", "msg", a0)|, [bytes(mac)]) ==
               {:ok, true}

      assert run(~s|return Bytes.hmac_verify(:sha1, "kez", "msg", a0)|, [bytes(mac)]) ==
               {:ok, false}

      assert {:error, %{"kind" => "type"}} = run(~s|return Bytes.hash(:md5, "abc")|)
      assert {:error, %{"kind" => "type"}} = run(~s|return Bytes.hash("sha256", "abc")|)
    end

    test "a WebSocket handshake's accept key" do
      key = "dGhlIHNhbXBsZSBub25jZQ=="
      guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

      assert run("return Bytes.to_base64(Bytes.hash(:sha1, a0 + a1))", [key, guid]) ==
               {:ok, "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="}
    end

    test "is_utf8 checks without raising" do
      assert run("return (Bytes.is_utf8(a0), Bytes.is_utf8(a1), Bytes.is_utf8(\"é\"))", [
               bytes("é"),
               bytes(<<0xC3>>)
             ]) == {:ok, {true, false, true}}
    end
  end

  describe "URL" do
    test "encode escapes all but unreserved characters, and decode reverses it" do
      assert run(~s|return URL.encode("a b/é~*+")|) == {:ok, "a%20b%2F%C3%A9~%2A%2B"}
      assert run(~s|return URL.decode("a%20b%2F%C3%A9~%2A+")|) == {:ok, "a b/é~*+"}
      assert run("return URL.encode(a0)", [bytes(<<255>>)]) == {:ok, "%FF"}
    end

    test "decode refuses a malformed escape and bytes that aren't UTF-8" do
      for text <- ["%4", "%zz", "%FF", "a%"] do
        assert {:error, %{"kind" => "bad_value"}} = run("return URL.decode(a0)", [text]), text
      end
    end

    test "forms encode from a map or pairs, and decode to pairs in order" do
      assert run(~s|return URL.encode_form({"q": "a b&c", "n": "é"})|) ==
               {:ok, "q=a+b%26c&n=%C3%A9"}

      assert run(~s|return URL.encode_form([("a", "1"), ("a", "2")])|) == {:ok, "a=1&a=2"}

      assert run(~s|return URL.decode_form("q=a+b%26c&n=%C3%A9&flag&a=1=2&&")|) ==
               {:ok, [{"q", "a b&c"}, {"n", "é"}, {"flag", ""}, {"a", "1=2"}]}

      assert run(~s|return URL.decode_form("")|) == {:ok, []}
      assert {:error, %{"kind" => "bad_value"}} = run(~s|return URL.decode_form("a=%zz")|)
      assert {:error, %{"kind" => "type"}} = run(~s|return URL.encode_form({"a": 1})|)
      assert {:error, %{"kind" => "type"}} = run(~s|return URL.encode_form([1])|)
      assert {:error, %{"kind" => "type"}} = run(~s|return URL.encode_form("a=1")|)
    end
  end

  describe "bitwise Int functions" do
    test "and, or, xor, shl and shr" do
      assert run(
               "return (Int.and(12, 10), Int.or(12, 10), Int.xor(12, 10), Int.shl(1, 10), Int.shr(1024, 3))"
             ) ==
               {:ok, {8, 14, 6, 1024, 128}}

      assert run("return (Int.and(-1, 255), Int.shr(-8, 1))") == {:ok, {255, -4}}
    end

    test "refuse other values, and a shift past the integer limit" do
      assert {:error, %{"kind" => "type"}} = run("return Int.xor(1, 1.5)")
      assert {:error, %{"kind" => "type"}} = run("return Int.shl(1, -1)")
      assert {:error, %{"kind" => "arithmetic"}} = run("return Int.shl(1, 2000)")
    end

    test "work as function values" do
      assert run("return List.reduce([1, 2, 4], 0, Int.or)") == {:ok, 7}
    end
  end
end
