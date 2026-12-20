defmodule Glebe.Secrets do
  @moduledoc """
  A native actor that hands out secrets: values guest code can hold and
  pass on but never read, each bound to the origins it may be sent to.

      {:ok, secrets} =
        Glebe.Secrets.start(rt,
          secrets: %{
            "anthropic" => %{"value" => key, "origins" => ["https://api.anthropic.com"]},
            "github-webhook" => %{"value" => token, "origins" => [], "hmac" => "verify"}
          }
        )

  Guest code sends it these messages, or calls the functions of the
  library module `glebe/secrets`, which send them:

    * `(:get, name)` - returns the secret named `name`. Raises
      `not_found` for a name the reference doesn't reach.
    * `(:names,)` - returns the names the reference reaches, sorted.
    * `(:only, names)` - returns a reference to the same actor that
      reaches only the secrets in the list `names` that this reference
      reaches. Nothing widens it.

  A secret reaches guest code as a value of its own kind (see
  `Glebe.Secret`). Guest code can store it in fields and send it, and
  `inspect` shows only its name. Its value stays in an ETS table this
  actor owns and never enters a guest heap, a message or a log. Two
  things open it:

    * `Glebe.HTTP` takes a secret as a header value and sends it only to
      an origin the secret is bound to.
    * `Bytes.hmac_verify(alg, key, data, mac)` takes a secret as `key`
      when its record has `"hmac"` set to `"verify"` or `"sign"`, and
      returns only whether `mac` matches. `Bytes.hmac(alg, key, data)`
      returns a MAC made with the secret, which another server might
      accept in place of the secret, so it takes one only when `"hmac"`
      is `"sign"`.

  The values live as long as this actor, which lives as long as its
  runtime. A secret kept after that opens to nothing.
  """

  @behaviour Glebe.Native

  alias Glebe.{Native, Secret}
  alias Glebe.HTTP.Request

  @doc """
  Starts the actor in the runtime `rt` with the option `:secrets`, a map
  from name to a map with `"value"`, a non-empty string, `"origins"`, a
  list of origins such as `"https://api.example.com"`, and optionally
  `"hmac"`, `"verify"` or `"sign"`, which lets `Bytes.hmac_verify`, or
  both it and `Bytes.hmac`, use the secret as a key.
  Returns what `Glebe.Native.start/3` returns, with a `type` error for a
  secret that isn't valid. No error quotes a value.
  """
  def start(rt, opts \\ []), do: Native.start(rt, __MODULE__, opts)

  @impl Native
  def init(opts) do
    with {:ok, secrets} <- secrets(Keyword.get(opts, :secrets, %{})) do
      table = :ets.new(__MODULE__, [:set, :protected, read_concurrency: true])

      handles =
        Map.new(secrets, fn {name, value, origins, hmac} ->
          :ets.insert(table, {name, value, hmac})
          {name, %Secret{name: name, origins: origins, table: table}}
        end)

      {:ok, %{secrets: handles}}
    end
  end

  # Returns `{:ok, [{name, value, origins, hmac}]}`, with each origin as
  # `Glebe.HTTP.Request.origin_text/1` writes it and `hmac` nil, :verify
  # or :sign, or `{:error, error}`.
  defp secrets(map) when is_map(map) do
    Enum.reduce_while(map, {:ok, []}, fn {name, secret}, {:ok, acc} ->
      case secret(name, secret) do
        {:ok, entry} -> {:cont, {:ok, [entry | acc]}}
        {:error, message} -> {:halt, {:error, type(message)}}
      end
    end)
  end

  defp secrets(_), do: {:error, type("secrets are a map from name to secret")}

  defp secret(name, %{"value" => value, "origins" => origins} = secret)
       when is_binary(name) and name != "" do
    hmac = Map.get(secret, "hmac")

    cond do
      not (is_binary(value) and value != "") ->
        {:error, "the secret #{name}'s value is a non-empty string"}

      not is_list(origins) ->
        {:error, "the secret #{name}'s origins are a list"}

      hmac not in [nil, "verify", "sign"] ->
        {:error, "the secret #{name}'s \"hmac\" is \"verify\" or \"sign\""}

      true ->
        Enum.reduce_while(origins, {:ok, []}, fn text, {:ok, acc} ->
          case Request.origin(text) do
            {:ok, origin} -> {:cont, {:ok, [Request.origin_text(origin) | acc]}}
            {:error, message} -> {:halt, {:error, "the secret #{name}'s origin: #{message}"}}
          end
        end)
        |> case do
          {:ok, texts} ->
            hmac = %{nil => nil, "verify" => :verify, "sign" => :sign}[hmac]
            {:ok, {name, value, texts |> Enum.uniq() |> Enum.sort(), hmac}}

          error ->
            error
        end
    end
  end

  defp secret(name, _secret) when is_binary(name) and name != "",
    do: {:error, "the secret #{name} is a map with \"value\" and \"origins\""}

  defp secret(_name, _secret), do: {:error, "a secret's name is a non-empty string"}

  # The state holds no guest values.
  @impl Native
  def references(_state), do: nil

  @impl Native
  def describe do
    %{
      "name" => "Secrets",
      "doc" =>
        "Hands out secrets, which guest code can pass on but not read. " <>
          "The module glebe/secrets wraps these messages.",
      "handlers" => [
        %{
          "name" => "get",
          "params" => ["name"],
          "doc" => "Returns the secret named `name`, which code can pass on but not read."
        },
        %{"name" => "names", "params" => [], "doc" => "Returns the names reached, sorted."},
        %{
          "name" => "only",
          "params" => ["names"],
          "doc" => "Returns a reference to this actor that reaches only the secrets in `names`."
        }
      ]
    }
  end

  @impl Native
  def handle_message(message, from, state) do
    reached = Native.facet(from)

    case message do
      {:get, name} when is_binary(name) ->
        case Map.fetch(state.secrets, name) do
          {:ok, secret} ->
            if reaches?(reached, name),
              do: {:reply, secret, state},
              else: {:error, not_found(name), state}

          :error ->
            {:error, not_found(name), state}
        end

      {:names} ->
        names = state.secrets |> Map.keys() |> Enum.filter(&reaches?(reached, &1)) |> Enum.sort()
        {:reply, names, state}

      {:only, names} when is_list(names) ->
        if Enum.all?(names, &is_binary/1) do
          only = names |> MapSet.new() |> MapSet.intersection(reached || MapSet.new(names))
          {:reply, Native.facet_ref(only), state}
        else
          {:error, type("(:only, names) takes a list of strings"), state}
        end

      {:get, _} ->
        {:error, type("a secret's name is a string"), state}

      {:only, _} ->
        {:error, type("(:only, names) takes a list of strings"), state}

      _ ->
        {:error,
         %{
           "kind" => "no_handler",
           "message" => "a secrets reference takes (:get, name), (:names,) and (:only, names)"
         }, state}
    end
  end

  # A reference's facet is the set of names it reaches, or nil for all.
  defp reaches?(nil, _name), do: true
  defp reaches?(names, name), do: MapSet.member?(names, name)

  defp not_found(name), do: %{"kind" => "not_found", "message" => "no secret named #{name}"}

  defp type(message), do: %{"kind" => "type", "message" => message}
end
