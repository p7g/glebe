defmodule Glebe.Net.CACertsTest do
  use ExUnit.Case, async: true

  alias Glebe.Net.CACerts

  setup do
    dir = Path.join(System.tmp_dir!(), "ca_certs_test_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  # Returns a PEM file's text holding one self-signed certificate, and
  # that certificate's DER bytes.
  defp pem do
    %{cert: der} = :public_key.pkix_test_root_cert(~c"test root", [])
    {:public_key.pem_encode([{:Certificate, der, :not_encrypted}]), der}
  end

  test "returns the system's certificates when they load", %{dir: dir} do
    assert {:ok, [:a_cert]} = CACerts.load(fn -> [:a_cert] end, Path.join(dir, "missing.pem"))
  end

  test "falls back to the file when the system's store fails", %{dir: dir} do
    {text, der} = pem()
    path = Path.join(dir, "cert.pem")
    File.write!(path, text)

    # Inside the macOS sandbox OTP raises a FunctionClauseError.
    raises = fn ->
      raise FunctionClauseError,
        module: :pubkey_os_cacerts,
        function: :conv_error_reason,
        arity: 1
    end

    assert {:ok, [^der]} = CACerts.load(raises, path)
    assert {:ok, [^der]} = CACerts.load(fn -> exit(:no_keychain) end, path)
    assert {:ok, [^der]} = CACerts.load(fn -> throw(:no_keychain) end, path)
    assert {:ok, [^der]} = CACerts.load(fn -> {:error, :enoent} end, path)
    assert {:ok, [^der]} = CACerts.load(fn -> [] end, path)
  end

  test "returns an error when neither loads", %{dir: dir} do
    raises = fn -> raise "no keychain" end
    assert {:error, message} = CACerts.load(raises, Path.join(dir, "missing.pem"))
    assert message =~ "no keychain"
    assert message =~ "missing.pem"

    garbage = Path.join(dir, "garbage.pem")
    File.write!(garbage, "not a certificate")
    assert {:error, message} = CACerts.load(raises, garbage)
    assert message =~ "holds no certificates"
  end

  test "get/0 returns the same certificates each time" do
    assert {:ok, first} = CACerts.get()
    assert {:ok, ^first} = CACerts.get()
  end
end
