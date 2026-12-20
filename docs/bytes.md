# Bytes

A Glebe string always holds UTF-8 text. A bytes value holds any
sequence of bytes: what a socket delivered, a file of unknown content,
a hash, random data. Like a string, it can't change, and every
function that seems to change one returns a new value.

```js
let frame = Bytes.from([0x81, 0x05])   // from a list of integers 0 to 255
let text = Bytes.from("héllo")         // from a string's UTF-8 bytes
frame[0]                               // 129: one byte, as an integer
frame[-1]                              // 5
Bytes.len(text)                        // 6
Bytes.to_string(text)                  // "héllo"
```

## Values

- `type(b)` is `"bytes"`.
- `b[i]` returns byte `i` as an integer from 0 to 255. A negative `i`
  counts from the end. An index out of range raises `index`. `b[i] = x`
  raises `type`.
- `a + b` joins two bytes values. Bytes and a string don't join: convert
  one of them first.
- `a == b` compares the bytes. A bytes value is never `==` to a string,
  even one with the same bytes.
- `<`, `<=`, `>` and `>=` order bytes values byte by byte, with a prefix
  before any longer value it starts.
- `for byte in b { ... }` runs once for each byte, as an integer. It
  reads the bytes as they were when the loop started.
- An empty bytes value counts as false in a condition.
- Bytes can be map keys, and `Map.get(m, Bytes.from("k"))` finds what
  `m[Bytes.from([107])]` stored.
- `string(b)` and `inspect(b)` show the length and up to the first 32
  bytes in hexadecimal: `<bytes 2: 6162>`.
- `JSON.encode` refuses bytes, since JSON has no bytes type.
- Bytes sent to another actor cross as one value, without copying the
  bytes, unless the value was cut from a larger one (see below).

## The Bytes module

Positions count bytes. A function that takes "bytes or a string" reads a
string's UTF-8 bytes.

| Function | Returns |
| --- | --- |
| `Bytes.from(v)` | bytes from a string, or from a list of integers 0 to 255. Raises `type` for anything else. Given bytes, returns them. |
| `Bytes.len(b)` | the number of bytes. |
| `Bytes.at(b, i)` | byte `i`, as `b[i]` does. |
| `Bytes.slice(b, from, to)` | the bytes from `from` up to but not including `to`. Negative positions count from the end, and both are clamped to the bytes, as `List.slice` does. |
| `Bytes.to_string(b)` | the bytes as a string. Raises `bad_value` when they aren't UTF-8. |
| `Bytes.to_list(b)` | a list of the bytes as integers. |
| `Bytes.concat(parts)` | one bytes value from a list of bytes and strings. |
| `Bytes.index_of(b, part)` | the position of the first `part`, bytes or a string, or nil. |
| `Bytes.index_of(b, part, from)` | the same, searching from position `from`. |
| `Bytes.xor(b, key)` | `b` with each byte xor'd with the matching byte of `key`, repeated as needed. A WebSocket masks a payload this way. |
| `Bytes.uint(b, from, size)` | the unsigned integer in the `size` bytes at `from`, most significant byte first. `size` is 1 to 8. |
| `Bytes.from_uint(n, size)` | `n` as `size` bytes, most significant byte first. Raises `type` when it doesn't fit. |

| `Bytes.is_utf8(b)` | whether the bytes are UTF-8 text, so `Bytes.to_string` won't raise. |
| `Bytes.to_hex(b)` | the bytes as lowercase hexadecimal text. |
| `Bytes.from_hex(text)` | the bytes the hexadecimal `text` spells, in either case. |
| `Bytes.to_base64(b)` | the bytes in base64, padded with `=`. |
| `Bytes.from_base64(text)` | the bytes the base64 `text` spells, padded or not. |
| `Bytes.to_base64url(b)` | the bytes in the URL-safe base64 alphabet, without padding, as JWTs use. |
| `Bytes.from_base64url(text)` | the bytes the URL-safe base64 `text` spells, padded or not. |
| `Bytes.hash(alg, b)` | the digest of `b` as bytes. `alg` is `:sha1`, `:sha256` or `:sha512`. |
| `Bytes.hmac(alg, key, b)` | the HMAC of `b` under `key` as bytes, with `alg` as for `hash`. |
| `Bytes.verify(alg, key, message, signature)` | whether `signature` is `alg`'s signature of `message` under the public key `key`. `alg` is `:ecdsa_p256` (ECDSA on P-256 with SHA-256) or `:ed25519`. See "Signatures". |
| `Bytes.hmac_verify(alg, key, b, mac)` | whether `mac` is the HMAC of `b` under `key`, compared in constant time. |

