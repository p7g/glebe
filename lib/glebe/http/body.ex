defmodule Glebe.HTTP.Body do
  @moduledoc false
  # Decodes a response body from its framing (RFC 9112 §6.3) as the bytes
  # arrive. `Glebe.HTTP.Client` collects a whole body with it, and
  # `Glebe.HTTP.Stream` delivers one in chunks, so both apply the same
  # checks and the same byte limit.
  #
  # It does no I/O: the caller feeds it what the connection delivers, and
  # calls `closed/1` when the connection closes.

  alias Glebe.HTTP.Request

  @chunk_line_bytes 1024
  @trailer_bytes 4 * 1024

  # `state` is one of:
  #
  #   * `{:length, n}` - `n` more bytes end the body
  #   * `:size` - a chunk-size line comes next
  #   * `{:chunk, n}` - `n` more bytes end the chunk
  #   * `:chunk_end` - the CRLF after a chunk comes next
  #   * `{:trailers, budget}` - trailer lines come next
  #   * `:until_close` - the connection's close ends the body
  #   * `:done`
  #
  # `line` holds the start of a line that hasn't ended yet, and `left`
  # the body bytes still allowed.
  defstruct [:state, :limit, :left, line: ""]

  # Returns `{:ok, body}` for the body that follows a response head, or
  # `{:error, reason, message}` when its framing is refused or declares
  # more than the request's limit.
  def new(req, status, headers) do
    encodings = for {"transfer-encoding", v} <- headers, do: v
    lengths = for {"content-length", v} <- headers, do: v

    with {:ok, state} <- framing(req, status, encodings, lengths) do
      case state do
        {:length, n} when n > req.limit -> too_large(req.limit)
        {:length, 0} -> {:ok, body(:done, req.limit)}
        state -> {:ok, body(state, req.limit)}
      end
    end
  end

  defp body(state, limit), do: %__MODULE__{state: state, limit: limit, left: limit}

  defp framing(req, status, encodings, lengths) do
    cond do
      req.method == "HEAD" or status in [204, 304] ->
        {:ok, :done}

      encodings != [] and lengths != [] ->
        malformed("the response has both Transfer-Encoding and Content-Length")

      encodings != [] ->
        if Enum.map(encodings, &String.downcase/1) == ["chunked"],
          do: {:ok, :size},
          else: malformed("the response uses a transfer coding other than chunked")

      lengths != [] ->
        # Refuse a repeated length even when the values agree.
        with [n] <- lengths, true <- n =~ ~r/\A[0-9]{1,15}\z/ do
          {:ok, {:length, String.to_integer(n)}}
        else
          _ -> malformed("the response's Content-Length is invalid or repeated")
        end

      req.allow_unmarked_end ->
        {:ok, :until_close}

      true ->
        # A connection that was cut looks the same as one the server
        # closed at the end of the body: `:ssl` reports both as closed,
        # with or without a close_notify.
        {:error, "unmarked_end",
         "the response has no Content-Length and isn't chunked, so nothing shows whether its body is whole"}
    end
  end

  def done?(%__MODULE__{state: state}), do: state == :done

  # Returns the bytes left when the framing declares them, or nil.
  def remaining(%__MODULE__{state: {:length, n}}), do: n
  def remaining(%__MODULE__{state: :done}), do: 0
  def remaining(_body), do: nil

  # Decodes `data`, the next bytes from the connection. Returns
  # `{:ok, iodata, body}` with the body bytes it held, or
  # `{:error, iodata, reason, message}` with those before the failure.
  # Ignores what follows the body's end, since the connection carries
  # nothing else.
  def feed(%__MODULE__{} = body, data), do: feed(body, data, [])

  defp feed(%{state: :done} = body, _data, acc), do: {:ok, acc, body}
  defp feed(body, "", acc), do: {:ok, acc, body}

  defp feed(%{state: :until_close} = body, data, acc) do
    case byte_size(data) do
      size when size > body.left ->
        {:error, reason, message} = too_large(body.limit)
        {:error, [acc | binary_part(data, 0, body.left)], reason, message}

      size ->
        {:ok, [acc | data], %{body | left: body.left - size}}
    end
  end

  # `new/3` and the chunk-size line checked `n` against the limit.
  defp feed(%{state: {kind, n}} = body, data, acc) when kind in [:length, :chunk] do
    case data do
      <<part::binary-size(^n), rest::binary>> ->
        state = if kind == :length, do: :done, else: :chunk_end
        feed(%{body | state: state, left: body.left - n}, rest, [acc | part])

      part ->
        size = byte_size(part)
        {:ok, [acc | part], %{body | state: {kind, n - size}, left: body.left - size}}
    end
  end

  defp feed(%{state: state} = body, data, acc) do
    max = line_limit(state)

    case take_line(body.line <> data, max) do
      {:ok, line, rest} ->
        case line(state, line, %{body | line: ""}) do
          {:ok, body} -> feed(body, rest, acc)
          {:error, reason, message} -> {:error, acc, reason, message}
        end

      {:more, line} ->
        {:ok, acc, %{body | line: line}}

      :error ->
        {:error, reason, message} =
          malformed("a line of the chunked body is too long or not ended by CRLF")

        {:error, acc, reason, message}
    end
  end

  # Ends the body when the connection closes. Returns `:ok` when that
  # ends it, or `{:error, reason, message}`.
  def closed(%__MODULE__{state: state}) when state in [:done, :until_close], do: :ok
  def closed(_body), do: {:error, "truncated", "the response body ended early"}

  defp line_limit(:size), do: @chunk_line_bytes
  defp line_limit(:chunk_end), do: 0
  defp line_limit({:trailers, budget}), do: max(budget, 0)

  # Returns `{:ok, line, rest}` without the line's CRLF, `{:more, data}`
  # when it hasn't ended, or `:error` for a line over `max` bytes, a bare
  # LF or a bare CR.
  defp take_line(data, max) do
    case :binary.match(data, "\n") do
      {i, 1} when i >= 1 and i - 1 <= max ->
        <<line::binary-size(^i - 1), last, "\n", rest::binary>> = data

        if last == ?\r and not String.contains?(line, "\r"),
          do: {:ok, line, rest},
          else: :error

      {_, 1} ->
        :error

      # A line of `max` bytes may still wait for its LF.
      :nomatch when byte_size(data) > max + 1 ->
        :error

      :nomatch ->
        {:more, data}
    end
  end

  defp line(:size, line, body) do
    with {:ok, n} <- chunk_size(line) do
      cond do
        n == 0 -> {:ok, %{body | state: {:trailers, @trailer_bytes}}}
        n > body.left -> too_large(body.limit)
        true -> {:ok, %{body | state: {:chunk, n}}}
      end
    end
  end

  defp line(:chunk_end, "", body), do: {:ok, %{body | state: :size}}
  defp line(:chunk_end, _line, _body), do: malformed("a chunk doesn't end with CRLF")
  defp line({:trailers, _}, "", body), do: {:ok, %{body | state: :done}}

  defp line({:trailers, budget}, line, body) do
    with {:ok, {name, _value}} <- field(line) do
      if Request.reserved?(name),
        do: malformed("a trailer holds the field #{name}, which frames a message"),
        else: {:ok, %{body | state: {:trailers, budget - byte_size(line) - 2}}}
    end
  end

  # chunk-size [ chunk-ext ], where a size has at most 16 hex digits. We
  # check the extensions' form and ignore their meaning.
  defp chunk_size(line) do
    pattern =
      ~r/\A([0-9A-Fa-f]{1,16})(?:[ \t]*;[ \t]*[!#$%&'*+\-.^_`|~0-9A-Za-z]+(?:[ \t]*=[ \t]*(?:[!#$%&'*+\-.^_`|~0-9A-Za-z]+|"(?:[\t \x21\x23-\x5b\x5d-\x7e\x80-\xff]|\\[\t\x20-\x7e\x80-\xff])*"))?)*[ \t]*\z/

    case Regex.run(pattern, line) do
      [_, hex] -> {:ok, String.to_integer(hex, 16)}
      nil -> malformed("a chunk-size line doesn't parse")
    end
  end

  # Returns `{:ok, {lowercase_name, value}}` for a header or trailer line,
  # or `{:error, reason, message}`. A line that starts with a space or tab
  # is obsolete line folding, which we refuse rather than join.
  def field(line) do
    case Regex.run(~r/\A([!#$%&'*+\-.^_`|~0-9A-Za-z]+):[ \t]*(.*?)[ \t]*\z/s, line) do
      [_, name, value] ->
        if value =~ ~r/[\x00-\x08\x0a-\x1f\x7f]/,
          do: malformed("a response header holds a control character"),
          else: {:ok, {String.downcase(name), value}}

      nil ->
        malformed("a response header line doesn't parse")
    end
  end

  # Returns the failure of a body longer than `limit`.
  def too_large(limit),
    do: {:error, "too_large", "the response body is over its limit of #{limit} bytes"}

  defp malformed(message), do: {:error, "malformed", message}
end
