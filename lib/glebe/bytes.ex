defmodule Glebe.Bytes do
  @moduledoc """
  A Glebe bytes value as Elixir sees it: `data` is a binary of any bytes.

  A Glebe string is always UTF-8, so `Glebe.Value.from_elixir/2` refuses
  a binary that isn't. A native actor that reads a socket, or a file or
  response of unknown content, replies with `%Glebe.Bytes{data: binary}`
  instead, and guest code gets a bytes value. A bytes value the guest
  sends arrives as `%Glebe.Bytes{}` the same way.

  The binary crosses in both directions without a copy, except that a
  binary cut from a larger one is copied to its own bytes when it leaves
  an actor (see `Glebe.Value.pack/4`).
  """

  @typedoc "A bytes value."
  @type t :: %__MODULE__{data: binary}

  defstruct data: ""

  @typedoc "A signature algorithm: ECDSA over P-256 with SHA-256, or Ed25519."
  @type signature_algorithm :: :ecdsa_p256 | :ed25519

  # The DER header of a SubjectPublicKeyInfo holding a P-256 point or an
  # Ed25519 key, which is all that precedes the key itself.
  @p256_spki Base.decode16!("3059301306072A8648CE3D020106082A8648CE3D030107034200")
  @ed25519_spki Base.decode16!("302A300506032B6570032100")

  # P-256's field prime and the constant of its curve, y^2 = x^3 - 3x + b.
  @p256_p 0xFFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFF
  @p256_b 0x5AC635D8AA3A93E7B3EBBD55769886BC651D06B0CC53B0F63BCE3C3E27D2604B

  @doc """
  Returns `{:ok, key}`, the public key `data` of `alg` in the form
  `verify/4` takes: for P-256 the uncompressed point (65 bytes, the first
  4), for Ed25519 the 32 bytes. `data` is that form already or a
  SubjectPublicKeyInfo, which a browser's `getPublicKey()` gives.

  Returns `{:error, message}` for anything else, and for a P-256 point
  that isn't on the curve. The message completes "takes ...", such as
  "an Ed25519 key as 32 bytes or as SubjectPublicKeyInfo".
  """
  @spec public_key(signature_algorithm, binary) :: {:ok, binary} | {:error, String.t()}
  def public_key(:ecdsa_p256, <<@p256_spki, point::binary-size(65)>>),
    do: public_key(:ecdsa_p256, point)

  def public_key(:ed25519, <<@ed25519_spki, point::binary-size(32)>>), do: {:ok, point}

  def public_key(:ecdsa_p256, <<4, x::unsigned-size(256), y::unsigned-size(256)>> = point) do
    if on_p256?(x, y),
      do: {:ok, point},
      else: {:error, "a key whose point is on the curve P-256"}
  end

  def public_key(:ed25519, point) when byte_size(point) == 32, do: {:ok, point}

  def public_key(:ecdsa_p256, _),
    do:
      {:error, "a P-256 key as 65 bytes, 04 and the point's x and y, or as SubjectPublicKeyInfo"}

  def public_key(:ed25519, _),
    do: {:error, "an Ed25519 key as 32 bytes or as SubjectPublicKeyInfo"}

  @doc """
  Returns the SubjectPublicKeyInfo, in DER, of `key`, a public key of
  `alg` as `public_key/2` returns it. The same key always gives the same
  bytes, so a hash of them names the key.
  """
  @spec spki(signature_algorithm, binary) :: binary
  def spki(:ecdsa_p256, <<4, _::binary-size(64)>> = key), do: @p256_spki <> key
  def spki(:ed25519, <<_::binary-size(32)>> = key), do: @ed25519_spki <> key

  @doc """
  Returns whether `signature` is `alg`'s signature of `message` under
  `key`, a public key as `public_key/2` returns it. A P-256 signature is
  DER-encoded, as WebAuthn gives it. A signature that isn't one, or isn't
  this key's, returns false; this never raises.
  """
  @spec verify(signature_algorithm, binary, binary, binary) :: boolean
  # :crypto answers false for a signature it can't read, and raises for
  # a key it can't use, which `public_key/2` has already checked. Catch
  # a raise anyway, since a signature that isn't a signature mustn't
  # fail the caller.
  def verify(:ecdsa_p256, key, message, signature) do
    :crypto.verify(:ecdsa, :sha256, message, signature, [key, :secp256r1])
  catch
    :error, _ -> false
  end

  def verify(:ed25519, key, message, signature) do
    :crypto.verify(:eddsa, :none, message, signature, [key, :ed25519])
  catch
    :error, _ -> false
  end

  defp on_p256?(x, y) when x < @p256_p and y < @p256_p,
    do: rem(y * y - (x * x * x - 3 * x + @p256_b), @p256_p) == 0

  defp on_p256?(_x, _y), do: false
end
