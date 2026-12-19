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

`Bytes.from(string)`, `Bytes.slice`, `Bytes.len`, `Bytes.at` and
`Bytes.uint` take the same time whatever the size: they don't copy. A
slice shares the bytes of the value it was cut from, so it costs no
memory of its own while the larger value is alive.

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

The prices are in `Glebe.Cost`, per byte or per element, measured by
`bench/micro.exs`.
