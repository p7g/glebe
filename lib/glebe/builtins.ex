defmodule Glebe.Builtins do
  @moduledoc """
  The names Glebe provides without an import: global functions, and
  modules of functions on built-in types.

  Each function is declared once below, as its signature and its doc
  comment. A signature such as `"index_of(b, part, from?)"` gives the
  name and the parameters, and a parameter that ends in `?` may be left
  out. Optional parameters come last. A function's arities, the argument
  counts it accepts, follow from its signature.

  Each module, and the global functions as a group, also has a doc for
  what its functions share. `source/1` renders a module's declarations
  as Glebe-shaped text, which guest code reads with
  `Registry.source(registry, "glebe/builtins/bytes")`.
  """

  @globals {
    """
    `spawn`, `spawn_at`, `call`, `send`, `monitor`, `revocable`,
    `narrow`, `eval` and `exit` act on other actors, so a migration
    can't use them, even through a function it calls: there they raise
    `upgrade_failed`.

    A message is a tuple whose first element is a symbol naming the
    handler, such as `(:add, title)` or `(:run,)`. A message and its
    reply are copied as they leave an actor, and references in them
    keep naming the same actor. A message that holds more values than
    the actor's message limit, or a list or map that contains itself,
    raises `bad_value`.

    A built-in function is a value too: `List.map(xs, string)` passes
    `string` as the function.
    """,
    [
      {"spawn(definition, limits?)",
       """
       Starts an actor from `definition`, owned by the running actor, and
       returns `(ref, control)`: a reference to the actor and its control
       capability. Runs no handler: setup is a handler, by convention
       `initialize`, that the spawner calls next. The actor gets its
       owner's limits, lowered by `limits`, a map with any of "fuel",
       "memory" and "actors", each a positive integer. Raises `limits`
       when a value is larger than the owner's, or when the spawn would
       put the actor tree past its limit of live actors, and `type` for
       any other key or value.

       The control capability takes `(:stop,)`, which ends the actor and
       its children, `(:limits, limits)`, which changes its limits up to
       its owner's, and `(:upgrade, params)`, which moves it to the
       registered version of its definition.
       """},
      {"spawn_at(place, definition, limits?)",
       """
       Raises `internal` on every call: no runtime implements it yet.
       """},
      {"call(ref, msg, seconds?)",
       """
       Sends `msg` to the actor `ref` reaches, waits for its handler to
       return, and returns what the handler returned. Raises what the
       handler raised. Waits at most `seconds`, a positive number, and
       never past the running turn's own deadline. The actor handles no
       other message while it waits.

       Raises `timeout` when the deadline passes first; the handler's
       work may still finish. Raises `deadlock` when the call closes a
       cycle of actors waiting on each other, or when an actor calls
       itself. Raises `revoked` through a revoked reference, `no_handler`
       when the actor has no handler for `msg` or `ref` doesn't reach it,
       `stopped` when the actor has ended, and `type` when `ref` isn't a
       reference or `msg` isn't a message.
       """},
      {"send(ref, msg, on_error)",
       """
       Sends `msg` to the actor `ref` reaches and returns nil without
       waiting. When the handler fails, or `msg` can't be delivered, the
       running actor later gets the message `on_error` with the error
       appended: `send(store, (:put, k, v), (:save_failed, k))` brings
       back `(:save_failed, k, error)`. When `on_error` is nil, the error
       goes to the host instead. Raises `type` when `ref` isn't a
       reference or `msg` or `on_error` isn't a message.
       """},
      {"monitor(ref, msg)",
       """
       Sends `msg` to the running actor, as a send with no `on_error`,
       when the actor `ref` reaches ends or can't be reached. Returns nil.
       The monitor is removed if the turn fails. The handler `msg` names
       may take one more argument than `msg` has, and then gets, last, an
       error map whose "kind" is "memory" when the actor passed its
       memory limit, "cpu" when a turn ran too long, "stopped" when it
       called `exit()`, got `(:stop,)`, lost its owner or was already
       gone, "disconnected" when its node can't be reached, and
       "internal" for any other failure.
       """},
      {"revocable(ref)",
       """
       Returns `(r, revoker)`: `r` reaches the same actor as `ref` until
       `call(revoker, (:revoke,))`. From then on every message through
       `r`, or through a reference made from it, raises `revoked`. Raises
       `type` when `ref` is a revoker.
       """},
      {"narrow(ref, names)",
       """
       Returns a reference to the same actor as `ref` that reaches only
       the handlers named in `names`, a list of 1 to 64 symbols such as
       `[:get]`. A message through it for any other handler raises
       `no_handler`, and so does one through a reference made from it.
       Revoking `ref` revokes it too. Raises `type` when `ref` is a
       control capability or a revoker, when `names` isn't such a list,
       or when `ref` is already narrowed and doesn't reach one of
       `names`: narrowing never widens.
       """},
      {"describe(value)",
       """
       Returns a map that describes the definition `value`, or the
       definition of the actor the reference `value` reaches, without
       running it. The map has "name", "module" (the path of the module
       that defines it), "doc" (its doc comment, or nil) and "handlers",
       a list with a map per handler in source order, each with "name",
       "params" (a list of names) and "doc". Handlers whose names start
       with an underscore are left out, and so are those a narrowed
       reference doesn't reach. Raises `revoked` for a revoked reference,
       `stopped` for an actor that has ended, and `type` for any other
       value.
       """},
      {"bindings()",
       """
       Returns a map from the name of each local variable in scope to a
       map with its value's "type", as `type` returns it. A reference's
       map also has "definition", its definition's name, or nil when the
       actor has ended or the reference was revoked. Raises `type` when
       called through a variable rather than by name.
       """},
      {"eval(source, bindings)",
       """
       Runs `source`, a block of statements, and returns the value of its
       last statement when that is an expression, or the value it
       `return`s. Its free names are the keys of the map `bindings`,
       lowercase names, bound to their values. It may start with imports
       of `glebe/` modules and of the modules registered when it runs.
       It runs in the caller's turn, on the caller's fuel and memory, and
       has no `this`. Raises `eval` for source that doesn't parse or
       check, with each problem and its position in the message, and for
       a call of `exit`. Raises `type` when `source` isn't a string or
       `bindings` isn't such a map. Charges fuel per byte of `source`
       and of each registered module it imports, but only a tenth of a
       unit per byte between the quotes of a string literal.
       """},
      {"exit()",
       """
       Ends the running actor once the turn returns. Returns nil. Raises
       `eval` in code run by `eval`.
       """},
      {"copy(value)",
       """
       Returns a deep copy of `value`: each list and map inside it is
       new, with the same sharing and cycles among them as in `value`.
       Returns any other value as it is, since it can't change. Charges
       per element copied.
       """},
      {"type(value)",
       """
       Returns the name of `value`'s type: "nil", "bool", "int", "float",
       "string", "symbol", "tuple", "list", "map", "bytes", "range",
       "function", "definition", "reference" or "secret".
       """},
      {"inspect(value)",
       """
       Returns `value` written as Glebe source: a string in quotes, a
       symbol as `:name`, a tuple of one as `(x,)`. A list or map that
       contains itself is written `[...]` or `{...}` where it repeats.
       Values with no source form are written in angle brackets: bytes
       as their length and up to their first 32 bytes in hexadecimal,
       `<bytes 2: 6162>`, and `<reference>`, `<secret name>`,
       `<actor definition>` and `<function>`. Charges per byte written.
       """},
      {"string(value)",
       """
       Returns `value` when it is a string, and otherwise `value` written
       as `inspect` writes it.
       """},
      {"int(value)",
       """
       Returns `value` as an integer. Truncates a float toward zero, and
       reads a string of decimal digits with an optional sign and
       whitespace around it, such as " -42". Raises `type` for any other
       string or value, and `arithmetic` for an integer larger than 1,024
       bits.
       """},
      {"float(value)",
       """
       Returns `value` as a float. Reads a string holding a decimal
       number with an optional sign, fraction and exponent, and
       whitespace around it, such as "-2.5e3". A point needs a digit on
       each side. Raises `type` for any other string or value, and
       `arithmetic` for an integer of 2^1024 or more.
       """},
      {"min(a, b)",
       """
       Returns the smaller of `a` and `b`, as `<` orders them, or `a` when
       they are equal. Raises `type` when they can't be ordered.
       """},
      {"max(a, b)",
       """
       Returns the larger of `a` and `b`, as `<` orders them, or `a` when
       they are equal. Raises `type` when they can't be ordered.
       """}
    ]
  }

  @declarations [
    {"List",
     """
     A list holds values in order and can change. `xs[i]` returns
     element `i`, and a negative `i` counts from the end; an index out of
     range raises `index`. `xs[i] = v` replaces element `i`. A list is
     shared within an actor, so a change through one variable shows
     through every other, and `copy(xs)` makes one that isn't. A list
     sent to another actor is copied. `a == b` compares the elements, a
     list can't be a map key, and an empty list counts as false. `for x
     in xs` runs once per element of the list as it was when the loop
     started.

     A function that tests elements, as `filter` takes, may return any
     value: it counts as true or false as a condition counts it. The
     functions that take a function call it on the elements in order.
     """,
     [
       {"push(list, value)",
        """
        Appends `value` to the end of `list`. Returns nil. Takes constant
        time.
        """},
       {"pop(list)",
        """
        Removes the last element of `list` and returns it. Raises `index`
        when `list` is empty.
        """},
       {"insert(list, i, value)",
        """
        Inserts `value` into `list` before the element at position `i`. A
        negative `i` counts from the end, and an `i` equal to the length
        appends. Returns nil. Raises `index` for a position out of range.
        Takes time that grows with the length of `list`.
        """},
       {"remove_at(list, i)",
        """
        Removes the element at position `i` from `list` and returns it. A
        negative `i` counts from the end. Raises `index` for a position
        out of range. Takes time that grows with the length of `list`.
        """},
       {"len(list)", "Returns the number of elements in `list`."},
       {"is_empty(list)", "Returns whether `list` has no elements."},
       {"first(list)", "Returns the first element of `list`, or nil when it is empty."},
       {"last(list)", "Returns the last element of `list`, or nil when it is empty."},
       {"contains(list, value)", "Returns whether an element of `list` is `==` to `value`."},
       {"index_of(list, value)",
        """
        Returns the position of the first element of `list` that is `==`
        to `value`, or nil when there is none.
        """},
       {"sort(list, key?)",
        """
        Returns a new list of the elements of `list` in ascending order,
        as `<` orders them. With `key`, a function of one argument, orders
        the elements by `key(element)` instead, calling `key` once per
        element. The sort is stable: equal elements keep their order.
        Raises `type` when it compares two values that can't be ordered;
        numbers, strings, bytes, and tuples of them can. Makes O(n log n)
        comparisons.
        """},
       {"reverse(list)", "Returns a new list of the elements of `list` in reverse order."},
       {"slice(list, from, to)",
        """
        Returns a new list of the elements of `list` from position `from`
        up to but not including `to`. A negative position counts from the
        end, and both are clamped to the list, as Python's slices are, so
        positions past the end return `[]`. Raises `type` for a position
        that isn't an integer.
        """},
       {"concat(a, b)",
        """
        Returns a new list of the elements of the list `a` followed by
        those of the list `b`.
        """},
       {"from(value)",
        """
        Returns a new list of the elements of `value`: a list, a tuple or
        a range. Copies a list one level deep, so lists and maps inside
        it are shared with `value`. Raises `type` for any other value.
        """},
       {"join(list, sep)",
        """
        Returns the strings of `list` joined into one string, with the
        string `sep` between each pair. Returns "" for an empty list.
        Raises `type` for an element that isn't a string.
        """},
       {"map(list, f)",
        """
        Returns a new list of `f(element)` for each element of `list`, in
        order.
        """},
       {"filter(list, f)",
        """
        Returns a new list of the elements of `list` for which
        `f(element)` is true, in order.
        """},
       {"find(list, f)",
        """
        Returns the first element of `list` for which `f(element)` is
        true, or nil when there is none. Calls `f` no further.
        """},
       {"any(list, f)",
        """
        Returns whether `f(element)` is true for some element of `list`.
        Stops at the first such element. Returns false for an empty list.
        """},
       {"all(list, f)",
        """
        Returns whether `f(element)` is true for every element of `list`.
        Stops at the first element for which it is false. Returns true
        for an empty list.
        """},
       {"count(list, f)",
        """
        Returns the number of elements of `list` for which `f(element)`
        is true.
        """},
       {"reduce(list, init, f)",
        """
        Calls `f(acc, element)` for each element of `list` in order, with
        `acc` first `init` and then the previous call's result, and
        returns the last result. Returns `init` for an empty list.
        """},
       {"sum(list)",
        """
        Returns the sum of the elements of `list`, added with `+` to 0.
        Returns 0 for an empty list. Raises `type` for an element that
        isn't a number.
        """},
       {"enumerate(list)",
        """
        Returns a new list of `(i, element)` tuples, with `i` each
        element's position from 0.
        """}
     ]},
    {"Map",
     """
     A map holds values under keys, in the order the keys were first
     added, and can change. `m[k]` returns the value for `k` and raises
     `missing_key` when there is none. `m[k] = v` sets it, and a key
     already present keeps its place. Keys that are `==` are the same
     key, so `m[1.0]` finds what `m[1]` stored. A list or a map, or a
     tuple holding one, can't be a key: using one raises `bad_key`.
     `for k in m` runs once per key, in order. Like a list, a map is
     shared within an actor and copied when sent, and an empty map
     counts as false.
     """,
     [
       {"get(map, key, default?)",
        """
        Returns the value for `key` in `map`, or `default` when there is
        none. `default` is nil when left out. Raises `bad_key` for a key
        that can change.
        """},
       {"has(map, key)",
        """
        Returns whether `map` has a value for `key`. Raises `bad_key` for
        a key that can change.
        """},
       {"delete(map, key)",
        """
        Removes `key` and its value from `map`, if present. Returns nil.
        Raises `bad_key` for a key that can change.
        """},
       {"keys(map)", "Returns a new list of the keys of `map`, in order."},
       {"values(map)", "Returns a new list of the values of `map`, in its keys' order."},
       {"items(map)",
        """
        Returns a new list of a `(key, value)` tuple for each key of
        `map`, in order.
        """},
       {"len(map)", "Returns the number of keys in `map`."},
       {"is_empty(map)", "Returns whether `map` has no keys."},
       {"merge(a, b)",
        """
        Returns a new map holding the keys and values of the map `a` and
        then those of the map `b`. Where both have a key, the value from
        `b` wins and the key keeps its place from `a`.
        """},
       {"from_items(items)",
        """
        Returns a new map from `items`, a list or tuple of `(key, value)`
        tuples, in order. A key that repeats keeps its first place and
        its last value. Raises `type` for an item that isn't a pair, and
        `bad_key` for a key that can change.
        """}
     ]},
    {"String",
     """
     A string holds UTF-8 text and can't change. Positions and lengths
     count characters as a reader sees them: "é" written as "e" and a
     combining accent is one character of two code points.
     `String.byte_len(s)` counts bytes. A string can't be indexed or
     looped over: loop over `String.codes(s)` or `Bytes.from(s)`.

     `a + b` joins two strings, `<` and the other comparisons order
     strings by code point, and "" counts as false. `string(v)` turns any
     value into a string.

     `String.slice` walks the string from its start to `to` on each
     call, so a loop that reads one character at a time with
     `String.slice(s, i, i + 1)` costs time and fuel that grow with the
     square of the string's length.
     """,
     [
       {"len(s)",
        """
        Returns the number of characters in `s`. Takes time that grows
        with the length of `s`.
        """},
       {"byte_len(s)",
        """
        Returns the number of bytes in `s`, as UTF-8. Takes constant
        time.
        """},
       {"is_empty(s)", ~S|Returns whether `s` is "".|},
       {"upper(s)",
        """
        Returns `s` in uppercase, by Unicode's rules, which can change its
        length: `String.upper("straße")` is "STRASSE".
        """},
       {"lower(s)", "Returns `s` in lowercase, by Unicode's rules."},
       {"trim(s)", "Returns `s` without the Unicode whitespace at its start and end."},
       {"split(s, sep)",
        """
        Returns a new list of the parts of `s` between occurrences of the
        string `sep`. Separators side by side or at either end give empty
        parts: `String.split("a,b,", ",")` is ["a", "b", ""]. Returns
        `[s]` when `sep` doesn't occur. Raises `type` when `sep` is "".
        """},
       {"contains(s, part)",
        """
        Returns whether the string `part` occurs in `s`. Every string
        contains "".
        """},
       {"starts_with(s, part)", "Returns whether `s` starts with the string `part`."},
       {"ends_with(s, part)", "Returns whether `s` ends with the string `part`."},
       {"replace(s, from, to)",
        """
        Returns `s` with each occurrence of `from` replaced by `to`,
        matching from the start without overlaps. Raises `type` when
        `from` is "".
        """},
       {"slice(s, from, to)",
        """
        Returns the characters of `s` from position `from` up to but not
        including `to`. A negative position counts from the end, and both
        are clamped to the string, as `List.slice` does. Takes time that
        grows with `to`, and with the length of `s` when a position is
        negative.
        """},
       {"repeat(s, n)",
        """
        Returns `s` repeated `n` times, or "" when `n` is 0. Raises `type`
        unless `n` is an integer of 0 or more.
        """},
       {"codes(s)",
        """
        Returns a new list of the Unicode code points of `s`, as
        integers. A character can take more than one code point, so the
        list can be longer than `String.len(s)`.
        """},
       {"from_codes(codes)",
        """
        Returns the string of the code points in the list `codes`. Raises
        `type` for an element that isn't an integer from 0 to 0x10FFFF
        outside the surrogates, 0xD800 to 0xDFFF.
        """}
     ]},
    {"Int",
     """
     Functions on integers. An integer holds at most 1,024 bits besides
     its sign, and an operation whose result is larger raises
     `arithmetic`. `/` always returns a float, and `a % b` rounds toward
     negative infinity, as `Int.div` does.

     The bitwise functions work on integers as two's complement with as
     many sign bits as needed, so `Int.and(-1, 255)` is 255 and
     `Int.shr(-8, 1)` is -4.
     """,
     [
       {"div(a, b)",
        """
        Returns the integer `a` divided by the integer `b`, rounded
        toward negative infinity: `Int.div(-7, 2)` is -4. Raises
        `arithmetic` when `b` is 0.
        """},
       {"and(a, b)", "Returns the bitwise and of the integers `a` and `b`."},
       {"or(a, b)", "Returns the bitwise or of the integers `a` and `b`."},
       {"xor(a, b)", "Returns the bitwise exclusive or of the integers `a` and `b`."},
       {"shl(a, n)",
        """
        Returns `a` shifted left by `n` bits, which is `a` times 2 to the
        `n`. Raises `type` when `n` is negative, and `arithmetic` when the
        result passes 1,024 bits.
        """},
       {"shr(a, n)",
        """
        Returns `a` shifted right by `n` bits, which is `a` divided by 2
        to the `n`, rounded toward negative infinity. Raises `type` when
        `n` is negative.
        """}
     ]},
    {"Bytes",
     """
     A bytes value holds any sequence of bytes: what a socket delivered,
     a file of unknown content, a hash, random data. A string, by
     contrast, always holds UTF-8 text. Bytes can't change, and each
     function that seems to change them returns a new value. Positions
     count bytes. A function that takes "bytes or a string" reads a
     string's UTF-8 bytes.

         let frame = Bytes.from([0x81, 0x05])  // from integers 0 to 255
         let text = Bytes.from("héllo")        // from a string's UTF-8
         frame[0]                              // 129: a byte, an integer
         frame[-1]                             // 5
         Bytes.len(text)                       // 6
         Bytes.to_string(text)                 // "héllo"

     - `type(b)` is "bytes".
     - `b[i]` returns byte `i` as an integer from 0 to 255. A negative
       `i` counts from the end, and an index out of range raises
       `index`. `b[i] = x` raises `type`.
     - `a + b` joins two bytes values. Bytes and a string don't join:
       convert one of them first.
     - `a == b` compares the bytes. Bytes are never `==` to a string,
       even one with the same bytes.
     - `<`, `<=`, `>` and `>=` order bytes byte by byte, with a prefix
       before any longer value it starts.
     - `for byte in b { ... }` runs once for each byte, as an integer.
     - Empty bytes count as false in a condition.
     - Bytes can be map keys: `Map.get(m, Bytes.from("k"))` finds what
       `m[Bytes.from([107])]` stored.
     - `string(b)` and `inspect(b)` show the length and up to the first
       32 bytes in hexadecimal: `<bytes 2: 6162>`.
     - `JSON.encode` raises `type` for bytes, since JSON has no bytes
       type.
     - Bytes sent to another actor cross as one value, without copying
       the bytes, unless they were cut from a larger value.

     `Bytes.from(string)`, `len`, `at`, `slice` and `uint` take the same
     time whatever the size, since they don't copy.

     Bytes come from `Random.bytes(random, n)`, `Files.read_bytes`, an
     HTTP request with "bytes": true, a socket connection's
     `(:socket_data, conn, bytes)` messages, a listener's request bodies,
     and a host's native actor that returns `%Glebe.Bytes{}`.
     `Files.write`, `Files.append`, `Socket.write` and an HTTP request's
     "body" take bytes or a string.

     A loop in Glebe that handles one byte per pass costs about 16 fuel
     per byte, against 47 with a list of integers, so a turn's default
     budget of 1,000,000 fuel covers about 60 KB. The Bytes functions
     cost a fraction of a unit of fuel per byte. Prefer one of them,
     where it does the job, to a loop:

     - Find a delimiter with `Bytes.index_of`, not by comparing each
       byte.
     - Read a length field with `Bytes.uint`, and write one with
       `Bytes.from_uint`.
     - Mask or unmask a WebSocket payload with `Bytes.xor`.
     - Build a message with `Bytes.concat` of its parts, not with `+` in
       a loop, which copies the whole value each time.

     Each byte a socket writes or delivers costs a tenth of a unit of
     fuel, and `glebe/websocket` sends a masked 64 KB message and reads
     its echo for about 26,000 fuel in all. The prices are in
     `Glebe.Cost`, measured by `bench/micro.exs`.

     No built-in yet does compression, a constant-time comparison other
     than `Bytes.hmac_verify`'s, character encodings other than UTF-8,
     or UTF-8 decoding that stops before a character cut off at the end
     of a read (`Files.read` does that for files).
     """,
     [
       {"len(b)", "Returns the number of bytes in `b`. Takes constant time."},
       {"at(b, i)",
        """
        Returns byte `i` of `b` as an integer from 0 to 255, as `b[i]`
        does. A negative `i` counts from the end. Raises `index` for a
        position out of range. Takes constant time.
        """},
       {"slice(b, from, to)",
        """
        Returns the bytes of `b` from position `from` up to but not
        including `to`. A negative position counts from the end, and both
        are clamped to the bytes, as `List.slice` does. Takes constant
        time and copies nothing: the slice shares the bytes of `b`, so it
        costs no memory of its own while `b` is alive.
        """},
       {"from(value)",
        """
        Returns the UTF-8 bytes of the string `value`, the bytes of a list
        of integers from 0 to 255, or `value` itself when it is bytes.
        Raises `type` for anything else. From a string, takes constant
        time and copies nothing.
        """},
       {"to_string(b)",
        """
        Returns the bytes `b` as a string. Raises `bad_value` when they
        aren't UTF-8 text.
        """},
       {"to_list(b)", "Returns a new list of the bytes of `b`, as integers from 0 to 255."},
       {"concat(parts)",
        """
        Returns one bytes value holding the bytes of each element of the
        list `parts` in order, each bytes or a string.
        """},
       {"index_of(b, part, from?)",
        """
        Returns the position of the first `part`, bytes or a string, in
        `b` at or after position `from`, or nil when there is none.
        `from` is 0 when left out. Raises `index` unless `from` is from 0
        to the length of `b`, and `type` when `part` is empty. Charges for
        the bytes searched, so a loop that finds each match in turn pays
        for each byte once.
        """},
       {"xor(b, key)",
        """
        Returns `b` with each byte xor'd with the matching byte of the
        bytes `key`, which repeats as needed. A WebSocket masks a payload
        this way. Raises `type` when `key` is empty.
        """},
       {"uint(b, from, size)",
        """
        Returns the unsigned integer in the `size` bytes of `b` at
        position `from`, most significant byte first. Raises `type`
        unless `size` is 1 to 8, and `index` when the bytes run past the
        end of `b`. Takes constant time.
        """},
       {"from_uint(n, size)",
        """
        Returns the integer `n` as `size` bytes, most significant byte
        first. Raises `type` unless `size` is 1 to 8 and `n` is from 0 and
        fits in `size` bytes.
        """},
       {"is_utf8(b)",
        """
        Returns whether `b`, bytes or a string, is UTF-8 text, so that
        `Bytes.to_string(b)` won't raise.
        """},
       {"to_hex(b)", "Returns `b`, bytes or a string, as lowercase hexadecimal text."},
       {"from_hex(text)",
        """
        Returns the bytes the hexadecimal `text` spells, in either case.
        Raises `bad_value` for text that isn't hexadecimal digits in
        pairs.
        """},
       {"to_base64(b)", "Returns `b`, bytes or a string, in base64, padded with `=`."},
       {"from_base64(text)",
        """
        Returns the bytes the base64 `text` spells, padded or not. Raises
        `bad_value` for text that isn't base64.
        """},
       {"to_base64url(b)",
        """
        Returns `b`, bytes or a string, in the URL-safe base64 alphabet,
        without padding, as JWTs use.
        """},
       {"from_base64url(text)",
        """
        Returns the bytes the URL-safe base64 `text` spells, padded or
        not. Raises `bad_value` for text that isn't URL-safe base64.
        """},
       {"hash(alg, b)",
        """
        Returns the digest of `b`, bytes or a string, as bytes. `alg` is
        `:sha1`, `:sha256` or `:sha512`; any other raises `type`. A
        WebSocket client checks the server's `Sec-WebSocket-Accept`
        header like this:

            let guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
            let expected = Bytes.to_base64(Bytes.hash(:sha1, key + guid))
        """},
       {"hmac(alg, key, data)",
        """
        Returns the HMAC of `data` under `key` as bytes, with `alg` as
        `Bytes.hash` takes it. `data` and `key` are bytes or strings.
        `key` may also be a secret from `glebe/secrets` whose record
        allows "sign"; any other secret raises `type`. A secret costs the
        fuel of one block of the hash (64 bytes, or 128 for `:sha512`),
        whatever its length.
        """},
       {"verify(alg, key, message, signature)",
        """
        Returns whether `signature` is `alg`'s signature of `message`
        under the public key `key`, for the passkeys (WebAuthn) and signed
        messages a host receives. `alg` is `:ecdsa_p256` (ECDSA on P-256
        with SHA-256) or `:ed25519`. `message` and `signature` are bytes
        or strings.

        A `signature` that isn't a signature, whatever its length or
        content, returns false: a wrong length, DER that doesn't parse, or
        the right form made for another message or key. A `key` that
        isn't a public key of `alg` raises `bad_value`, including a P-256
        point that isn't on the curve. An argument of the wrong type, such
        as a number for a key or an unknown `alg`, raises `type`.

        `:ecdsa_p256` takes the signature as DER, `SEQUENCE { r, s }`, as
        WebAuthn writes it, and hashes `message` with SHA-256. It accepts
        both signatures `(r, s)` and `(r, n - s)` for one message, since
        WebAuthn doesn't ask for the low `s`. `:ed25519` takes the 64
        bytes of RFC 8032 and hashes nothing first: it is the "pure"
        Ed25519.

        A `key` for `:ecdsa_p256` is the 65-byte point `04 || x || y`, the
        91-byte SubjectPublicKeyInfo DER a browser's `getPublicKey()`
        returns, or the COSE key `{1: 2, 3: -7, -1: 1, -2: x, -3: y}`. A
        `key` for `:ed25519` is the 32 bytes, the 44-byte
        SubjectPublicKeyInfo, or the COSE key `{1: 1, 3: -8, -1: 6, -2: x}`.

        A COSE key is the map a WebAuthn credential's public key decodes
        to (RFC 9053), with integer keys and bytes values: 1 is the key
        type, 3 the algorithm, -1 the curve, and -2 and -3 the
        coordinates, 32 bytes each. Entries 1 and -1 must match `alg`,
        and 3 must match or be missing; other entries are ignored. The
        function takes the decoded map rather than CBOR bytes, and no
        CBOR decoder is built in: a guest that checks a passkey
        registration decodes CBOR to read the credential's `authData`
        anyway, and passes the map it finds there.

            // `key` is the decoded COSE key stored at registration.
            let signed = authenticator_data + Bytes.hash(:sha256, client_data)
            if Bytes.verify(:ecdsa_p256, key, signed, signature) { ... }

        A call costs about 3,600 fuel for P-256 and 3,350 for Ed25519,
        plus 0.1 per byte of `message`, so one turn's default budget
        covers some 280 verifications.
        """},
       {"hmac_verify(alg, key, data, mac)",
        """
        Returns whether `mac` is the HMAC of `data` under `key`, as
        `Bytes.hmac` makes it. Compares in constant time, so the time
        taken shows nothing about how much of `mac` is right. A `mac` of
        the wrong length returns false at once. `key` may be a secret from
        `glebe/secrets` whose record allows "verify" or "sign"; any other
        secret raises `type`.
        """}
     ]},
    {"URL",
     """
     Functions that read and write the text of URLs and HTML forms. The
     decoding functions raise `bad_value` for a `%` that isn't followed
     by two hexadecimal digits, and for escapes whose bytes aren't UTF-8.

     Decode a form body with `URL.decode_form`, which costs about 1 fuel
     per byte and 111 per field, rather than with a loop in Glebe. A
     16 KB form decoded by a loop costs 275,508 fuel; `URL.decode_form`
     costs 18,010.
     """,
     [
       {"encode(s)",
        """
        Returns `s`, a string or bytes, with every byte except the
        letters, digits, `-`, `.`, `_` and `~` written as `%` and two
        uppercase hexadecimal digits, so it can go in a path segment or a
        query value.
        """},
       {"decode(s)",
        """
        Returns the string `s` with each `%` escape decoded. A `+` stays a
        `+`.
        """},
       {"encode_form(fields)",
        """
        Returns an `application/x-www-form-urlencoded` body or query
        string: `name=value` pairs joined by `&`, escaped as `URL.encode`
        does except that a space becomes `+`. `fields` is a map with
        string keys and values, written in its order, or a list of
        `(name, value)` tuples of strings.
        """},
       {"decode_form(s)",
        """
        Returns the fields of the form body or query string `s` as a new
        list of `(name, value)` tuples, in order. A `+` is a space, a
        field without `=` has the value "", a name may repeat, and empty
        fields, as between `&&`, are skipped.
        """}
     ]},
    {"Tuple",
     """
     A tuple holds a fixed number of values and can't change. `(x,)` is
     a tuple of one, and `()` a tuple of none. `t[i]` returns element
     `i`, and a negative `i` counts from the end; an index out of range
     raises `index`, and `t[i] = v` raises `type`. Tuples order element
     by element, a tuple that holds no list or map can be a map key, and
     the empty tuple counts as false. A tuple holds at most 4,096
     elements, counting those of the tuples and functions inside it;
     building a larger one raises `bad_value`.
     """, [{"len(t)", "Returns the number of elements in the tuple `t`."}]},
    {"JSON",
     """
     Functions that write and read JSON text.
     """,
     [
       {"encode(value)",
        """
        Returns the JSON text for `value`, with no whitespace. `value` may
        hold nil, booleans, numbers, strings, lists and maps with string
        keys, and a map's keys keep their order. Raises `type` for any
        other value, including a tuple, bytes, and a list or map that
        contains itself.
        """},
       {"decode(text)",
        """
        Returns the value the JSON text `text` stands for. Objects become
        maps whose keys keep the text's order, arrays lists, and null nil.
        Raises `json` for text that isn't one JSON value with optional
        whitespace around it, and `bad_value` for an integer larger than
        1,024 bits.
        """}
     ]}
  ]

  # Returns `{name, params, arities, doc}` for one declaration. Raises at
  # compile time for a signature that isn't a name and parameters, or
  # whose optional parameters aren't all last.
  parse = fn {signature, doc} ->
    case Regex.run(~r/\A([a-z_][a-z0-9_]*)\(([^()]*)\)\z/, signature) do
      [_, name, params] ->
        params = if params == "", do: [], else: String.split(params, ", ")
        {required, optional} = Enum.split_while(params, &(not String.ends_with?(&1, "?")))

        unless Enum.all?(optional, &String.ends_with?(&1, "?")),
          do: raise(ArgumentError, "#{signature}: optional parameters must come last")

        if String.trim(doc) == "", do: raise(ArgumentError, "#{signature} has no doc")
        arities = Enum.to_list(length(required)..length(params)//1)
        {name, params, arities, String.trim_trailing(doc)}

      nil ->
        raise ArgumentError, "#{inspect(signature)} isn't a signature such as f(a, b?)"
    end
  end

  # Returns the declarations as `{doc, functions}`, raising for a name
  # declared twice.
  declare = fn {doc, functions} ->
    functions = Enum.map(functions, parse)
    names = Enum.map(functions, &elem(&1, 0))

    if names != Enum.uniq(names),
      do: raise(ArgumentError, "a function is declared twice in #{inspect(names)}")

    {String.trim_trailing(doc), functions}
  end

  @declared Map.new(
              [{nil, @globals} | Enum.map(@declarations, fn {m, d, f} -> {m, {d, f}} end)],
              fn {module, declarations} -> {module, declare.(declarations)} end
            )

  arities = fn module ->
    {_doc, functions} = @declared[module]
    Map.new(functions, fn {name, _params, arities, _doc} -> {name, arities} end)
  end

  @modules Map.new(@declarations, fn {module, _, _} -> {module, arities.(module)} end)
  @functions arities.(nil)

  @paths Map.new(@declared, fn
           {nil, _} -> {"glebe/builtins", nil}
           {module, _} -> {"glebe/builtins/" <> String.downcase(module), module}
         end)

  # Global functions that act on other actors. A migration runs with no
  # references, so it can't use these.
  @effects ~w(spawn spawn_at call send monitor revocable narrow eval exit)

  @all Enum.sort(
         for(
           {module, functions} <- @modules,
           {name, arities} <- functions,
           arity <- arities,
           do: {module, name, arity}
         ) ++ for({name, arities} <- @functions, arity <- arities, do: {nil, name, arity})
       )

  @doc false
  # Returns the names of the global functions above.
  def effects, do: @effects

  @doc """
  Returns every built-in function as `{module, name, arity}`, sorted, with
  one entry per arity it accepts. The module of a global function is nil.
  """
  def all, do: @all

  @doc """
  Returns the arities of the global function `name`, or nil if there is
  none.
  """
  def function(name), do: Map.get(@functions, name)

  @doc """
  Returns true when `module` is a built-in module.
  """
  def module?(module), do: Map.has_key?(@modules, module)

  @doc """
  Returns the arities of `module`'s function `name`, or nil if there is
  none.
  """
  def function(module, name), do: @modules |> Map.get(module, %{}) |> Map.get(name)

  @doc """
  Returns true when the global function `name` acts on other actors.
  """
  def effect?(name), do: name in @effects

  @doc """
  Returns the declarations of the built-in `module`, or of the global
  functions when `module` is nil, as `{doc, functions}`, or nil when
  there is no such module. `functions` lists `{name, params, arities,
  doc}` in the order the functions are declared, with an optional
  parameter's name ending in `?`.
  """
  def declarations(module), do: Map.get(@declared, module)

  @doc """
  Returns the built-ins' declarations as Glebe-shaped text, or nil when
  `path` names none. `"glebe/builtins"` holds the global functions, and
  `"glebe/builtins/bytes"` the module `Bytes`, with each module's name
  lowercased. The text has a comment that says the functions are built
  in, the module's doc as `//` comments, and then each function's doc
  as `///` comments before `fn name(params)`, with no body.
  """
  def source(path) do
    case Map.fetch(@paths, path) do
      {:ok, module} -> render(module, @declared[module])
      :error -> nil
    end
  end

  defp render(module, {doc, functions}) do
    {name, _params, _arities, _doc} = hd(functions)

    header =
      if module,
        do:
          "The built-in module #{module}. Code calls its functions, such as `#{module}.#{name}`, with no import.",
        else:
          "The built-in global functions. Code calls them by name, such as `#{name}`, with no import."

    optional? = Enum.any?(functions, fn {_, _, arities, _} -> length(arities) > 1 end)

    header =
      Enum.join(
        [
          header,
          "Each raises `type` for an argument of the wrong type.",
          if(optional?, do: "A parameter that ends in `?` may be left out."),
          if(module == nil, do: "The built-in modules are at #{module_paths()}.")
        ]
        |> Enum.reject(&is_nil/1),
        " "
      )

    declared =
      Enum.map(functions, fn {name, params, _arities, doc} ->
        comment("///", doc) <> "fn #{name}(#{Enum.join(params, ", ")})\n"
      end)

    Enum.join([comment("//", wrap(header, 68) <> "\n\n" <> doc) | declared], "\n")
  end

  defp module_paths do
    paths = @paths |> Map.keys() |> Enum.reject(&(&1 == "glebe/builtins")) |> Enum.sort()
    Enum.join(Enum.drop(paths, -1), ", ") <> " and " <> List.last(paths)
  end

  # Returns `text` with each line behind `prefix`, as comment lines.
  defp comment(prefix, text) do
    text
    |> String.split("\n")
    |> Enum.map_join(fn
      "" -> prefix <> "\n"
      line -> prefix <> " " <> line <> "\n"
    end)
  end

  # Returns `text` broken into lines of at most `width` characters, at
  # spaces.
  defp wrap(text, width) do
    text
    |> String.split(" ")
    |> Enum.reduce([], fn
      word, [] ->
        [word]

      word, [line | lines] ->
        if String.length(line) + 1 + String.length(word) <= width,
          do: [line <> " " <> word | lines],
          else: [word, line | lines]
    end)
    |> Enum.reverse()
    |> Enum.join("\n")
  end
end