The decoding functions raise `bad_value` for text that isn't in their
encoding. The encoding and hashing functions take bytes or a string.

`key` may also be a secret from `glebe/secrets` whose record allows
that use: `"verify"` for `Bytes.hmac_verify`, `"sign"` for both. Any
other secret raises `type` in both. `glebe/secrets` documents secrets.

A secret counts as one block of the hash (64 bytes, or 128 for
`:sha512`) in the fuel charged, whatever its length.

A WebSocket client's handshake, for example, checks the server's
`Sec-WebSocket-Accept` header like this:

```js
let guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
let expected = Bytes.to_base64(Bytes.hash(:sha1, key + guid))
```

`Bytes.from(string)`, `Bytes.slice`, `Bytes.len`, `Bytes.at` and
`Bytes.uint` take the same time whatever the size: they don't copy. A
slice shares the bytes of the value it was cut from, so it costs no
memory of its own while the larger value is alive.

## Signatures

`Bytes.verify(alg, key, message, signature)` checks a signature with a
public key, for the passkeys (WebAuthn) and signed messages a host
receives. It returns `true` or `false`, and raises only for a key or an
argument of the wrong kind:

- A `signature` that isn't a signature, whatever its length or content,
  gives `false`: a wrong length, DER that doesn't parse, or the right
  form made for another message or key.
- A `key` that isn't a public key of `alg` raises `bad_value`, including
  a P-256 point that isn't on the curve. An argument of the wrong type
  (a number for a key, an unknown `alg`) raises `type`.
- `message` and `signature` are bytes or strings.

`:ecdsa_p256` takes the signature as DER, `SEQUENCE { r, s }`, which is
how WebAuthn writes it, and hashes `message` with SHA-256. It accepts
both signatures `(r, s)` and `(r, n - s)` for one message, since
WebAuthn doesn't ask for the low `s`. `:ed25519` takes the 64 bytes of
RFC 8032 and hashes nothing first (it is the "pure" Ed25519).

A `key` is one of:

| `alg` | Bytes | COSE key (a map) |
| --- | --- | --- |
| `:ecdsa_p256` | the 65-byte point `04 \|\| x \|\| y`, or the 91-byte `SubjectPublicKeyInfo` DER a browser's `getPublicKey()` returns | `{1: 2, 3: -7, -1: 1, -2: x, -3: y}` |
| `:ed25519` | the 32 bytes, or the 44-byte `SubjectPublicKeyInfo` | `{1: 1, 3: -8, -1: 6, -2: x}` |

A COSE key is the map a WebAuthn credential's public key decodes to
(RFC 9053), with integer keys and bytes values: `1` is the key type,
`3` the algorithm, `-1` the curve, and `-2` and `-3` the coordinates, 32
bytes each. Entries `1` and `-1` must match `alg`, and `3` must either
match or be missing; other entries are ignored. The host takes the
decoded map rather than CBOR bytes, so no CBOR decoder is built in. A
guest that checks a passkey registration decodes CBOR to read the
credential's `authData` anyway, and passes the map it finds there.

```js
// `key` is the decoded COSE key stored when the passkey was registered.
let signed = authenticator_data + Bytes.hash(:sha256, client_data_json)
if Bytes.verify(:ecdsa_p256, key, signed, signature) { ... }
```

A call costs about 3,600 fuel for P-256 and 3,350 for Ed25519, plus 0.1
per byte of `message`, so one turn's default budget covers some 280
verifications.

