defmodule Glebe.SecretsTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Glebe.{Code, HTTP, Runtime, Secrets, Store, Value}
  alias Glebe.Test.HTTPServer

  # A fake value. No test holds a real credential.
  @value "sk-fake-7d41c0-secret"

  @loopback ["127.0.0.0/8"]

  @keeper """
  import "glebe/secrets"
  import "glebe/http"
  import "glebe/store"

  actor Keeper {
    held = nil

    on take(secrets, name) {
      this.held = Secrets.get(secrets, name)
      return this.held
    }

    on held() {
      return this.held
    }

    on shown() {
      return (inspect(this.held), string(this.held), type(this.held), inspect([this.held, {"k": this.held}]))
    }

    on failures(store) {
      let found = []
      for attempt in [:add, :index, :json, :compare, :store, :for] {
        try {
          if attempt == :add {
            List.push(found, this.held + "x")
          } else if attempt == :index {
            List.push(found, this.held[0])
          } else if attempt == :json {
            List.push(found, JSON.encode({"key": this.held}))
          } else if attempt == :compare {
            List.push(found, this.held < this.held)
          } else if attempt == :store {
            Store.put(store, "k", this.held)
          } else {
            for c in this.held {
              List.push(found, c)
            }
          }
          List.push(found, "no error")
        } catch err {
          List.push(found, err["kind"] + ": " + err["message"])
        }
      }
      return found
    }

    on evaluated() {
      return (eval("s", {"s": this.held}), eval("inspect(s)", {"s": this.held}))
    }

    on raise_it() {
      raise {"kind": "oops", "message": "failed with " + inspect(this.held), "secret": this.held}
    }

    on pass(to) {
      return call(to, (:take_value, this.held))
    }

    on take_value(value) {
      this.held = value
      return value == this.held
    }

    on verify(data, mac) {
      try {
        return Bytes.hmac_verify(:sha256, this.held, data, mac)
      } catch err {
        return (err["kind"], err["message"])
      }
    }

    on sign(data) {
      try {
        return Bytes.hmac(:sha256, this.held, data)
      } catch err {
        return (err["kind"], err["message"])
      }
    }

    on post(http, url, headers) {
      try {
        let response = Http.request(http, {"url": url, "limit": 1000, "headers": headers, "redirects": 1})
        return response[2]
      } catch err {
        return (err["kind"], err["sent"], err["reason"], err["message"])
      }
    }
  }
  """

  setup do
    {:ok, rt} = Runtime.start_link()
    {:ok, _} = Code.load(rt, %{"keeper" => @keeper})
    %{rt: rt}
  end

  defp secrets(rt, origins \\ ["https://api.example.com"]) do
    {:ok, secrets} =
      Secrets.start(rt,
        secrets: %{
          "api" => %{"value" => @value, "origins" => origins},
          "other" => %{"value" => "other-fake-value", "origins" => []}
        }
      )

    secrets
  end

  defp keeper(rt) do
    {:ok, keeper, _} = Runtime.spawn_root(rt, "keeper.Keeper")
    keeper
  end

  # Returns everything a process holds that a debugger or crash report
  # could print: its state, its dictionary (where heaps live) and its
  # messages.
  defp process_dump(pid) do
    info = Process.info(pid, [:dictionary, :messages])
    inspect(info, limit: :infinity, printable_limit: :infinity)
  end

  describe "a secret in guest code" do
    test "never shows its value in fields, inspect, string or errors", %{rt: rt} do
      secrets = secrets(rt)
      keeper = keeper(rt)

      assert {:ok, %Glebe.Secret{name: "api", origins: ["https://api.example.com"]} = secret} =
               Runtime.call(rt, keeper, {:take, secrets, "api"})

      refute inspect(secret) =~ @value
      assert inspect(secret) == "#Glebe.Secret<api>"
      refute :erlang.term_to_binary(secret) =~ @value

      assert {:ok, {"<secret api>", "<secret api>", "secret", list}} =
               Runtime.call(rt, keeper, {:shown})

      assert list == ~s([<secret api>, {"k": <secret api>}])

      {:ok, store} = Store.start(rt, Store.Memory)
      {:ok, found} = Runtime.call(rt, keeper, {:failures, store})
      assert length(found) == 6
      refute Enum.any?(found, &(&1 =~ @value))
      refute "no error" in found
      assert Enum.at(found, 4) =~ "bad_value: a store can't keep a secret"

      refute process_dump(keeper.pid) =~ @value
    end

    test "survives eval and messages between actors without opening", %{rt: rt} do
      secrets = secrets(rt)
      keeper = keeper(rt)
      other = keeper(rt)
      {:ok, secret} = Runtime.call(rt, keeper, {:take, secrets, "api"})

      assert {:ok, {^secret, "<secret api>"}} = Runtime.call(rt, keeper, {:evaluated})
      assert {:ok, true} = Runtime.call(rt, keeper, {:pass, other})
      assert {:ok, ^secret} = Runtime.call(rt, other, {:held})
      refute process_dump(other.pid) =~ @value
    end

    test "packs as a handle without its value", %{rt: rt} do
      secrets = secrets(rt)
      {:ok, secret} = Runtime.call(rt, secrets, {:get, "api"})

      {packed, _count} =
        Glebe.Heap.scratch(fn ->
          {value, heap} =
            Value.from_elixir(%{"key" => secret, "list" => [secret]}, Glebe.Heap.new())

          Value.pack(value, heap, 100)
        end)

      refute inspect(packed, limit: :infinity) =~ @value
      refute :erlang.term_to_binary(packed) =~ @value

      assert {:ok, %{"key" => ^secret, "list" => [^secret]}} =
               Value.packed_to_elixir_result(packed)
    end

    test "an error that holds one logs without its value", %{rt: rt} do
      secrets = secrets(rt)
      keeper = keeper(rt)
      {:ok, _} = Runtime.call(rt, keeper, {:take, secrets, "api"})

      log =
        capture_log(fn ->
          assert {:error, %{"kind" => "oops", "message" => message, "secret" => secret}} =
                   Runtime.call(rt, keeper, {:raise_it})

          refute message =~ @value
          assert %Glebe.Secret{} = secret
          :ok = Runtime.send(rt, keeper, {:raise_it})
          Process.sleep(100)
        end)

      assert log =~ "Glebe.Secret<api>"
      refute log =~ @value
    end
  end

  describe "the secrets actor" do
    test "gets, lists and narrows by name", %{rt: rt} do
      secrets = secrets(rt)
      assert {:ok, ["api", "other"]} = Runtime.call(rt, secrets, {:names})
      assert {:ok, only} = Runtime.call(rt, secrets, {:only, ["api", "missing"]})
      assert {:ok, ["api"]} = Runtime.call(rt, only, {:names})
      assert {:ok, %Glebe.Secret{name: "api"}} = Runtime.call(rt, only, {:get, "api"})

      assert {:error, %{"kind" => "not_found"}} = Runtime.call(rt, only, {:get, "other"})
      assert {:ok, narrower} = Runtime.call(rt, only, {:only, ["other"]})
      assert {:ok, []} = Runtime.call(rt, narrower, {:names})

      refute process_dump(secrets.pid) =~ @value
      refute inspect(Glebe.Describe.reference(secrets.pid, secrets.gates)) =~ @value
    end

    test "checks what it starts with and never quotes a value", %{rt: rt} do
      for {secret, expected} <- [
            {%{"value" => "", "origins" => []}, "value is a non-empty string"},
            {%{"value" => @value, "origins" => "https://a.example"}, "origins are a list"},
            {%{"value" => @value, "origins" => ["https://a.example/path"]}, "origin"},
            {%{"value" => @value}, "is a map"}
          ] do
        assert {:error, %{"kind" => "type", "message" => message}} =
                 Secrets.start(rt, secrets: %{"api" => secret})

        assert message =~ expected
        refute message =~ @value
      end
    end
  end

  describe "a secret as an HMAC key" do
    setup %{rt: rt} do
      {:ok, secrets} =
        Secrets.start(rt,
          secrets: %{
            "api" => %{"value" => @value, "origins" => ["https://api.example.com"]},
            "webhook" => %{"value" => @value, "origins" => [], "hmac" => "verify"},
            "signer" => %{"value" => @value, "origins" => [], "hmac" => "sign"}
          }
        )

      %{secrets: secrets, mac: :crypto.mac(:hmac, :sha256, @value, "payload")}
    end

    test "checks a MAC when its record allows verifying", %{rt: rt, secrets: secrets, mac: mac} do
      keeper = keeper(rt)
      {:ok, _} = Runtime.call(rt, keeper, {:take, secrets, "webhook"})

      assert {:ok, true} = Runtime.call(rt, keeper, {:verify, "payload", %Glebe.Bytes{data: mac}})

      assert {:ok, false} =
               Runtime.call(rt, keeper, {:verify, "payloaD", %Glebe.Bytes{data: mac}})

      short = binary_part(mac, 0, 16)

      assert {:ok, false} =
               Runtime.call(rt, keeper, {:verify, "payload", %Glebe.Bytes{data: short}})

      assert {:ok, false} = Runtime.call(rt, keeper, {:verify, "payload", ""})

      assert {:ok, {"type", message}} = Runtime.call(rt, keeper, {:sign, "payload"})
      assert message =~ "doesn't allow making them"
      refute message =~ @value
      refute process_dump(keeper.pid) =~ @value
    end

    test "makes a MAC only when its record allows signing", %{rt: rt, secrets: secrets, mac: mac} do
      keeper = keeper(rt)
      {:ok, _} = Runtime.call(rt, keeper, {:take, secrets, "signer"})

      assert {:ok, %Glebe.Bytes{data: ^mac}} = Runtime.call(rt, keeper, {:sign, "payload"})
      assert {:ok, true} = Runtime.call(rt, keeper, {:verify, "payload", %Glebe.Bytes{data: mac}})
    end

    test "is refused for a secret whose record allows neither", %{rt: rt, secrets: secrets} do
      keeper = keeper(rt)
      {:ok, _} = Runtime.call(rt, keeper, {:take, secrets, "api"})

      for message <- [{:verify, "payload", ""}, {:sign, "payload"}] do
        assert {:ok, {"type", text}} = Runtime.call(rt, keeper, message)
        assert text =~ "the secret api's record doesn't allow it as an HMAC key"
        refute text =~ @value
      end
    end

    test "costs the same fuel whatever the secret's length", %{rt: rt} do
      {:ok, secrets} =
        Secrets.start(rt,
          secrets: %{
            "short" => %{"value" => "k", "origins" => [], "hmac" => "verify"},
            "long" => %{"value" => String.duplicate("k", 60), "origins" => [], "hmac" => "verify"}
          }
        )

      source = ~s|fn main(key) { return Bytes.hmac_verify(:sha256, key, "payload", "") }|

      spent =
        for name <- ["short", "long"] do
          {:ok, secret} = Runtime.call(rt, secrets, {:get, name})
          {:ok, false, fuel} = Glebe.TestRun.fuel(source, "main", [secret])
          fuel
        end

      assert [same, same] = spent
    end

    test "checks a MAC with a plain key too", %{rt: rt, mac: mac} do
      keeper = keeper(rt)
      {:ok, _} = Runtime.call(rt, keeper, {:take_value, @value})
      assert {:ok, true} = Runtime.call(rt, keeper, {:verify, "payload", %Glebe.Bytes{data: mac}})
    end

    test "is checked when the secrets actor starts", %{rt: rt} do
      assert {:error, %{"kind" => "type", "message" => message}} =
               Secrets.start(rt,
                 secrets: %{"w" => %{"value" => @value, "origins" => [], "hmac" => "both"}}
               )

      assert message == ~s(the secret w's "hmac" is "verify" or "sign")
    end
  end

  describe "a secret in an HTTP request" do
    test "reaches only an origin it is bound to", %{rt: rt} do
      server = HTTPServer.start(fn _req, conn -> HTTPServer.respond(conn, 200, [], "ok") end)
      secrets = secrets(rt, [server.origin])
      {:ok, http} = HTTP.start(rt, addresses: @loopback)
      keeper = keeper(rt)
      {:ok, secret} = Runtime.call(rt, keeper, {:take, secrets, "api"})

      assert {:ok, "ok"} =
               Runtime.call(rt, keeper, {:post, http, server.url, %{"x-api-key" => secret}})

      assert_received {:http_request, _, seen}
      assert HTTPServer.header(seen, "x-api-key") == @value

      assert {:ok, "ok"} =
               Runtime.call(
                 rt,
                 keeper,
                 {:post, http, server.url, %{"authorization" => ["Bearer ", secret]}}
               )

      assert_received {:http_request, _, seen}
      assert HTTPServer.header(seen, "authorization") == "Bearer " <> @value
    end

    test "is refused for an origin it isn't bound to", %{rt: rt} do
      server = HTTPServer.start(fn _req, conn -> HTTPServer.respond(conn, 200, [], "ok") end)
      secrets = secrets(rt, ["https://api.example.com"])
      {:ok, http} = HTTP.start(rt, addresses: @loopback)
      keeper = keeper(rt)
      {:ok, secret} = Runtime.call(rt, keeper, {:take, secrets, "api"})

      for headers <- [%{"x-api-key" => secret}, %{"authorization" => ["Bearer ", secret]}] do
        assert {:ok, {"http", "not_sent", "forbidden", message}} =
                 Runtime.call(rt, keeper, {:post, http, server.url, headers})

        assert message =~ "the secret api isn't bound to #{server.origin}"
        refute message =~ @value
      end

      refute_received {:http_request, _, _}
    end

    test "is dropped on a redirect to an origin it isn't bound to", %{rt: rt} do
      elsewhere = HTTPServer.start(fn _req, conn -> HTTPServer.respond(conn, 200, [], "away") end)

      bound =
        HTTPServer.start(fn _req, conn ->
          HTTPServer.respond(conn, 302, [{"location", elsewhere.url}], "")
        end)

      secrets = secrets(rt, [bound.origin])
      {:ok, http} = HTTP.start(rt, addresses: @loopback)
      keeper = keeper(rt)
      {:ok, secret} = Runtime.call(rt, keeper, {:take, secrets, "api"})

      assert {:ok, "away"} =
               Runtime.call(
                 rt,
                 keeper,
                 {:post, http, bound.url, %{"x-api-key" => secret, "x-plain" => "kept"}}
               )

      bound_port = bound.port
      assert_received {:http_request, ^bound_port, first}
      assert HTTPServer.header(first, "x-api-key") == @value
      elsewhere_port = elsewhere.port
      assert_received {:http_request, ^elsewhere_port, second}
      assert HTTPServer.header(second, "x-api-key") == nil
      assert HTTPServer.header(second, "x-plain") == "kept"
    end

    test "fails once the secrets actor's runtime has stopped", %{rt: rt} do
      server = HTTPServer.start(fn _req, conn -> HTTPServer.respond(conn, 200, [], "ok") end)
      {:ok, other_rt} = Runtime.start_link()
      secrets = secrets(other_rt, [server.origin])
      {:ok, secret} = Runtime.call(other_rt, secrets, {:get, "api"})
      Runtime.stop(other_rt)

      {:ok, http} = HTTP.start(rt, addresses: @loopback)
      keeper = keeper(rt)
      {:ok, true} = Runtime.call(rt, keeper, {:take_value, secret})

      assert {:ok, {"http", "not_sent", "forbidden", message}} =
               Runtime.call(rt, keeper, {:post, http, server.url, %{"x-api-key" => secret}})

      assert message =~ "no longer held"
      refute_received {:http_request, _, _}
    end
  end
end
