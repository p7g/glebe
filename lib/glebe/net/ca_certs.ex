defmodule Glebe.Net.CACerts do
  @moduledoc """
  Loads the CA certificates that TLS connections trust by default.

  `get/0` loads the system's certificates the first time a TLS connection
  asks for them, and keeps them for the life of the node. A reference
  that never makes a TLS connection never loads them, so a program that
  can't read the system's store (inside the macOS sandbox, which can't
  read the Keychain) still talks plain HTTP and plain TCP.
  """

  @fallback "/etc/ssl/cert.pem"
  @key {__MODULE__, :cacerts}

  @typedoc "CA certificates, as the `:cacerts` option of `:ssl` takes them."
  @type cacerts :: [term()]

  @doc """
  Returns `{:ok, cacerts}`, the system's CA certificates, or
  `{:error, message}` when neither the system's store nor
  `#{@fallback}` yields any. Loads them on the first successful call and
  returns the same certificates from then on; a failure isn't kept, so a
  later call tries again.
  """
  @spec get() :: {:ok, cacerts()} | {:error, String.t()}
  def get do
    case :persistent_term.get(@key, nil) do
      nil ->
        with {:ok, cacerts} <- load() do
          :persistent_term.put(@key, cacerts)
          {:ok, cacerts}
        end

      cacerts ->
        {:ok, cacerts}
    end
  end

  @doc """
  Returns `{:ok, cacerts}` from `system`, a zero-arity function that
  returns certificates the way `:public_key.cacerts_get/0` does, or else
  from the PEM file at `fallback`. Returns `{:error, message}` when
  neither yields a certificate. Never raises, and keeps nothing.
  """
  @spec load((-> cacerts()), Path.t()) :: {:ok, cacerts()} | {:error, String.t()}
  def load(system \\ &:public_key.cacerts_get/0, fallback \\ @fallback) do
    with {:error, system_reason} <- from_system(system),
         {:error, file_reason} <- from_file(fallback) do
      {:error,
       "no CA certificates to verify the server with: " <>
         "the system's store failed (#{system_reason}) and #{file_reason}"}
    end
  end

  # Catch everything `system` may throw. Inside the macOS sandbox OTP's
  # `:pubkey_os_cacerts` fails to read the Keychain and raises a
  # `FunctionClauseError` from `conv_error_reason/1` instead of
  # returning an error.
  defp from_system(system) do
    case system.() do
      [_ | _] = cacerts -> {:ok, cacerts}
      _ -> {:error, "it holds no certificates"}
    end
  rescue
    error -> {:error, Exception.message(error)}
  catch
    kind, reason -> {:error, "#{kind}: #{inspect(reason)}"}
  end

  defp from_file(path) do
    case File.read(path) do
      {:ok, pem} ->
        case pem_certificates(pem) do
          [_ | _] = ders -> {:ok, ders}
          [] -> {:error, "#{path} holds no certificates"}
        end

      {:error, reason} ->
        {:error, "#{path} can't be read: #{:file.format_error(reason)}"}
    end
  end

  defp pem_certificates(pem) do
    for {:Certificate, der, :not_encrypted} <- :public_key.pem_decode(pem), do: der
  rescue
    _ -> []
  end
end
