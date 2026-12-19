defmodule Glebe.Builtins.URL do
  @moduledoc """
  Runs the `URL` functions inside a turn: percent-encoding, and the
  `application/x-www-form-urlencoded` format of HTML forms and query
  strings.

  Each function charges its price from `Glebe.Cost` per byte of the
  text it reads before doing the work. Decoding raises `bad_value` for an
  escape that isn't `%` and two hexadecimal digits, and for a result
  that isn't UTF-8.
  """

  import Glebe.Error, only: [raise_error: 2]
  alias Glebe.{Cost, Heap, Ops, Turn}

  @doc "Calls the `URL` function `name` with `args`."
  def call("encode", [s]) do
    s = text!(s, "URL.encode")
    Cost.charge("URL.encode", byte_size(s))
    URI.encode(s, &URI.char_unreserved?/1)
  end

  def call("decode", [s]) do
    s = string!(s, "URL.decode")
    Cost.charge("URL.decode", byte_size(s))
    utf8!(decode(s, false), "URL.decode")
  end

  def call("encode_form", [fields]) do
    pairs = pairs!(fields)
    Cost.charge("URL.encode_form", Enum.sum(for {k, v} <- pairs, do: byte_size(k) + byte_size(v)))
    Cost.charge("URL.encode_form field", length(pairs))
    Enum.map_join(pairs, "&", fn {k, v} -> form(k) <> "=" <> form(v) end)
  end

  def call("decode_form", [s]) do
    s = string!(s, "URL.decode_form")
    Cost.charge("URL.decode_form", byte_size(s))

    parts = :binary.split(s, "&", [:global])
    Cost.charge("URL.decode_form field", length(parts))

    fields =
      for field <- parts, field != "" do
        {name, value} =
          case :binary.split(field, "=") do
            [name, value] -> {name, value}
            [name] -> {name, ""}
          end

        Ops.tuple([form_field(name), form_field(value)])
      end

    Turn.alloc(&Heap.new_list(&1, fields))
  end

  defp form(s), do: URI.encode_www_form(s)

  defp form_field(s), do: utf8!(decode(s, true), "URL.decode_form")

  defguardp hex?(c) when c in ?0..?9 or c in ?a..?f or c in ?A..?F

  # Returns `s` with each escape decoded, and each `+` as a space when
  # `plus` is true. Elixir's own decoders leave a malformed escape as it
  # is, and checking for one first took as long as decoding.
  defp decode(s, plus), do: decode(s, plus, <<>>)

  defp decode(<<?%, a, b, rest::binary>>, plus, acc) when hex?(a) and hex?(b),
    do: decode(rest, plus, <<acc::binary, digit(a) * 16 + digit(b)>>)

  defp decode(<<?%, _::binary>>, _plus, _acc),
    do:
      raise_error(:bad_value, "the text holds a % that isn't followed by two hexadecimal digits")

  defp decode(<<?+, rest::binary>>, true, acc), do: decode(rest, true, <<acc::binary, ?\s>>)
  defp decode(<<c, rest::binary>>, plus, acc), do: decode(rest, plus, <<acc::binary, c>>)
  defp decode(<<>>, _plus, acc), do: acc

  defp digit(c) when c <= ?9, do: c - ?0
  defp digit(c) when c <= ?F, do: c - ?A + 10
  defp digit(c), do: c - ?a + 10

  defp utf8!(s, name) do
    if Glebe.Builtins.Bytes.utf8?(s),
      do: s,
      else: raise_error(:bad_value, "#{name} decoded bytes that aren't UTF-8 text")
  end

  # Returns the `{name, value}` strings of a map with string keys and
  # values, in its order, or of a list of `(name, value)` tuples.
  defp pairs!({:obj, id}) do
    heap = Turn.heap()

    pairs =
      case Heap.kind(heap, id) do
        :map -> Heap.map_entries(heap, id)
        :list -> Enum.map(Heap.list_items(heap, id), &pair!/1)
      end

    for {k, v} <- pairs do
      bad = if is_binary(k), do: v, else: k
      unless is_binary(k) and is_binary(v), do: type_error("URL.encode_form", "strings", bad)
      {k, v}
    end
  end

  defp pairs!(v), do: type_error("URL.encode_form", "a map or a list of pairs", v)

  defp pair!({:tup, {k, v}, _}), do: {k, v}
  defp pair!(v), do: type_error("URL.encode_form", "(name, value) tuples", v)

  # Returns the binary of a string, or of bytes, whose bytes are encoded
  # whatever they hold.
  defp text!({:bytes, data}, _name), do: data
  defp text!(s, _name) when is_binary(s), do: s
  defp text!(v, name), do: type_error(name, "a string or bytes", v)

  defp string!(s, _name) when is_binary(s), do: s
  defp string!(v, name), do: type_error(name, "a string", v)

  defp type_error(name, takes, got),
    do: raise_error(:type, "#{name} takes #{takes}, not #{Ops.describe(got, Turn.heap())}")
end
