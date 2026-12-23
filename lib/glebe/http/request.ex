defmodule Glebe.HTTP.Request do
  @moduledoc false
  # Checks a guest's request map and URLs, and returns them in the form
  # `Glebe.HTTP.Client` sends. Every refusal is a `type` error whose
  # message quotes no header value, since a value may be a credential.
  # A field whose value holds a secret keeps the secret unopened until
  # `open/2` opens it for the origin of one hop.

  defstruct [
    :method,
    :url,
    :headers,
    :body,
    :limit,
    :deadline,
    :stall,
    :redirects,
    bytes: false,
    allow_unmarked_end: false
  ]

  @methods ~w(GET HEAD POST PUT PATCH DELETE OPTIONS)
  @bodyless ~w(GET HEAD)

  # Fields that frame or route a message, which the client writes itself,
  # and hop-by-hop fields that would change how it reads the response.
  @reserved ~w(host content-length transfer-encoding connection keep-alive
               proxy-connection te trailer upgrade expect http2-settings)

  # Fields a redirect to another origin drops (RFC 9110 §15.4).
  @origin_bound ~w(authorization cookie proxy-authorization)

  @fields ~w(method url headers body limit deadline stall redirects bytes allow_unmarked_end)

  @doc false
  def origin_bound, do: @origin_bound

  @doc false
  # Returns true when `name`, lowercase, is a field that frames a message
  # or belongs to one hop.
  def reserved?(name), do: name in @reserved

  # Returns `{:ok, request}` for the guest's request map `map`, checked
  # against `config` (`max_body`, `max_deadline`, `stall`, `max_stall`),
  # or `{:error, message}`. Stall limits are in milliseconds.
  def new(map, config) when is_map(map) do
    with :ok <- known_fields(map),
         {:ok, method} <- method(Map.get(map, "method", "GET")),
         {:ok, url} <- url(Map.get(map, "url")),
         {:ok, headers} <- headers(Map.get(map, "headers", %{})),
         {:ok, body} <- body(Map.get(map, "body"), method),
         {:ok, limit} <- limit(Map.get(map, "limit"), config.max_body),
         {:ok, deadline} <- deadline(Map.get(map, "deadline", 30), config.max_deadline),
         {:ok, stall} <- stall(Map.get(map, "stall"), config.stall, config.max_stall),
         {:ok, redirects} <- redirects(Map.get(map, "redirects", 0)),
         {:ok, bytes} <- flag(map, "bytes"),
         {:ok, allow_unmarked_end} <- flag(map, "allow_unmarked_end") do
      {:ok,
       %__MODULE__{
         method: method,
         url: url,
         headers: headers,
         body: body,
         limit: limit,
         deadline: deadline,
         stall: stall,
         redirects: redirects,
         bytes: bytes,
         allow_unmarked_end: allow_unmarked_end
       }}
    end
  end

  def new(_other, _config), do: {:error, "a request is a map"}

  defp known_fields(map) do
    case Enum.reject(Map.keys(map), &(&1 in @fields)) do
      [] ->
        :ok

      [key | _] ->
        {:error,
         "a request has no field #{inspect(key)}; its fields are #{Enum.join(@fields, ", ")}"}
    end
  end

  defp method(m) when m in @methods, do: {:ok, m}

  defp method(m) when is_binary(m),
    do: {:error, "the method #{inspect(m)} isn't one of #{Enum.join(@methods, ", ")}"}

  defp method(_), do: {:error, "a request's method is a string"}

  defp body(nil, _method), do: {:ok, nil}

  defp body(%Glebe.Bytes{data: data}, method), do: body(data, method)

  defp body(body, method) when is_binary(body) do
    if method in @bodyless,
      do: {:error, "a #{method} request has no body"},
      else: {:ok, body}
  end

  defp body(_, _), do: {:error, "a request's body is a string, bytes or nil"}

  # Returns `{:ok, flag}` for an optional field that is true or false.
  defp flag(map, name) do
    case Map.get(map, name, false) do
      flag when is_boolean(flag) -> {:ok, flag}
      _ -> {:error, "a request's #{name} is true or false"}
    end
  end

  defp limit(n, max) when is_integer(n) and n >= 0 and n <= max, do: {:ok, n}

  defp limit(nil, _max),
    do: {:error, "a request needs \"limit\", the most bytes of response body it accepts"}

  defp limit(_, max), do: {:error, "a request's limit is an integer from 0 to #{max}"}

  defp deadline(s, max) when is_number(s) and s > 0 and s <= max, do: {:ok, round(s * 1000)}

  defp deadline(_, max),
    do: {:error, "a request's deadline is a number of seconds above 0, at most #{max}"}

  defp stall(nil, default, _max), do: {:ok, default}

  defp stall(s, _default, max) when is_number(s) and s > 0 and s * 1000 <= max,
    do: {:ok, round(s * 1000)}

  defp stall(_, _default, max),
    do: {:error, "a request's stall is a number of seconds above 0, at most #{div(max, 1000)}"}

  defp redirects(n) when is_integer(n) and n >= 0 and n <= 10, do: {:ok, n}
  defp redirects(_), do: {:error, "a request's redirects is an integer from 0 to 10"}

  # ---------------------------------------------------------------------
  # Headers

  # Returns `{:ok, [{lowercase_name, name, value}]}` for a map from name to
  # value, sorted by name so the order doesn't depend on the map's.
  defp headers(map) when is_map(map) do
    map
    |> Enum.sort()
    |> Enum.reduce_while({:ok, []}, fn {name, value}, {:ok, acc} ->
      case header(name, value) do
        {:ok, header} -> {:cont, {:ok, [header | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  defp headers(_), do: {:error, "a request's headers are a map from name to value"}

  @doc false
  # Returns `{:ok, {lowercase_name, name, value}}` for one field a guest or
  # a host wrote, or `{:error, message}`.
  def header(name, value) when is_binary(name) and is_binary(value) do
    lower = String.downcase(name)

    cond do
      not token?(name) ->
        {:error, "the header name #{inspect(name)} isn't a token"}

      lower in @reserved ->
        {:error, "the header #{name} is the client's to write"}

      not field_value?(value) ->
        # Never quote the value: it may be a credential.
        {:error, control(name)}

      true ->
        {:ok, {lower, name, value}}
    end
  end

  # A value that holds a secret stays a list of parts, strings and
  # `Glebe.Secret`s, until `open/2` checks and joins it for one origin.
  def header(name, %Glebe.Secret{} = secret) when is_binary(name), do: header(name, [secret])

  def header(name, parts) when is_binary(name) and is_list(parts) and parts != [] do
    cond do
      not Enum.all?(parts, &(is_binary(&1) or is_struct(&1, Glebe.Secret))) ->
        {:error, not_a_value(name)}

      not Enum.any?(parts, &is_struct(&1, Glebe.Secret)) ->
        header(name, Enum.join(parts))

      true ->
        with {:ok, {lower, name, _}} <- header(name, "") do
          if Enum.any?(parts, &(is_binary(&1) and &1 =~ ~r/[\x00-\x08\x0a-\x1f\x7f]/)),
            do: {:error, control(name)},
            else: {:ok, {lower, name, parts}}
        end
    end
  end

  def header(name, _value) when is_binary(name), do: {:error, not_a_value(name)}

  def header(_name, _value), do: {:error, "a header name is a string"}

  defp not_a_value(name),
    do:
      "the value of the header #{inspect(name)} isn't a string, a secret or a list of strings and secrets"

  defp control(name),
    do:
      "the value of the header #{name} holds a control character (such as CR, LF or NUL) " <>
        "or space around it"

  @doc false
  # Returns `:ok` when every secret in `headers` is bound to `origin`, or
  # `{:error, message}` naming the first that isn't.
  def bound(headers, origin) do
    case Enum.find(secrets(headers), &(not Glebe.Secret.bound?(&1, origin))) do
      nil -> :ok
      secret -> {:error, "the secret #{secret.name} isn't bound to #{origin_text(origin)}"}
    end
  end

  @doc false
  # Returns `headers` without the fields that hold a secret not bound to
  # `origin`.
  def drop_unbound(headers, origin) do
    Enum.reject(headers, &(bound([&1], origin) != :ok))
  end

  @doc false
  # Returns `{:ok, headers}` with each secret opened, for a request to
  # `origin`, or `{:error, message}` when a secret isn't bound to it, is
  # no longer held, or opens to a value that isn't a field value. No
  # message quotes a value.
  def open(headers, origin) do
    with :ok <- bound(headers, origin) do
      Enum.reduce_while(headers, {:ok, []}, fn
        {lower, name, parts}, {:ok, acc} when is_list(parts) ->
          case join(parts) do
            {:ok, value} ->
              if field_value?(value),
                do: {:cont, {:ok, [{lower, name, value} | acc]}},
                else: {:halt, {:error, control(name)}}

            error ->
              {:halt, error}
          end

        field, {:ok, acc} ->
          {:cont, {:ok, [field | acc]}}
      end)
      |> case do
        {:ok, acc} -> {:ok, Enum.reverse(acc)}
        error -> error
      end
    end
  end

  defp join(parts) do
    Enum.reduce_while(parts, {:ok, []}, fn
      part, {:ok, acc} when is_binary(part) ->
        {:cont, {:ok, [acc | part]}}

      secret, {:ok, acc} ->
        case Glebe.Secret.open(secret) do
          {:ok, value} -> {:cont, {:ok, [acc | value]}}
          error -> {:halt, error}
        end
    end)
    |> case do
      {:ok, iodata} -> {:ok, IO.iodata_to_binary(iodata)}
      error -> error
    end
  end

  defp secrets(headers) do
    for {_, _, parts} <- headers, is_list(parts), %Glebe.Secret{} = secret <- parts, do: secret
  end

  @doc false
  # Returns true when `name` is an RFC 9110 token.
  def token?(name), do: name =~ ~r/\A[!#$%&'*+\-.^_`|~0-9A-Za-z]+\z/

  # Returns true when `value` is a field value: visible bytes, with spaces
  # and tabs between them but not around them, and no other control byte.
  defp field_value?(""), do: true

  defp field_value?(value) do
    not String.match?(value, ~r/[\x00-\x08\x0a-\x1f\x7f]/) and
      not String.match?(value, ~r/\A[ \t]|[ \t]\z/)
  end

  # ---------------------------------------------------------------------
  # URLs

  @doc false
  # Returns `{:ok, url}` for URL text that an HTTP request can go to, or
  # `{:error, message}`. `url` holds the scheme, the host as written
  # (lowercase, an IPv6 address without brackets), the port, the request
  # target, and the origin `{scheme, host, port}` with the host's trailing
  # dot removed, for comparisons.
  def url(text) when is_binary(text) do
    with :ok <- printable(text),
         {:ok, uri} <- parse(text),
         {:ok, scheme} <- scheme(uri.scheme),
         :ok <- no_userinfo(uri.userinfo),
         {:ok, host} <- host(uri.host),
         {:ok, port} <- port(uri.port) do
      path = if uri.path in [nil, ""], do: "/", else: uri.path
      target = if uri.query, do: path <> "?" <> uri.query, else: path

      {:ok,
       %{
         scheme: scheme,
         host: host,
         port: port,
         target: target,
         origin: {scheme, String.trim_trailing(host, "."), port}
       }}
    end
  end

  def url(nil), do: {:error, "a request needs \"url\""}
  def url(_), do: {:error, "a URL is a string"}

  @doc false
  # Returns `{:ok, origin}` for an origin's text, such as
  # "https://api.example.com" or "http://127.0.0.1:8080", or
  # `{:error, message}`. The text may end in "/", but has no other path,
  # no query and no fragment.
  def origin(text) when is_binary(text) do
    with {:ok, uri} <- parse(text),
         :ok <- printable(text),
         true <- uri.path in [nil, "", "/"] and is_nil(uri.query) and is_nil(uri.fragment),
         {:ok, url} <- url(text) do
      {:ok, url.origin}
    else
      false -> {:error, "an origin has no path, query or fragment"}
      error -> error
    end
  end

  def origin(_), do: {:error, "an origin is a string, such as \"https://api.example.com\""}

  @doc false
  # Returns an origin as text.
  def origin_text({scheme, host, port}) do
    shown = if String.contains?(host, ":"), do: "[#{host}]", else: host
    default = if scheme == "https", do: 443, else: 80
    if port == default, do: "#{scheme}://#{shown}", else: "#{scheme}://#{shown}:#{port}"
  end

  # Refuse any byte outside printable ASCII, so nothing can end the
  # request line early or smuggle a second one.
  defp printable(text) do
    if text =~ ~r/\A[\x21-\x7e]+\z/, do: :ok, else: {:error, "a URL holds only printable ASCII"}
  end

  defp parse(text) do
    case URI.new(text) do
      {:ok, uri} -> {:ok, uri}
      {:error, _} -> {:error, "the URL doesn't parse"}
    end
  end

  defp scheme(scheme) when is_binary(scheme) do
    case String.downcase(scheme) do
      s when s in ["http", "https"] -> {:ok, s}
      _ -> {:error, "a URL's scheme is http or https"}
    end
  end

  defp scheme(_), do: {:error, "a URL needs a scheme, http or https"}

  # RFC 9110 §4.2.4 forbids sending user information: it leaks into logs,
  # and it makes https://bank.example@evil.example/ read as the bank's.
  defp no_userinfo(nil), do: :ok
  defp no_userinfo(_), do: {:error, "a URL can't hold user information"}

  defp host(host) when is_binary(host) and host != "" do
    # A % in the host would let two spellings of one host pass two
    # different checks.
    if String.contains?(host, "%"),
      do: {:error, "a URL's host can't hold %"},
      else: {:ok, String.downcase(host)}
  end

  defp host(_), do: {:error, "a URL needs a host"}

  defp port(port) when is_integer(port) and port >= 1 and port <= 65_535, do: {:ok, port}
  defp port(_), do: {:error, "a URL's port is from 1 to 65535"}
end