## The URL module

These read and write the text of URLs and HTML forms.

| Function | Returns |
| --- | --- |
| `URL.encode(s)` | `s` with every byte except the letters, digits, `-`, `.`, `_` and `~` written as `%` and two hexadecimal digits, so it can go in a path segment or a query value. Takes a string or bytes. |
| `URL.decode(s)` | `s` with each `%` escape decoded. A `+` stays a `+`. |
| `URL.encode_form(fields)` | an `application/x-www-form-urlencoded` body or query string, `name=value` pairs joined by `&`, with spaces as `+`. `fields` is a map with string keys and values, or a list of `(name, value)` tuples. |
| `URL.decode_form(s)` | the fields of a form body or query string, as a list of `(name, value)` tuples in order. A `+` is a space, a field without `=` has the value `""`, and a name may repeat. |

The decoding functions raise `bad_value` for a `%` that isn't followed
by two hexadecimal digits, and for an escape whose bytes aren't UTF-8.

## Bitwise integer functions

`Int.and(a, b)`, `Int.or(a, b)`, `Int.xor(a, b)`, `Int.shl(a, n)` and
`Int.shr(a, n)` work on integers as two's complement with as many sign
bits as needed, so `Int.and(-1, 255)` is 255 and `Int.shr(-8, 1)` is -4.
A shift count is 0 or more. A shift left that would pass the integer
limit of 1,024 bits raises `arithmetic`.

## Where bytes come from

- `Random.bytes(random, n)` returns `n` random bytes.
- `Files.read_bytes(files, name, offset, count)` returns `(bytes, next)`.
  `Files.write` and `Files.append` take bytes or a string.
- `Http.request(http, req)` returns the body as bytes when `req` has
  `"bytes": true`, and takes bytes as `req["body"]`.
- A connection from `Socket.connect` (`glebe/socket`, over
  `Glebe.Socket`) delivers what it reads as bytes, one chunk at a time
  in `(:socket_data, conn, bytes)` messages, and `Socket.write` takes
  bytes, a string, or a list of them. Each byte written or delivered
  costs a tenth of a unit of fuel. `glebe/websocket` is a WebSocket
  client written in Glebe on top of it: a masked 64 KB message sent and
  echoed back costs about 26,000 fuel in all.
- A `Glebe.Listener` hands each request's body to guest code as bytes,
  and a response's body may be bytes.
- A host's native actor can return bytes as `%Glebe.Bytes{}` (see the
  module `Glebe.Bytes`).

## Cost

A loop in Glebe that handles one byte per pass costs about 16 fuel per
byte with bytes, against 47 with a list of integers, so a turn's default
budget of 1,000,000 fuel covers about 60 KB. The Bytes functions cost a
fraction of a unit of fuel per byte. Prefer one of them, where it does
the job, to a loop:

- Find a delimiter with `Bytes.index_of`, not by comparing each byte.
- Read a length field with `Bytes.uint`, and write one with
  `Bytes.from_uint`.
- Mask or unmask a WebSocket payload with `Bytes.xor`.
- Build a message with `Bytes.concat` of its parts, not with `+` in a
  loop, which copies the whole value each time.
- Decode a form body with `URL.decode_form`, which costs about 1 fuel
  per byte and 111 per field. A 16 KB form decoded by a loop in Glebe
  costs 275,508 fuel; `URL.decode_form` costs 18,010.
- Read a string one character at a time from `String.codes(s)`, or one
  byte at a time from `Bytes.from(s)`, not with `String.slice(s, i, i + 1)`.
  `String.slice` walks the string from its start to `to` on each call,
  so that loop costs time and fuel that grow with the square of the
  string's length.

Some byte work has no built-in yet: compression, constant-time
comparison of secrets, character encodings other than UTF-8, and UTF-8
decoding that stops before a character cut off at the end of a read
(`Files.read` does that for files).

The prices are in `Glebe.Cost`, per byte or per element, measured by
`bench/micro.exs`.
