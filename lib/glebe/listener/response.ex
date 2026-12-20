defmodule Glebe.Listener.Response do
  @moduledoc false
  # Checks the responses guest code gives the listener, and writes
  # responses as HTTP/1.1.

  alias Glebe.HTTP.Request

  # The listener writes these itself, or they frame the message or
  # belong to one hop.
  @reserved ~w(connection content-length date keep-alive proxy-connection te trailer
               transfer-encoding upgrade)

  @max_fields 100

  @reasons %{
    200 => "OK",
    201 => "Created",
    202 => "Accepted",
    204 => "No Content",
    301 => "Moved Permanently",
    302 => "Found",
    303 => "See Other",
    304 => "Not Modified",
    307 => "Temporary Redirect",
    308 => "Permanent Redirect",
    400 => "Bad Request",
    401 => "Unauthorized",
    403 => "Forbidden",
    404 => "Not Found",
    405 => "Method Not Allowed",
    408 => "Request Timeout",
    409 => "Conflict",
    413 => "Content Too Large",
    415 => "Unsupported Media Type",
    417 => "Expectation Failed",
    422 => "Unprocessable Content",
    429 => "Too Many Requests",
    431 => "Request Header Fields Too Large",
    500 => "Internal Server Error",
    501 => "Not Implemented",
    502 => "Bad Gateway",
    503 => "Service Unavailable",
    504 => "Gateway Timeout",
    505 => "HTTP Version Not Supported"
  }

  @doc """
  Returns `{:ok, response}` for `(status, headers, body)` from guest code,
  or `{:error, message}`. `response` is a map with `:status`, `:headers`
  as `{name, value}` pairs in order, and `:body` as a binary.
  """
  def new({status, headers, body}) do
    with {:ok, status} <- status(status),
         {:ok, headers} <- headers(headers),
         {:ok, body} <- body(body) do
      {:ok, %{status: status, headers: headers, body: body}}
    end
  end

  def new(_other),
    do: {:error, "a response is a tuple (status, headers, body)"}

  @doc "Returns a plain-text response the listener makes itself."
  def plain(status, text),
    do: %{status: status, headers: [{"content-type", "text/plain; charset=utf-8"}], body: text}

  @doc """
  Returns `response` as iodata for a request with `method`. With `close`
  true, the response says the connection closes after it.
  """
  def encode(response, method, close) do
    %{status: status, headers: headers, body: body} = response
    # RFC 9110: a 204 or 304 has no body and a 204 no Content-Length; a
    # HEAD response has the length the GET would have, and no body.
    bodiless = status in [204, 304]
    send_body = not bodiless and method != "HEAD"

    [
      "HTTP/1.1 ",
      Integer.to_string(status),
      " ",
      Map.get(@reasons, status, ""),
      "\r\ndate: ",
      date(),
      "\r\n",
      if(bodiless, do: [], else: ["content-length: ", Integer.to_string(byte_size(body)), "\r\n"]),
      if(close, do: "connection: close\r\n", else: []),
      Enum.map(headers, fn {name, value} -> [name, ": ", value, "\r\n"] end),
      "\r\n",
      if(send_body, do: body, else: [])
    ]
  end

  defp status(status) when is_integer(status) and status >= 200 and status <= 599,
    do: {:ok, status}

  defp status(_), do: {:error, "a response's status is an integer from 200 to 599"}

  defp headers(map) when is_map(map), do: map |> Enum.sort() |> headers()

  defp headers(list) when is_list(list) and length(list) > @max_fields,
    do: {:error, "a response has at most #{@max_fields} headers"}

  defp headers(list) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn
      {name, value}, {:ok, acc} ->
        case header(name, value) do
          {:ok, field} -> {:cont, {:ok, [field | acc]}}
          error -> {:halt, error}
        end

      _other, _acc ->
        {:halt, {:error, "a response's headers are a map, or a list of (name, value) tuples"}}
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  defp headers(_),
    do: {:error, "a response's headers are a map, or a list of (name, value) tuples"}

  # Check each field as the HTTP client checks a guest's request fields.
  defp header(name, value) when is_binary(name) and is_binary(value) do
    lower = String.downcase(name)

    cond do
      not Request.token?(name) ->
        {:error, "the header name #{inspect(name)} isn't a token"}

      lower in @reserved ->
        {:error, "the header #{name} is the listener's to write"}

      not field_value?(value) ->
        {:error,
         "the value of the header #{name} holds a control character (such as CR, LF or NUL) " <>
           "or space around it"}

      true ->
        {:ok, {lower, value}}
    end
  end

  defp header(name, _value) when is_binary(name),
    do: {:error, "the value of the header #{inspect(name)} isn't a string"}

  defp header(_name, _value), do: {:error, "a header name is a string"}

  @doc """
  Returns true when `value` is a field value: visible bytes, with spaces
  and tabs between them but not around them, and no other control byte.
  """
  def field_value?(value) do
    not String.match?(value, ~r/[\x00-\x08\x0a-\x1f\x7f]/) and
      not String.match?(value, ~r/\A[ \t]|[ \t]\z/)
  end

  defp body(nil), do: {:ok, ""}
  defp body(text) when is_binary(text), do: {:ok, text}
  defp body(%Glebe.Bytes{data: data}), do: {:ok, data}
  defp body(_), do: {:error, "a response's body is a string, bytes or nil"}

  @days ~w(Mon Tue Wed Thu Fri Sat Sun)
  @months ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)

  # Returns the current time as an HTTP date (RFC 9110 IMF-fixdate).
  defp date do
    {{y, mo, d}, {h, mi, s}} = :calendar.universal_time()
    day = Enum.at(@days, :calendar.day_of_the_week(y, mo, d) - 1)
    month = Enum.at(@months, mo - 1)
    "#{day}, #{pad(d)} #{month} #{y} #{pad(h)}:#{pad(mi)}:#{pad(s)} GMT"
  end

  defp pad(n), do: n |> Integer.to_string() |> String.pad_leading(2, "0")
end
