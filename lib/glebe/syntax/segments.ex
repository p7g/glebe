defmodule Glebe.Syntax.Segments do
  @moduledoc false

  # Splits source text into code, comments and string literals, for work
  # on the text itself: removing comments, and pricing a source before we
  # parse it. It must find the same strings and comments as the lexer,
  # src/glebe_lexer.xrl, does. In particular, `//` in a string starts no
  # comment, and a quote in a comment starts no string.

  @doc """
  Returns the segments of `source` in order. Their texts, joined, are
  `source`:

    * `{:string, text, quote_bytes}` - a string literal with its quotes,
      which take `quote_bytes` bytes at each end: 1 or 3;
    * `{:comment, text}` - a `//` comment, up to the end of its line;
    * `{:doc, text}` - a `///` comment, up to the end of its line;
    * `{:code, text}` - anything else, including the opening quotes of a
      string that is never closed. For `\"\"\"`, that is the rest of `source`.
  """
  def split(source) when is_binary(source), do: scan(source, source, 0, [])

  # `code` starts with the code segment being read, whose first `n` bytes
  # we have passed; `rest` is what follows those bytes.
  defp scan(code, <<"\"\"\"", rest::binary>>, n, acc) do
    case triple_length(rest, 0) do
      nil -> Enum.reverse(put_code(acc, code, byte_size(code)))
      length -> cut(code, n, length + 6, acc, &{:string, &1, 3})
    end
  end

  defp scan(code, <<"\"", rest::binary>>, n, acc) do
    case string_length(rest, 0) do
      nil -> scan(code, rest, n + 1, acc)
      length -> cut(code, n, length + 2, acc, &{:string, &1, 1})
    end
  end

  defp scan(code, <<"//", rest::binary>>, n, acc) do
    kind = if doc?(rest), do: :doc, else: :comment
    cut(code, n, line_length(rest, 2), acc, &{kind, &1})
  end

  defp scan(code, <<_, rest::binary>>, n, acc), do: scan(code, rest, n + 1, acc)
  defp scan(code, <<>>, n, acc), do: Enum.reverse(put_code(acc, code, n))

  # Ends the code segment after `n` bytes, and adds the segment that `make`
  # returns for the `length` bytes after it.
  defp cut(code, n, length, acc, make) do
    <<_::binary-size(^n), text::binary-size(^length), rest::binary>> = code
    scan(rest, rest, 0, [make.(text) | put_code(acc, code, n)])
  end

  defp put_code(acc, _code, 0), do: acc
  defp put_code(acc, code, n), do: [{:code, binary_part(code, 0, n)} | acc]

  # Returns the bytes before the next `"""`, or nil.
  defp triple_length(<<"\"\"\"", _::binary>>, n), do: n
  defp triple_length(<<_, rest::binary>>, n), do: triple_length(rest, n + 1)
  defp triple_length(<<>>, _n), do: nil

  # Returns the bytes before the closing quote, where `\\` makes the next
  # character part of the string, or nil when the line ends first.
  defp string_length(<<"\"", _::binary>>, n), do: n
  defp string_length(<<"\\", c, rest::binary>>, n) when c != ?\n, do: string_length(rest, n + 2)

  defp string_length(<<c, rest::binary>>, n) when c not in [?\n, ?\\],
    do: string_length(rest, n + 1)

  defp string_length(_, _n), do: nil

  defp line_length(<<c, rest::binary>>, n) when c != ?\n, do: line_length(rest, n + 1)
  defp line_length(_, n), do: n

  # Takes what follows `//`. Exactly three slashes start a doc comment.
  defp doc?(<<"//", _::binary>>), do: false
  defp doc?(<<"/", _::binary>>), do: true
  defp doc?(_), do: false
end
