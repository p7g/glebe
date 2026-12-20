defmodule Glebe.Builtins.Bytes do
  @moduledoc """
  Runs the `Bytes` functions inside a turn.

  A bytes value is `{:bytes, binary}`: a sequence of bytes that can't
  change, with no encoding. `len`, `at`, `slice`, `uint` and `from` of a
  string take constant time and copy nothing: a slice shares the bytes of
  the value it was cut from. The functions whose work grows with their
  input charge for it from `Glebe.Cost` first.

  The encodings and hashes are thin wrappers over Elixir's `Base` and
  OTP's `:crypto`, so a guest never pays interpreted fuel per byte for
  them. Decoding raises `bad_value` for text that isn't in the encoding.
  """

  import Glebe.Error, only: [raise_error: 2]
  alias Glebe.{Cost, Heap, Ops, Secret, Turn}

  @doc "Calls the `Bytes` function `name` with `args`."
  def call("len", [b]), do: len(b)
  def call("at", [b, i]), do: at(b, i)
  def call("slice", [b, from, to]), do: slice(b, from, to)

  def call("from", [s]) when is_binary(s), do: {:bytes, s}
  def call("from", [{:bytes, _} = b]), do: b

  def call("from", [{:obj, id} = v]) do
    heap = Turn.heap()
    if Heap.kind(heap, id) != :list, do: type_error("Bytes.from", "a string or a list", v)
    items = Heap.list_items(heap, id)
    Cost.charge("Bytes.from", length(items))

    Enum.each(items, fn
      c when is_integer(c) and c >= 0 and c <= 255 -> :ok
      c -> type_error("Bytes.from", "a list of integers from 0 to 255", c)
    end)

    {:bytes, :erlang.list_to_binary(items)}
  end

  def call("from", [v]), do: type_error("Bytes.from", "a string or a list", v)

  def call("to_string", [b]) do
    data = data!(b, "Bytes.to_string")
    Cost.charge("Bytes.to_string", byte_size(data))

    if utf8?(data),
      do: data,
      else: raise_error(:bad_value, "Bytes.to_string takes bytes that are UTF-8 text")
  end

  def call("to_list", [b]) do
    data = data!(b, "Bytes.to_list")
    Cost.charge("Bytes.to_list", byte_size(data))
    Turn.alloc(&Heap.new_list(&1, :binary.bin_to_list(data)))
  end

  def call("concat", [{:obj, id} = v]) do
    heap = Turn.heap()
    if Heap.kind(heap, id) != :list, do: type_error("Bytes.concat", "a list of bytes", v)
    parts = Enum.map(Heap.list_items(heap, id), &part!(&1, "Bytes.concat"))
    Cost.charge("Bytes.concat", parts |> Enum.map(&byte_size/1) |> Enum.sum())
    {:bytes, IO.iodata_to_binary(parts)}
  end

  def call("concat", [v]), do: type_error("Bytes.concat", "a list of bytes", v)

  def call("index_of", [b, part]), do: call("index_of", [b, part, 0])

  def call("index_of", [b, part, from]) do
    data = data!(b, "Bytes.index_of")
    part = part!(part, "Bytes.index_of")
    if part == "", do: raise_error(:type, "Bytes.index_of takes a non-empty pattern")
    n = byte_size(data)

    unless is_integer(from) and from >= 0 and from <= n do
      raise_error(:index, "Bytes.index_of starts at a position from 0 to #{n}")
    end

    # Charge for the bytes searched, which is known only afterwards. The
    # search can't cost more than the bytes the actor already holds, and a
    # loop that asks for each match in turn then pays for each byte once.
    case :binary.match(data, part, scope: {from, n - from}) do
      {at, _} ->
        Cost.charge("Bytes.index_of", at - from + byte_size(part))
        at

      :nomatch ->
        Cost.charge("Bytes.index_of", n - from)
        nil
    end
  end

  # Returns the bytes with byte i changed to itself xor byte i of the key,
  # the key repeating. A WebSocket masks its payload this way.
  def call("xor", [b, key]) do
    data = data!(b, "Bytes.xor")
    key = data!(key, "Bytes.xor")
    if key == "", do: raise_error(:type, "Bytes.xor takes a key of at least one byte")
    n = byte_size(data)
    Cost.charge("Bytes.xor", n)
    k = byte_size(key)
    pad = binary_part(:binary.copy(key, div(n, k) + 1), 0, n)
    {:bytes, :crypto.exor(data, pad)}
  end

  # Returns the unsigned integer that `size` bytes at `from` hold, most
  # significant byte first.
  def call("uint", [b, from, size]) do
    data = data!(b, "Bytes.uint")

    unless is_integer(size) and size >= 1 and size <= 8 do
      raise_error(:type, "Bytes.uint reads 1 to 8 bytes")
    end

    unless is_integer(from) and from >= 0 and from + size <= byte_size(data) do
      raise_error(:index, "Bytes.uint reads past the end of #{byte_size(data)} bytes")
    end

    <<_::binary-size(from), n::unsigned-big-size(size)-unit(8), _::binary>> = data
    n
  end

  def call("from_uint", [n, size]) do
    unless is_integer(size) and size >= 1 and size <= 8 do
      raise_error(:type, "Bytes.from_uint writes 1 to 8 bytes")
    end

    unless is_integer(n) and n >= 0 and n < Bitwise.bsl(1, 8 * size) do
      raise_error(:type, "Bytes.from_uint takes an integer from 0 that fits in #{size} bytes")
    end

    {:bytes, <<n::unsigned-big-size(size)-unit(8)>>}
  end

  def call("is_utf8", [b]) do
    data = part!(b, "Bytes.is_utf8")
    Cost.charge("Bytes.is_utf8", byte_size(data))
    utf8?(data)
  end

  def call("to_hex", [b]) do
    data = part!(b, "Bytes.to_hex")
    Cost.charge("Bytes.to_hex", byte_size(data))
    Base.encode16(data, case: :lower)
  end

  def call("from_hex", [s]) do
    s = string!(s, "Bytes.from_hex")
    Cost.charge("Bytes.from_hex", byte_size(s))
    decoded(Base.decode16(s, case: :mixed), "Bytes.from_hex", "hexadecimal digits in pairs")
  end

  def call("to_base64", [b]) do
    data = part!(b, "Bytes.to_base64")
    Cost.charge("Bytes.to_base64", byte_size(data))
    Base.encode64(data)
  end

  def call("from_base64", [s]) do
    s = string!(s, "Bytes.from_base64")
    Cost.charge("Bytes.from_base64", byte_size(s))
    decoded(Base.decode64(s, padding: false), "Bytes.from_base64", "base64")
  end

  def call("to_base64url", [b]) do
    data = part!(b, "Bytes.to_base64url")
    Cost.charge("Bytes.to_base64", byte_size(data))
    Base.url_encode64(data, padding: false)
  end

  def call("from_base64url", [s]) do
    s = string!(s, "Bytes.from_base64url")
    Cost.charge("Bytes.from_base64", byte_size(s))
    decoded(Base.url_decode64(s, padding: false), "Bytes.from_base64url", "base64url")
  end

  def call("hash", [alg, b]) do
    alg = algorithm!(alg, "Bytes.hash")
    data = part!(b, "Bytes.hash")
    Cost.charge("Bytes.hash", byte_size(data))
    Cost.charge("digest", 1)
    {:bytes, :crypto.hash(alg, data)}
  end

  def call("hmac", [alg, key, b]) do
    {:bytes, hmac(alg, key, b, :sign, "Bytes.hmac")}
  end

  def call("hmac_verify", [alg, key, b, mac]) do
    expected = hmac(alg, key, b, :verify, "Bytes.hmac_verify")
    mac = part!(mac, "Bytes.hmac_verify")
    # Compare in constant time, so the time taken shows nothing about how
    # many leading bytes of `mac` are right. A MAC's length is public, so
    # a wrong length returns false at once.
    byte_size(mac) == byte_size(expected) and :crypto.hash_equals(mac, expected)
  end

  # Returns whether `signature` is `alg`'s signature of `message` under
  # `key`. A key that doesn't hold a public key of `alg` raises
  # `bad_value`; a signature that isn't one, or isn't this key's, is just
  # false.
  def call("verify", [alg, key, message, signature]) do
    alg = signature_algorithm!(alg)
    key = public_key!(alg, key)
    message = part!(message, "Bytes.verify")
    signature = part!(signature, "Bytes.verify")
    Cost.charge("Bytes.verify #{alg}", 1)
    Cost.charge("Bytes.hash", byte_size(message))
    verified(alg, key, message, signature)
  end

  # :crypto answers false for a signature it can't read, and raises for
  # a key it can't use, which `public_key!/2` has already checked. Catch
  # a raise anyway, since a signature that isn't a signature mustn't
  # fail the turn.
  defp verified(:ecdsa_p256, point, message, signature) do
    :crypto.verify(:ecdsa, :sha256, message, signature, [point, :secp256r1])
  catch
    :error, _ -> false
  end

  defp verified(:ed25519, point, message, signature) do
    :crypto.verify(:eddsa, :none, message, signature, [point, :ed25519])
  catch
    :error, _ -> false
  end

  @doc """
  Returns whether `data` is UTF-8 text, as `String.valid?/1` does: no
  surrogates, no overlong forms, nothing past U+10FFFF.
  """
  def utf8?(data) do
    # The :unicode BIF checks about ten times as fast as String.valid?/1,
    # and returns `data` itself when it is valid.
    is_binary(:unicode.characters_to_binary(data, :utf8, :utf8))
  end

  @doc false
  def len(b), do: byte_size(data!(b, "Bytes.len"))

  @doc false
  def at({:bytes, data}, i) when is_integer(i) and i >= 0 and i < byte_size(data),
    do: :binary.at(data, i)

  def at(b, i) do
    data = data!(b, "Bytes.at")
    :binary.at(data, Heap.index!(i, byte_size(data), "bytes"))
  end

  @doc false
  # Clamps both positions to the bytes, with negative ones counting from
  # the end, as `List.slice` does.
  def slice(b, from, to) when is_integer(from) and is_integer(to) do
    data = data!(b, "Bytes.slice")
    n = byte_size(data)
    a = clamp(from, n)
    z = clamp(to, n)
    {:bytes, if(z > a, do: binary_part(data, a, z - a), else: "")}
  end

  def slice(_b, from, to),
    do: type_error("Bytes.slice", "integer positions", if(is_integer(from), do: to, else: from))

  defp clamp(i, n), do: if(i < 0, do: i + n, else: i) |> max(0) |> min(n)

  defp data!({:bytes, data}, _name), do: data
  defp data!(v, name), do: type_error(name, "bytes", v)

  defp string!(s, _name) when is_binary(s), do: s
  defp string!(v, name), do: type_error(name, "a string", v)

  defp decoded({:ok, data}, _name, _what), do: {:bytes, data}

  defp decoded(:error, name, what),
    do: raise_error(:bad_value, "#{name} takes text that is #{what}")

  @algorithms %{"sha1" => :sha, "sha256" => :sha256, "sha512" => :sha512}

  defp algorithm!({:sym, name} = alg, fun) do
    case Map.fetch(@algorithms, name) do
      {:ok, alg} -> alg
      :error -> type_error(fun, "the algorithm :sha1, :sha256 or :sha512", alg)
    end
  end

  defp algorithm!(alg, fun), do: type_error(fun, "the algorithm :sha1, :sha256 or :sha512", alg)

  @signature_algorithms %{"ecdsa_p256" => :ecdsa_p256, "ed25519" => :ed25519}

  defp signature_algorithm!({:sym, name} = alg) do
    case Map.fetch(@signature_algorithms, name) do
      {:ok, alg} -> alg
      :error -> type_error("Bytes.verify", "the algorithm :ecdsa_p256 or :ed25519", alg)
    end
  end

  defp signature_algorithm!(alg),
    do: type_error("Bytes.verify", "the algorithm :ecdsa_p256 or :ed25519", alg)

  # The DER header of a SubjectPublicKeyInfo holding a P-256 point or an
  # Ed25519 key, which is all that precedes the key itself.
  @p256_spki Base.decode16!("3059301306072A8648CE3D020106082A8648CE3D030107034200")
  @ed25519_spki Base.decode16!("302A300506032B6570032100")

  # P-256's field prime and the constant of its curve, y^2 = x^3 - 3x + b.
  @p256_p 0xFFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFF
  @p256_b 0x5AC635D8AA3A93E7B3EBBD55769886BC651D06B0CC53B0F63BCE3C3E27D2604B

  # COSE's labels (RFC 9053): kty, alg, and the curve, x and y parameters,
  # with the values of P-256 and Ed25519.
  @cose_kty 1
  @cose_alg 3
  @cose_crv -1
  @cose_x -2
  @cose_y -3

  # Returns the public key in the form `:crypto` takes: for P-256 the
  # uncompressed point, for Ed25519 the 32 bytes. `key` is that already,
  # a SubjectPublicKeyInfo (what a browser's `getPublicKey()` gives), or
  # a COSE key as a map with integer keys. Raises `bad_value` for anything
  # else, and for a P-256 point that isn't on the curve.
  defp public_key!(alg, key) do
    case key do
      {:bytes, data} -> raw_key(alg, data)
      {:obj, id} -> cose_key(alg, id)
      _ -> type_error("Bytes.verify", "a key as bytes or a COSE key map", key)
    end
  end

  defp raw_key(:ecdsa_p256, <<@p256_spki, point::binary-size(65)>>),
    do: raw_key(:ecdsa_p256, point)

  defp raw_key(:ed25519, <<@ed25519_spki, point::binary-size(32)>>), do: point

  defp raw_key(:ecdsa_p256, <<4, x::unsigned-size(256), y::unsigned-size(256)>> = point) do
    if on_p256?(x, y),
      do: point,
      else: raise_error(:bad_value, "Bytes.verify takes a key whose point is on the curve P-256")
  end

  defp raw_key(:ed25519, point) when byte_size(point) == 32, do: point

  defp raw_key(:ecdsa_p256, _),
    do:
      raise_error(
        :bad_value,
        "Bytes.verify takes a P-256 key as 65 bytes, 04 and the point's x and y, or as SubjectPublicKeyInfo"
      )

  defp raw_key(:ed25519, _),
    do:
      raise_error(
        :bad_value,
        "Bytes.verify takes an Ed25519 key as 32 bytes or as SubjectPublicKeyInfo"
      )

  defp on_p256?(x, y) when x < @p256_p and y < @p256_p,
    do: rem(y * y - (x * x * x - 3 * x + @p256_b), @p256_p) == 0

  defp on_p256?(_x, _y), do: false

  # Reads a COSE key from the map `id`, whose `alg` entry, when present,
  # must be the one asked for.
  defp cose_key(alg, id) do
    heap = Turn.heap()

    if Heap.kind(heap, id) != :map,
      do: type_error("Bytes.verify", "a key as bytes or a COSE key map", {:obj, id})

    field = fn label ->
      case Heap.map_fetch(heap, id, label) do
        {:ok, value} -> value
        :error -> nil
      end
    end

    {kty, crv, cose_alg} =
      case alg do
        :ecdsa_p256 -> {2, 1, -7}
        :ed25519 -> {1, 6, -8}
      end

    ok =
      field.(@cose_kty) == kty and field.(@cose_crv) == crv and
        field.(@cose_alg) in [nil, cose_alg]

    unless ok do
      raise_error(
        :bad_value,
        "Bytes.verify takes a COSE key with kty #{kty}, crv #{crv} and alg #{cose_alg} for #{alg}"
      )
    end

    case alg do
      :ecdsa_p256 ->
        with {:bytes, <<_::binary-size(32)>> = x} <- field.(@cose_x),
             {:bytes, <<_::binary-size(32)>> = y} <- field.(@cose_y) do
          raw_key(:ecdsa_p256, <<4, x::binary, y::binary>>)
        else
          _ ->
            raise_error(:bad_value, "Bytes.verify takes a COSE key with x and y as 32 bytes each")
        end

      :ed25519 ->
        case field.(@cose_x) do
          {:bytes, <<_::binary-size(32)>> = x} -> x
          _ -> raise_error(:bad_value, "Bytes.verify takes a COSE key with x as 32 bytes")
        end
    end
  end

  # Returns the HMAC of `b` under `key`, a secret's value only when its
  # record allows `use`.
  defp hmac(alg, key, b, use, name) do
    alg = algorithm!(alg, name)
    {key, key_bytes} = hmac_key!(key, alg, use, name)
    data = part!(b, name)
    Cost.charge("Bytes.hash", key_bytes + byte_size(data))
    # An HMAC hashes the key and the data in an inner hash, then the key
    # and the inner digest in an outer one.
    Cost.charge("digest", 3)
    :crypto.mac(:hmac, alg, key, data)
  end

  # Returns the key and the number of bytes to charge for it. Charge a
  # secret as one block of the hash, whatever its length, because the
  # fuel a turn spends would otherwise show the secret's length.
  defp hmac_key!({:secret, secret}, alg, use, name) do
    case Secret.hmac_key(secret, use) do
      {:ok, value} -> {value, if(alg == :sha512, do: 128, else: 64)}
      {:error, message} -> raise_error(:type, "#{name} can't use this key: #{message}")
    end
  end

  defp hmac_key!(key, _alg, _use, name) do
    key = part!(key, name)
    {key, byte_size(key)}
  end

  # Returns the binary of a bytes value or a string.
  defp part!({:bytes, data}, _name), do: data
  defp part!(s, _name) when is_binary(s), do: s
  defp part!(v, name), do: type_error(name, "bytes or a string", v)

  defp type_error(name, takes, got),
    do: raise_error(:type, "#{name} takes #{takes}, not #{Ops.describe(got, Turn.heap())}")
end
