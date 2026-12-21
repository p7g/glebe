defmodule Glebe.Cost do
  @moduledoc """
  Holds the fuel prices of the built-in functions whose work grows with
  their input, and of joining strings with `+`.

  Every other built-in, and every call of one, costs only the expression
  nodes it is made of. A price is in thousandths of a unit of fuel per unit
  of work, and a charge is the price times the units, rounded up. The unit
  is named with each price below: an element read or built, a byte read or
  built, or a comparison.

  Prices change only with `version/0`, so a turn that runs on one version
  of the table always uses the same fuel. A test records the fuel of a set
  of small programs, so a change to a price shows up there.
  """

  alias Glebe.Turn

  @version 11

  # Version 3 re-measures version 2's prices after the interpreter's calls
  # to functions passed to built-ins got faster. Version 4 adds measured
  # prices for acting on other actors, from the actors section of
  # bench/micro.exs, and leaves the others as they were. Version 5 adds
  # measured prices for List.from and Map.from_items, from the builtins
  # section, and for eval, describe and bindings, from the discovery
  # section, and leaves the others as they were. Version 6 adds measured
  # prices for JSON.encode and JSON.decode, from the builtins section, and
  # leaves the others as they were. Version 7 adds measured prices for the
  # Bytes and URL functions, from the builtins section, and re-measures
  # String.slice, which now walks a string only as far as its end
  # position. It leaves the others as they were. Version 8 adds measured
  # prices for Bytes.verify, from the builtins section, and leaves the
  # others as they were. Version 9 adds "socket", which bench/socket.exs
  # measures at 0.03 to 0.04 fuel per byte over loopback, below the floor
  # of a tenth. Every version sets one unit of fuel to about 10 ns of
  # built-in work, as measured by the builtins section of bench/micro.exs
  # on an Apple M4 Max with OTP 28. Interpreted code gets 4 to 15 ns per
  # unit of fuel there, so a unit of fuel never buys much more time in a
  # built-in than in interpreted code. Version 10 adds "eval literal", the
  # price of "+" for the bytes inside a string literal of eval's source,
  # and leaves the others as they were. Version 11 adds "docs" at the
  # copy rate of "eval literal", and leaves the others as they were.
  #
  # Each price is the upper median of four runs' time per unit: the slower
  # of the two middle runs, which ignores one run slowed by other work on
  # the machine. It is divided by 10 ns, rounded up to a tenth, and at least
  # a tenth: a string built for less would be bounded only by the memory
  # limit. "store" has no benchmark of its own and keeps version 2's price.
  @prices %{
    # Per element of the list.
    "List.contains" => 1100,
    "List.index_of" => 1300,
    "List.reverse" => 2200,
    "List.slice" => 2900,
    "List.sum" => 800,
    "List.enumerate" => 6500,
    "List.insert" => 1600,
    "List.remove_at" => 1500,
    # Per element of the list, besides what the function it calls costs.
    "List.map" => 6700,
    "List.filter" => 4600,
    "List.find" => 1800,
    "List.any" => 1800,
    "List.all" => 2000,
    "List.count" => 1900,
    "List.reduce" => 1800,
    # Per comparison: n times the base-2 logarithm of n + 1, rounded up.
    "List.sort" => 800,
    # Per element of both lists.
    "List.concat" => 2000,
    # Per element of the list built.
    "List.from" => 1860,
    # Per byte of the string built.
    "List.join" => 200,
    # Per entry of the map, or of both maps for merge.
    "Map.keys" => 6100,
    "Map.values" => 6100,
    "Map.items" => 8200,
    "Map.merge" => 21_500,
    # Per pair.
    "Map.from_items" => 18_400,
    # Per byte of the string read.
    "String.len" => 100,
    "String.upper" => 900,
    "String.lower" => 700,
    "String.trim" => 100,
    "String.split" => 600,
    "String.contains" => 100,
    "String.starts_with" => 100,
    "String.ends_with" => 100,
    "String.codes" => 1600,
    "int" => 500,
    "float" => 700,
    # Per byte walked, from the start of the string to the end position.
    # A negative position also costs String.len's price for the whole
    # string, to count its characters.
    "String.slice" => 1420,
    # Per byte of the string built.
    "String.replace" => 900,
    "String.repeat" => 100,
    "+" => 100,
    "inspect" => 2700,
    "string" => 2900,
    # Per element of the list read.
    "String.from_codes" => 1400,
    # Per byte of JSON text written, counting a string's bytes before
    # escaping, plus one per list element and two per map entry.
    "JSON.encode" => 1080,
    # Per byte of JSON text read.
    "JSON.decode" => 1430,
    # Per byte read: checking that the bytes are UTF-8.
    "Bytes.to_string" => 100,
    "Bytes.is_utf8" => 100,
    # Per byte of the bytes read.
    "Bytes.to_list" => 1580,
    "Bytes.to_hex" => 170,
    "Bytes.to_base64" => 170,
    "URL.encode" => 1510,
    # Per byte of the text read.
    "Bytes.from_hex" => 240,
    "Bytes.from_base64" => 200,
    "URL.decode" => 390,
    "URL.decode_form" => 970,
    # Per byte of the names and values read.
    "URL.encode_form" => 2130,
    # Per field of a form, besides its bytes. Most of decoding a form of
    # short fields is splitting it and building each field.
    "URL.encode_form field" => 82_540,
    "URL.decode_form field" => 111_370,
    # Per byte of the bytes built.
    "Bytes.concat" => 320,
    "Bytes.xor" => 140,
    # Per element of the list read.
    "Bytes.from" => 830,
    # Per byte searched.
    "Bytes.index_of" => 100,
    # Per byte written to or delivered from a connection of Glebe.Socket,
    # charged by the native's reply (see Glebe.Native.reply/3).
    "socket" => 100,
    # Per byte hashed by Bytes.hash and Bytes.hmac, key included, besides
    # "digest".
    "Bytes.hash" => 100,
    # Per call of Bytes.verify, besides the message's bytes at "Bytes.hash".
    "Bytes.verify ecdsa_p256" => 3_580_780,
    "Bytes.verify ed25519" => 3_346_480,
    # Per digest computed: one for Bytes.hash, three for Bytes.hmac. A
    # call into :crypto costs about as much as hashing 700 bytes.
    "digest" => 37_300,
    # Per element, entry and tuple element copied.
    "copy" => 3900,
    # Per pair of elements, entries or tuple elements compared by ==, !=,
    # is, ordering, List.contains, List.index_of, List.sort, min and max,
    # and per 256 bytes of a pair of strings compared. Charged a pair at a
    # time, so it rounds up to whole fuel.
    "compare" => 1700,
    # Per tuple element of a map key normalized.
    "key" => 2000,
    # Per element of a tuple, or of a function's captures, stored in a
    # list, map or box, counted as Glebe.Ops.size/1 counts: the collector
    # walks it once for each place it is stored.
    "store" => 1000,
    # Per call, send, spawn, monitor, revocable or narrow, besides the
    # message.
    # The time of a call or send includes the turn it causes in the
    # target, less what the handler's own code costs the target, so a
    # sender pays for the work its messages make another actor do.
    "call" => 234_400,
    "send" => 186_800,
    "spawn" => 307_000,
    "monitor" => 76_000,
    "revocable" => 3600,
    "narrow" => 3600,
    # Per value of a message, its on_error or a call's result, as
    # Glebe.Value.pack/3 counts them, including copying it into the
    # receiver's heap.
    "message" => 4700,
    # Per byte of the source: parsing, checking and compiling it, without
    # registering the module, which only code with lambdas does.
    "eval" => 21_280,
    # Per byte between the quotes of a string literal in that source, as
    # written, escapes included. Compiling a literal copies it, so it
    # costs what "+" costs.
    "eval literal" => 100,
    # Per value of the description built: each string, nil, list and map.
    "describe" => 7110,
    # Per name in scope. Each builds a small map, which is most of it.
    "bindings" => 51_980,
    # Per byte of the text returned. The docs are rendered once and
    # kept, so a call copies a string, priced as "eval literal" is.
    "docs" => 100
  }

  @compare_fuel div(Map.fetch!(@prices, "compare") + 999, 1000)
  @key_fuel div(Map.fetch!(@prices, "key") + 999, 1000)
  @store_milli Map.fetch!(@prices, "store")

  @doc "Returns the version of the price table."
  def version, do: @version

  @doc "Returns the price table: each name's price in thousandths of fuel per unit."
  def prices, do: @prices

  @doc """
  Returns the fuel `units` of work in the built-in `name` cost. Raises
  `KeyError` if `name` has no price.
  """
  def price(name, units), do: div(Map.fetch!(@prices, name) * units + 999, 1000)

  @doc """
  Charges the running turn for `units` of work in the built-in `name`.
  Throws as `Glebe.Turn.charge/1` does once the budget is spent.
  """
  def charge(name, units), do: Turn.charge(price(name, units))

  @doc """
  Charges the running turn for compiling `source`: the price `"eval"` per
  byte, except the price `"eval literal"` per byte between the quotes of
  each string literal. A string that never closes on its line isn't a
  literal and costs the full price.
  """
  def charge_source(source) when is_binary(source) do
    literal = literal_bytes(source, 0)
    Turn.charge(price("eval", byte_size(source) - literal) + price("eval literal", literal))
  end

  # Returns how many bytes of the source lie between the quotes of string
  # literals. Skip `//` comments to the end of the line, since a quote in
  # one starts nothing. A literal ends at its closing quote, where `\\`
  # makes the next byte part of it, and can't span a line.
  defp literal_bytes(<<"//", rest::binary>>, acc), do: literal_bytes(skip_line(rest), acc)

  defp literal_bytes(<<"\"", rest::binary>>, acc) do
    case literal_length(rest, 0) do
      {:ok, length} ->
        <<_::binary-size(^length), _quote, after_literal::binary>> = rest
        literal_bytes(after_literal, acc + length)

      :error ->
        literal_bytes(rest, acc)
    end
  end

  defp literal_bytes(<<_, rest::binary>>, acc), do: literal_bytes(rest, acc)
  defp literal_bytes(<<>>, acc), do: acc

  defp skip_line(<<"\n", _::binary>> = rest), do: rest
  defp skip_line(<<_, rest::binary>>), do: skip_line(rest)
  defp skip_line(<<>>), do: <<>>

  defp literal_length(<<"\"", _::binary>>, n), do: {:ok, n}
  defp literal_length(<<"\\", c, rest::binary>>, n) when c != ?\n, do: literal_length(rest, n + 2)
  defp literal_length(<<c, rest::binary>>, n) when c not in [?\n, ?\\], do: literal_length(rest, n + 1)
  defp literal_length(_, _n), do: :error

  @doc """
  Charges the running turn for comparing `units` pairs. Pass it as the
  `charge` of `Glebe.Ops.equal?/3`, `Glebe.Ops.compare/4` and
  `Glebe.Ops.same?/3`.
  """
  def charge_compare(units), do: Turn.charge(units * @compare_fuel)

  @doc """
  Charges the running turn for normalizing `units` tuple elements of a map
  key. Pass it as the `charge` of `Glebe.Heap.key/2` and the map functions.
  """
  def charge_key(units), do: Turn.charge(units * @key_fuel)

  @doc """
  Charges the running turn for storing tuples and functions of total size
  `units`, as `charge("store", units)` does without looking up the price.
  """
  def charge_store(units), do: Turn.charge(div(units * @store_milli + 999, 1000))
end
