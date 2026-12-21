defmodule Glebe.SignatureTest do
  use ExUnit.Case, async: true

  alias Glebe.{Bytes, TestRun}

  defp run(body, args) do
    params = args |> Enum.with_index() |> Enum.map_join(", ", fn {_, i} -> "a#{i}" end)
    TestRun.call("fn main(#{params}) {\n#{body}\n}", "main", args)
  end

  defp bytes(data), do: %Bytes{data: data}
  defp hex(text), do: bytes(Base.decode16!(text, case: :lower))

  # The "webauthn test message" signed by OpenSSL's command line, which is
  # separate from the :crypto calls the built-in makes.
  @message %Bytes{data: "webauthn test message"}

  @p256_spki %Bytes{
    data:
      Base.decode16!(
        "3059301306072a8648ce3d020106082a8648ce3d030107034200048764d65af805de62277a7668b4c913b56ae7143707a54ac185e37ab08525d51dbcb015bd8269feedaa4460cec6fc022b1d2dea385cfe9132d9b41ba92ef2bd96",
        case: :lower
      )
  }
  @p256_signature %Bytes{
    data:
      Base.decode16!(
        "30450220680982688326e34edf7855368635d4309a63deaf430868cfdcc12df972243d9f022100a5a6d2878efbb2bbea2f8fb12140d8413ee17b84247b4ced3c1577d4905f4a49",
        case: :lower
      )
  }

  @ed25519_spki %Bytes{
    data:
      Base.decode16!(
        "302a300506032b657003210049cb24448eeeb0dd1728db21e1a999d89cb817ddb340126f94e65c81910bc98e",
        case: :lower
      )
  }
  @ed25519_signature %Bytes{
    data:
      Base.decode16!(
        "7aa027bb97e1f7e9a8c838b6cf21e45b198760d7a1aa13010136889adfba1b2a491a007109a6f4f99d8d7c26e458dfca05dd366a04f6c5aeb8801746a8e12500",
        case: :lower
      )
  }

  # RFC 8032, section 7.1, tests 1 and 2.
  @rfc8032 [
    {"d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a", "",
     "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b"},
    {"3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c", "72",
     "92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00"}
  ]

  # Return the coordinates of a P-256 SPKI and the key of an Ed25519 SPKI.
  defp p256_xy(<<_::binary-size(27), x::binary-size(32), y::binary-size(32)>>), do: {x, y}
  defp ed25519_x(<<_::binary-size(12), x::binary-size(32)>>), do: x

  describe "Bytes.verify with Ed25519" do
    test "accepts the RFC 8032 vectors, with a raw key and as SPKI" do
      for {pub, msg, sig} <- @rfc8032 do
        pub = hex(pub)
        msg = hex(msg)
        sig = hex(sig)
        assert run("return Bytes.verify(:ed25519, a0, a1, a2)", [pub, msg, sig]) == {:ok, true}

        spki = bytes(@ed25519_spki.data |> binary_part(0, 12) |> Kernel.<>(pub.data))
        assert run("return Bytes.verify(:ed25519, a0, a1, a2)", [spki, msg, sig]) == {:ok, true}
      end
    end

    test "accepts a signature made by OpenSSL, under a raw key, SPKI and a COSE key" do
      x = bytes(ed25519_x(@ed25519_spki.data))
      args = [@ed25519_spki, x, @message, @ed25519_signature]

      assert run("return Bytes.verify(:ed25519, a0, a2, a3)", args) == {:ok, true}
      assert run("return Bytes.verify(:ed25519, a1, a2, a3)", args) == {:ok, true}

      cose = "{1: 1, 3: -8, -1: 6, -2: a1}"
      assert run("return Bytes.verify(:ed25519, #{cose}, a2, a3)", args) == {:ok, true}

      # A COSE key needn't say which algorithm it is for.
      assert run("return Bytes.verify(:ed25519, {1: 1, -1: 6, -2: a1}, a2, a3)", args) ==
               {:ok, true}
    end

    test "rejects a tampered message or signature, and the wrong key" do
      {pub, msg, sig} = {hex(elem(hd(@rfc8032), 0)), bytes(""), hex(elem(hd(@rfc8032), 2))}
      <<first, rest::binary>> = sig.data
      flipped = bytes(<<Bitwise.bxor(first, 1), rest::binary>>)
      other = bytes(ed25519_x(@ed25519_spki.data))
      code = "return Bytes.verify(:ed25519, a0, a1, a2)"

      assert run(code, [pub, msg, sig]) == {:ok, true}
      assert run(code, [pub, bytes("x"), sig]) == {:ok, false}
      assert run(code, [pub, msg, flipped]) == {:ok, false}
      assert run(code, [other, msg, sig]) == {:ok, false}
    end

    test "answers false, not an error, for a signature that isn't one" do
      pub = bytes(ed25519_x(@ed25519_spki.data))
      code = "return Bytes.verify(:ed25519, a0, a1, a2)"
      good = @ed25519_signature.data

      for bad <- [
            "",
            <<0>>,
            binary_part(good, 0, 63),
            good <> <<0>>,
            :binary.copy(<<255>>, 64),
            :binary.copy(<<0>>, 64)
          ] do
        assert run(code, [pub, @message, bytes(bad)]) == {:ok, false}
      end

      # A signature given as a string is read as its bytes.
      assert run(~s|return Bytes.verify(:ed25519, a0, a1, "short")|, [pub, @message]) ==
               {:ok, false}
    end
  end

  describe "Bytes.verify with ECDSA P-256" do
    defp point(spki) do
      {x, y} = p256_xy(spki.data)
      {x, y, bytes(<<4, x::binary, y::binary>>)}
    end

    test "accepts a signature made by OpenSSL, under a point, SPKI and a COSE key" do
      {x, y, point} = point(@p256_spki)
      args = [@p256_spki, point, @message, @p256_signature, bytes(x), bytes(y)]

      assert run("return Bytes.verify(:ecdsa_p256, a0, a2, a3)", args) == {:ok, true}
      assert run("return Bytes.verify(:ecdsa_p256, a1, a2, a3)", args) == {:ok, true}

      cose = "{1: 2, 3: -7, -1: 1, -2: a4, -3: a5}"
      assert run("return Bytes.verify(:ecdsa_p256, #{cose}, a2, a3)", args) == {:ok, true}
    end

    test "accepts signatures :crypto makes, under every form of the key" do
      for _ <- 1..5 do
        {pub, priv} = :crypto.generate_key(:ecdh, :secp256r1)
        msg = :crypto.strong_rand_bytes(Enum.random(0..300))
        sig = :crypto.sign(:ecdsa, :sha256, msg, [priv, :secp256r1])
        <<4, x::binary-size(32), y::binary-size(32)>> = pub
        args = [bytes(pub), bytes(msg), bytes(sig), bytes(x), bytes(y)]

        assert run("return Bytes.verify(:ecdsa_p256, a0, a1, a2)", args) == {:ok, true}

        assert run(
                 "return Bytes.verify(:ecdsa_p256, {1: 2, -1: 1, -2: a3, -3: a4}, a1, a2)",
                 args
               ) ==
                 {:ok, true}
      end
    end

    test "also accepts the other half of a signature, as OpenSSL does" do
      # (r, s) and (r, n - s) are both valid, and WebAuthn doesn't ask for
      # the low one.
      n = 0xFFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551

      <<0x30, 0x45, 2, 0x20, r::binary-size(32), 2, 0x21, 0, s::binary-size(32)>> =
        @p256_signature.data

      s = :binary.decode_unsigned(s)
      flipped = :binary.encode_unsigned(n - s)
      sig = <<0x30, 0x44, 2, 0x20, r::binary, 2, 0x20, flipped::binary>>

      assert byte_size(flipped) == 32
      args = [@p256_spki, @message, bytes(sig)]
      assert run("return Bytes.verify(:ecdsa_p256, a0, a1, a2)", args) == {:ok, true}
    end

    test "rejects a tampered message or signature, and the wrong key" do
      code = "return Bytes.verify(:ecdsa_p256, a0, a1, a2)"
      sig = @p256_signature.data
      other = bytes(elem(:crypto.generate_key(:ecdh, :secp256r1), 0))

      for i <- [5, 20, 40, 60] do
        <<before::binary-size(^i), b, rest::binary>> = sig
        tampered = bytes(<<before::binary, Bitwise.bxor(b, 1), rest::binary>>)
        assert run(code, [@p256_spki, @message, tampered]) == {:ok, false}
      end

      assert run(code, [@p256_spki, @message, @p256_signature]) == {:ok, true}

      assert run(code, [@p256_spki, bytes("webauthn test messagf"), @p256_signature]) ==
               {:ok, false}

      assert run(code, [other, @message, @p256_signature]) == {:ok, false}
    end

    test "answers false, not an error, for a signature that isn't DER" do
      code = "return Bytes.verify(:ecdsa_p256, a0, a1, a2)"
      good = @p256_signature.data

      for bad <- [
            "",
            <<0>>,
            <<0x30, 2, 1, 2>>,
            <<0x30, 6, 2, 1, 0, 2, 1, 0>>,
            binary_part(good, 0, 10),
            good <> "x",
            :binary.copy(<<255>>, 70),
            # r and s as a fixed 64 bytes, as JWTs write them, isn't DER.
            :binary.copy(<<1>>, 64)
          ] do
        assert run(code, [@p256_spki, @message, bytes(bad)]) == {:ok, false}
      end
    end
  end

  describe "Bytes.verify keys" do
    @code "return Bytes.verify(:ecdsa_p256, a0, a1, a2)"

    defp bad_value(code, args), do: assert({:error, %{"kind" => "bad_value"}} = run(code, args))

    test "raise bad_value for bytes that aren't a P-256 key" do
      {x, y, point} = point(@p256_spki)
      args = fn key -> [key, @message, @p256_signature] end
      p = 0xFFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFF

      for key <- [
            bytes(""),
            # Without the 04 prefix, compressed, or with a byte too many.
            bytes(x <> y),
            bytes(<<2, x::binary>>),
            bytes(point.data <> <<0>>),
            bytes(<<5, x::binary, y::binary>>),
            # On no curve, and outside the field.
            bytes(<<4, 1::256, 2::256>>),
            bytes(<<4, x::binary, :binary.decode_unsigned(y) + 1::256>>),
            bytes(<<4, x::binary, :binary.decode_unsigned(y) + p::264>>),
            # An SPKI for another key type, and one cut short.
            @ed25519_spki,
            bytes(binary_part(@p256_spki.data, 0, 90))
          ] do
        bad_value(@code, args.(key))
      end
    end

    test "raise bad_value for bytes that aren't an Ed25519 key" do
      code = "return Bytes.verify(:ed25519, a0, a1, a2)"
      args = fn key -> [key, @message, @ed25519_signature] end
      raw = ed25519_x(@ed25519_spki.data)

      for key <- [
            bytes(""),
            bytes(binary_part(raw, 0, 31)),
            bytes(raw <> <<0>>),
            @p256_spki,
            bytes(binary_part(@ed25519_spki.data, 0, 43))
          ] do
        bad_value(code, args.(key))
      end
    end

    test "raise bad_value for a COSE key that isn't for the algorithm" do
      {x, y, _} = point(@p256_spki)
      ed = bytes(ed25519_x(@ed25519_spki.data))
      args = [bytes(x), bytes(y), ed, @message, @p256_signature, @ed25519_signature]
      p256 = fn key -> "return Bytes.verify(:ecdsa_p256, #{key}, a3, a4)" end
      ed25519 = fn key -> "return Bytes.verify(:ed25519, #{key}, a3, a5)" end

      for key <- [
            # An OKP key, the wrong curve, the wrong algorithm.
            "{1: 1, 3: -7, -1: 6, -2: a0, -3: a1}",
            "{1: 2, 3: -7, -1: 2, -2: a0, -3: a1}",
            "{1: 2, 3: -8, -1: 1, -2: a0, -3: a1}",
            # A missing coordinate, a short one, and one that isn't bytes.
            "{1: 2, 3: -7, -1: 1, -2: a0}",
            "{1: 2, 3: -7, -1: 1, -2: a0, -3: Bytes.slice(a1, 1, 32)}",
            "{1: 2, 3: -7, -1: 1, -2: a0, -3: 5}",
            "{}",
            # A point that isn't on the curve.
            "{1: 2, 3: -7, -1: 1, -2: a0, -3: a0}"
          ] do
        bad_value(p256.(key), args)
      end

      for key <- [
            "{1: 2, 3: -8, -1: 6, -2: a2}",
            "{1: 1, 3: -8, -1: 7, -2: a2}",
            "{1: 1, 3: -7, -1: 6, -2: a2}",
            "{1: 1, 3: -8, -1: 6}",
            "{1: 1, 3: -8, -1: 6, -2: Bytes.slice(a2, 1, 32)}",
            "{1: 1, 3: -8, -1: 6, -2: \"x\"}",
            "{1: 2, 3: -7, -1: 1, -2: a0, -3: a1}"
          ] do
        bad_value(ed25519.(key), args)
      end
    end

    test "raise type for a key of another type, and for an unknown algorithm" do
      args = [@p256_spki, @message, @p256_signature]

      for key <- ["1", "[1, 2]", ~s|"key"|, "nil", "(1, 2)"] do
        assert {:error, %{"kind" => "type"}} =
                 run("return Bytes.verify(:ecdsa_p256, #{key}, a1, a2)", args)
      end

      for alg <- [":rsa", ":ecdsa", ~s|"ed25519"|, "1"] do
        assert {:error, %{"kind" => "type"}} =
                 run("return Bytes.verify(#{alg}, a0, a1, a2)", args)
      end

      assert {:error, %{"kind" => "type"}} =
               run("return Bytes.verify(:ecdsa_p256, a0, 1, a2)", args)

      assert {:error, %{"kind" => "type"}} =
               run("return Bytes.verify(:ecdsa_p256, a0, a1, 1)", args)
    end
  end

  describe "Bytes.verify" do
    test "takes the message as a string too" do
      {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)
      sig = :crypto.sign(:eddsa, :none, "héllo", [priv, :ed25519])

      assert run(~s|return Bytes.verify(:ed25519, a0, "héllo", a1)|, [bytes(pub), bytes(sig)]) ==
               {:ok, true}
    end

    test "charges per call and per message byte" do
      call = fn alg, message ->
        {:ok, true, fuel} =
          TestRun.fuel(
            "fn main(k, m, s) { return Bytes.verify(:#{alg}, k, m, s) }",
            "main",
            message
          )

        fuel
      end

      {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)
      small = :crypto.strong_rand_bytes(0)
      big = :crypto.strong_rand_bytes(100_000)

      sign = fn m ->
        [bytes(pub), bytes(m), bytes(:crypto.sign(:eddsa, :none, m, [priv, :ed25519]))]
      end

      assert call.(:ed25519, sign.(big)) - call.(:ed25519, sign.(small)) ==
               Glebe.Cost.price("Bytes.hash", 100_000)

      assert call.(:ed25519, sign.(small)) >= Glebe.Cost.price("Bytes.verify ed25519", 1)

      {pub, priv} = :crypto.generate_key(:ecdh, :secp256r1)

      sign = fn m ->
        [bytes(pub), bytes(m), bytes(:crypto.sign(:ecdsa, :sha256, m, [priv, :secp256r1]))]
      end

      assert call.(:ecdsa_p256, sign.(small)) >= Glebe.Cost.price("Bytes.verify ecdsa_p256", 1)
    end

    test "runs out of fuel in a loop of verifications" do
      {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)
      sig = :crypto.sign(:eddsa, :none, "m", [priv, :ed25519])
      body = "for i in 0..1000 { Bytes.verify(:ed25519, a0, \"m\", a1) }"

      assert {:error, %{"kind" => "fuel"}} =
               TestRun.call(
                 "fn main(a0, a1) {\n#{body}\n}",
                 "main",
                 [bytes(pub), bytes(sig)],
                 1_000_000
               )
    end
  end

  describe "from Elixir" do
    test "public_key/2 reads SubjectPublicKeyInfo, and spki/2 gives it back" do
      assert {:ok, <<4, _::binary-size(64)>> = point} =
               Bytes.public_key(:ecdsa_p256, @p256_spki.data)

      assert Bytes.spki(:ecdsa_p256, point) == @p256_spki.data
      assert {:ok, ^point} = Bytes.public_key(:ecdsa_p256, point)

      assert {:ok, <<_::binary-size(32)>> = key} = Bytes.public_key(:ed25519, @ed25519_spki.data)
      assert Bytes.spki(:ed25519, key) == @ed25519_spki.data
    end

    test "public_key/2 refuses a point off the curve and a key of the wrong size" do
      {:ok, <<4, x::binary-size(32), y::unsigned-size(256)>>} =
        Bytes.public_key(:ecdsa_p256, @p256_spki.data)

      assert {:error, "a key whose point is on the curve P-256"} =
               Bytes.public_key(:ecdsa_p256, <<4, x::binary, y + 1::unsigned-size(256)>>)

      assert {:error, _} = Bytes.public_key(:ed25519, @p256_spki.data)
      assert {:error, _} = Bytes.public_key(:ecdsa_p256, "short")
    end

    test "verify/4 checks a signature and never raises" do
      {:ok, p256} = Bytes.public_key(:ecdsa_p256, @p256_spki.data)
      {:ok, ed} = Bytes.public_key(:ed25519, @ed25519_spki.data)

      assert Bytes.verify(:ecdsa_p256, p256, @message.data, @p256_signature.data)
      refute Bytes.verify(:ecdsa_p256, p256, "another message", @p256_signature.data)
      refute Bytes.verify(:ecdsa_p256, p256, @message.data, "not DER")
      assert Bytes.verify(:ed25519, ed, @message.data, @ed25519_signature.data)
      refute Bytes.verify(:ed25519, ed, @message.data, "short")
    end
  end
end
