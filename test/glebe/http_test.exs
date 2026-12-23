defmodule Glebe.HTTPTest do
  use ExUnit.Case, async: true

  # The TLS tests make :ssl log refused handshakes.
  @moduletag :capture_log

  alias Glebe.{Code, HTTP, Runtime}
  alias Glebe.HTTP.Address
  alias Glebe.Test.HTTPServer

  @secret "sk-test-5f3a9c-bound"

  # Every test server listens on 127.0.0.1, which only a policy naming
  # it reaches.
  @loopback ["127.0.0.0/8"]

  @agent """
  import "glebe/http"

  actor Agent {
    on get(http, url) {
      let response = Http.get(http, url, 1000)
      return (response[0], Http.header(response[1], "x-served-by"), response[2])
    }

    on failed(http, req) {
      try {
        Http.request(http, req)
      } catch err {
        return (err["kind"], err["sent"], err["reason"])
      }
    }

    on scoped(http, origin, url) {
      let scoped = Http.scope(http, origin)
      return Http.get(scoped, url, 1000)[2]
    }
  }
  """

  setup do
    {:ok, rt} = Runtime.start_link()
    %{rt: rt}
  end

  defp start(rt, opts \\ []) do
    {:ok, http} = HTTP.start(rt, opts)
    http
  end

  defp request(rt, http, req), do: Runtime.call(rt, http, {:request, req}, timeout: 10_000)

  defp ok(body \\ "ok"), do: fn _req, conn -> HTTPServer.respond(conn, 200, [], body) end

  # Returns a handler that writes `response` as it is.
  defp raw(response), do: fn _req, conn -> HTTPServer.write(conn, response) end

  defp assert_refused(result, sent, reason) do
    assert {:error, %{"kind" => "http", "sent" => ^sent, "reason" => ^reason}} = result
  end

  describe "the default scope" do
    test "refuses loopback, private and link-local addresses", %{rt: rt} do
      server = HTTPServer.start(ok())
      http = start(rt)

      for url <- [
            server.url,
            "http://localhost:#{server.port}/",
            "http://10.1.2.3/",
            "http://172.16.0.1/",
            "http://192.168.1.1/",
            "http://100.64.0.1/",
            "http://169.254.169.254/latest/meta-data/",
            "http://0.0.0.0:#{server.port}/",
            "http://[::1]:#{server.port}/",
            "http://[fe80::1]/",
            "http://[fd00::1]/",
            "http://[::ffff:127.0.0.1]:#{server.port}/",
            "http://[::ffff:169.254.169.254]/",
            "http://[64:ff9b::7f00:1]:#{server.port}/",
            "http://[64:ff9b::a9fe:a9fe]/",
            "http://224.0.0.1/",
            "http://192.0.2.1/"
          ] do
        assert_refused(
          request(rt, http, %{"url" => url, "limit" => 100}),
          "not_sent",
          "forbidden"
        )
      end

      refute_received {:http_request, _, _}
    end

    test "a policy that names loopback reaches the test server", %{rt: rt} do
      server =
        HTTPServer.start(fn req, conn ->
          HTTPServer.respond(conn, 200, [{"X-Served-By", "test"}], "#{req.method} #{req.target}")
        end)

      http = start(rt, addresses: @loopback)

      assert {:ok, {200, headers, "GET /a?b=1"}} =
               request(rt, http, %{"url" => server.url <> "/a?b=1#frag", "limit" => 100})

      assert {"x-served-by", "test"} in headers
      assert_received {:http_request, _, req}
      assert HTTPServer.header(req, "host") == "127.0.0.1:#{server.port}"
    end
  end

  describe "addresses" do
    test "the public check" do
      for ip <- [{8, 8, 8, 8}, {1, 1, 1, 1}, {0x2606, 0x4700, 0, 0, 0, 0, 0, 0x1111}],
          do: assert(Address.public?(ip), inspect(ip))

      for ip <- [
            {127, 0, 0, 1},
            {10, 0, 0, 1},
            {172, 31, 255, 255},
            {198, 18, 0, 1},
            {255, 255, 255, 255},
            {0, 0, 0, 0, 0, 0, 0, 1},
            {0x2001, 0xDB8, 0, 0, 0, 0, 0, 1},
            {0xFF02, 0, 0, 0, 0, 0, 0, 1}
          ],
          do: refute(Address.public?(ip), inspect(ip))

      {:ok, public} = Address.policy([:public])
      refute Address.allowed?({0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 1}, public)
      refute Address.allowed?({0x64, 0xFF9B, 0, 0, 0, 0, 0xA9FE, 0xA9FE}, public)
      assert Address.allowed?({0x64, 0xFF9B, 0, 0, 0, 0, 0x0808, 0x0808}, public)

      {:ok, loopback} = Address.policy(@loopback)
      assert Address.allowed?({127, 0, 0, 1}, loopback)
      assert Address.allowed?({0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 1}, loopback)
      refute Address.allowed?({8, 8, 8, 8}, loopback)

      assert {:error, _} = Address.policy(["10.0.0.0/33"])
      assert {:error, _} = Address.policy([:anywhere])
    end

    test "a resolver option decides what a name resolves to", %{rt: rt} do
      server = HTTPServer.start(ok())

      resolver = fn
        ~c"internal.example", :inet, _ -> {:ok, [{10, 0, 0, 5}]}
        ~c"local.example", :inet, _ -> {:ok, [{127, 0, 0, 1}]}
        _, _, _ -> {:error, :nxdomain}
      end

      public = start(rt, resolver: resolver)
      loopback = start(rt, resolver: resolver, addresses: @loopback)
      url = &"http://#{&1}:#{server.port}/"

      assert_refused(
        request(rt, public, %{"url" => url.("internal.example"), "limit" => 10}),
        "not_sent",
        "forbidden"
      )

      assert_refused(
        request(rt, public, %{"url" => url.("nowhere.example"), "limit" => 10}),
        "not_sent",
        "resolve"
      )

      assert {:ok, {200, _, "ok"}} =
               request(rt, loopback, %{"url" => url.("local.example"), "limit" => 10})
    end
  end

  describe "scopes" do
    test "a scoped reference reaches only its origin, and can't widen", %{rt: rt} do
      a = HTTPServer.start(ok("a"))
      b = HTTPServer.start(ok("b"))
      http = start(rt, addresses: @loopback)

      {:ok, scoped} = Runtime.call(rt, http, {:scope, a.origin})
      assert {:ok, {200, _, "a"}} = request(rt, scoped, %{"url" => a.url <> "/x", "limit" => 10})

      assert_refused(
        request(rt, scoped, %{"url" => b.url, "limit" => 10}),
        "not_sent",
        "forbidden"
      )

      assert {:error, %{"kind" => "http", "reason" => "forbidden"}} =
               Runtime.call(rt, scoped, {:scope, b.origin})

      assert {:ok, again} = Runtime.call(rt, scoped, {:scope, a.origin <> "/"})
      assert {:ok, {200, _, "a"}} = request(rt, again, %{"url" => a.url, "limit" => 10})

      b_port = b.port

      refute_received {:http_request, ^b_port, _}
    end

    test "a scope doesn't widen the address policy", %{rt: rt} do
      server = HTTPServer.start(ok())
      {:ok, scoped} = Runtime.call(rt, start(rt), {:scope, server.origin})

      assert_refused(
        request(rt, scoped, %{"url" => server.url, "limit" => 10}),
        "not_sent",
        "forbidden"
      )
    end
  end

  describe "redirects" do
    test "are followed only as far as asked", %{rt: rt} do
      target = HTTPServer.start(ok("there"))

      from =
        HTTPServer.start(fn _req, conn ->
          HTTPServer.respond(conn, 302, [{"location", target.url <> "/t"}], "")
        end)

      http = start(rt, addresses: @loopback)

      assert {:ok, {302, headers, ""}} = request(rt, http, %{"url" => from.url, "limit" => 10})
      assert {"location", target.url <> "/t"} in headers

      assert {:ok, {200, _, "there"}} =
               request(rt, http, %{"url" => from.url, "limit" => 10, "redirects" => 1})
    end

    test "out of scope, to http from https, or with user information are refused", %{rt: rt} do
      outside = HTTPServer.start(ok("outside"))
      tls = HTTPServer.tls_config()

      redirect = fn location ->
        fn _req, conn -> HTTPServer.respond(conn, 307, [{"location", location}], "") end
      end

      to_outside = HTTPServer.start(redirect.(outside.url))
      to_http = HTTPServer.start(redirect.(outside.url), tls: tls.server, host: "localhost")
      with_user = HTTPServer.start(redirect.("http://user:pw@127.0.0.1:#{outside.port}/"))

      http = start(rt, addresses: @loopback, cacerts: tls.cacerts)
      {:ok, scoped} = Runtime.call(rt, http, {:scope, to_outside.origin})

      assert_refused(
        request(rt, scoped, %{"url" => to_outside.url, "limit" => 10, "redirects" => 3}),
        "bad_response",
        "forbidden"
      )

      assert_refused(
        request(rt, http, %{"url" => to_http.url, "limit" => 10, "redirects" => 3}),
        "bad_response",
        "redirect"
      )

      assert_refused(
        request(rt, http, %{"url" => with_user.url, "limit" => 10, "redirects" => 3}),
        "bad_response",
        "redirect"
      )

      outside_port = outside.port

      refute_received {:http_request, ^outside_port, _}
    end

    test "a 303 after a POST becomes a GET without a body", %{rt: rt} do
      target =
        HTTPServer.start(fn req, conn ->
          HTTPServer.respond(conn, 200, [], req.method <> req.body)
        end)

      from =
        HTTPServer.start(fn _req, conn ->
          HTTPServer.respond(conn, 303, [{"location", target.url}], "")
        end)

      http = start(rt, addresses: @loopback)

      req = %{
        "url" => from.url,
        "method" => "POST",
        "headers" => %{"content-type" => "text/plain"},
        "body" => "data",
        "limit" => 10,
        "redirects" => 1
      }

      assert {:ok, {200, _, "GET"}} = request(rt, http, req)
      target_port = target.port
      assert_received {:http_request, ^target_port, followed}
      assert HTTPServer.header(followed, "content-type") == nil
    end
  end

  describe "bytes" do
    test "a body that isn't UTF-8 comes back as bytes when the request asks", %{rt: rt} do
      raw = <<0, 255, 128, 10>>

      server =
        HTTPServer.start(fn req, conn -> HTTPServer.respond(conn, 200, [], req.body <> raw) end)

      http = start(rt, addresses: @loopback)
      req = %{"url" => server.url, "method" => "POST", "limit" => 100}

      assert_refused(request(rt, http, Map.put(req, "body", "x")), "bad_response", "not_text")

      assert {:ok, {200, _, %Glebe.Bytes{data: <<1, 2>> <> ^raw}}} =
               request(
                 rt,
                 http,
                 Map.merge(req, %{"body" => %Glebe.Bytes{data: <<1, 2>>}, "bytes" => true})
               )

      assert {:error, %{"kind" => "type"}} = request(rt, http, Map.put(req, "bytes", 1))
    end
  end

  describe "TLS" do
    test "verifies the server's name", %{rt: rt} do
      tls = HTTPServer.tls_config()
      server = HTTPServer.start(ok("secure"), tls: tls.server, host: "localhost")
      http = start(rt, addresses: @loopback, cacerts: tls.cacerts)

      assert {:ok, {200, _, "secure"}} = request(rt, http, %{"url" => server.url, "limit" => 10})

      wrong_name = "https://127.0.0.1:#{server.port}/"
      assert_refused(request(rt, http, %{"url" => wrong_name, "limit" => 10}), "not_sent", "tls")

      untrusted = start(rt, addresses: @loopback, cacerts: HTTPServer.tls_config().cacerts)

      assert_refused(
        request(rt, untrusted, %{"url" => server.url, "limit" => 10}),
        "not_sent",
        "tls"
      )
    end
  end

  describe "CA certificates" do
    test "a plain-HTTP request never loads them", %{rt: rt} do
      server = HTTPServer.start(ok("plain"))
      me = self()

      load = fn ->
        send(me, :loaded)
        {:error, "should not load"}
      end

      http = start(rt, addresses: @loopback, cacerts: load)

      assert {:ok, {200, _, "plain"}} = request(rt, http, %{"url" => server.url, "limit" => 10})
      refute_received :loaded
    end

    test "load when a TLS connection opens", %{rt: rt} do
      tls = HTTPServer.tls_config()
      server = HTTPServer.start(ok("secure"), tls: tls.server, host: "localhost")
      me = self()

      load = fn ->
        send(me, :loaded)
        {:ok, tls.cacerts}
      end

      http = start(rt, addresses: @loopback, cacerts: load)

      assert {:ok, {200, _, "secure"}} = request(rt, http, %{"url" => server.url, "limit" => 10})
      assert_received :loaded
    end

    test "that fail to load refuse the request with reason tls", %{rt: rt} do
      tls = HTTPServer.tls_config()
      server = HTTPServer.start(ok("secure"), tls: tls.server, host: "localhost")
      http = start(rt, addresses: @loopback, cacerts: fn -> {:error, "no certificates"} end)

      assert_refused(request(rt, http, %{"url" => server.url, "limit" => 10}), "not_sent", "tls")
    end
  end

  describe "headers" do
    test "framing headers are refused", %{rt: rt} do
      http = start(rt, addresses: @loopback)

      for name <- ["Host", "content-length", "Transfer-Encoding", "Connection", "TE", "Upgrade"] do
        assert {:error, %{"kind" => "type", "message" => message}} =
                 request(rt, http, %{
                   "url" => "http://127.0.0.1:1/",
                   "limit" => 1,
                   "headers" => %{name => "x"}
                 })

        assert message =~ name
      end
    end

    test "CR, LF or NUL in a header is refused, and the value never quoted", %{rt: rt} do
      http = start(rt, addresses: @loopback)

      for value <- ["a\r\nX-Injected: 1", "a\nb", "a\rb", "a\0b", " padded"] do
        assert {:error, %{"kind" => "type", "message" => message}} =
                 request(rt, http, %{
                   "url" => "http://127.0.0.1:1/",
                   "limit" => 1,
                   "headers" => %{"x-v" => value}
                 })

        refute message =~ value
      end

      for name <- ["x\r\ny", "x y", "x:y", "x\0"] do
        assert {:error, %{"kind" => "type"}} =
                 request(rt, http, %{
                   "url" => "http://127.0.0.1:1/",
                   "limit" => 1,
                   "headers" => %{name => "v"}
                 })
      end
    end

    test "a URL with a control character, user information or another scheme is refused", %{
      rt: rt
    } do
      http = start(rt, addresses: @loopback)

      for url <- [
            "http://127.0.0.1/a b",
            "http://127.0.0.1/a\r\nHost: x",
            "http://user:pw@127.0.0.1/",
            "ftp://127.0.0.1/",
            "file:///etc/passwd",
            "http:///nohost",
            "http://127.0.0.1%2e/"
          ] do
        assert {:error, %{"kind" => "type"}} = request(rt, http, %{"url" => url, "limit" => 1}),
               url
      end
    end

    test "a request needs a limit and takes only known fields", %{rt: rt} do
      http = start(rt, addresses: @loopback)
      assert {:error, %{"kind" => "type"}} = request(rt, http, %{"url" => "http://127.0.0.1:1/"})

      assert {:error, %{"kind" => "type", "message" => message}} =
               request(rt, http, %{"url" => "http://127.0.0.1:1/", "limit" => 1, "timeout" => 5})

      assert message =~ "timeout"
    end
  end

  describe "limits" do
    test "a body over its limit fails, however it is framed", %{rt: rt} do
      length = HTTPServer.start(ok(String.duplicate("x", 101)))

      chunked =
        HTTPServer.start(fn _req, conn ->
          HTTPServer.write(conn, "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n")

          for _ <- 1..3,
              do: HTTPServer.write(conn, "28\r\n" <> String.duplicate("y", 40) <> "\r\n")

          HTTPServer.write(conn, "0\r\n\r\n")
        end)

      to_close =
        HTTPServer.start(fn _req, conn ->
          HTTPServer.write(conn, "HTTP/1.1 200 OK\r\n\r\n" <> String.duplicate("z", 150))
        end)

      http = start(rt, addresses: @loopback)

      for server <- [length, chunked, to_close] do
        assert_refused(
          request(rt, http, %{"url" => server.url, "limit" => 100, "allow_unmarked_end" => true}),
          "bad_response",
          "too_large"
        )

        assert {:ok, {200, _, body}} =
                 request(rt, http, %{
                   "url" => server.url,
                   "limit" => 200,
                   "allow_unmarked_end" => true
                 })

        assert byte_size(body) in [101, 120, 150]
      end
    end

    test "an exchange past its deadline fails", %{rt: rt} do
      silent = HTTPServer.start(fn _req, _conn -> Process.sleep(2_000) end)

      drip =
        HTTPServer.start(fn _req, conn ->
          HTTPServer.write(conn, "HTTP/1.1 200 OK\r\ncontent-length: 100\r\n\r\n")

          for _ <- 1..100 do
            HTTPServer.write(conn, "x")
            Process.sleep(20)
          end
        end)

      http = start(rt, addresses: @loopback)

      assert_refused(
        request(rt, http, %{"url" => silent.url, "limit" => 10, "deadline" => 0.2}),
        "maybe_sent",
        "timeout"
      )

      # Each byte comes well within the stall limit, but the whole body
      # takes longer than the deadline.
      assert_refused(
        request(rt, http, %{"url" => drip.url, "limit" => 1000, "deadline" => 0.5}),
        "bad_response",
        "timeout"
      )
    end

    test "a connection on which nothing moves stalls", %{rt: rt} do
      silent = HTTPServer.start(fn _req, _conn -> Process.sleep(2_000) end)
      http = start(rt, addresses: @loopback, stall: 0.2)

      assert_refused(
        request(rt, http, %{"url" => silent.url, "limit" => 10, "deadline" => 5}),
        "maybe_sent",
        "stall"
      )
    end

    test "a request names its own stall limit, up to the host's maximum", %{rt: rt} do
      silent = HTTPServer.start(fn _req, _conn -> Process.sleep(2_000) end)

      slow =
        HTTPServer.start(fn _req, conn ->
          Process.sleep(400)
          HTTPServer.respond(conn, 200, [], "late")
        end)

      http = start(rt, addresses: @loopback, stall: 0.2, max_stall: 1)

      assert_refused(
        request(rt, http, %{"url" => silent.url, "limit" => 10, "deadline" => 5, "stall" => 0.1}),
        "maybe_sent",
        "stall"
      )

      # The host's default would stall before the answer starts.
      assert {:ok, {200, _, "late"}} =
               request(rt, http, %{
                 "url" => slow.url,
                 "limit" => 10,
                 "deadline" => 5,
                 "stall" => 1
               })

      assert {:error, %{"kind" => "type", "message" => message}} =
               request(rt, http, %{"url" => slow.url, "limit" => 10, "stall" => 2})

      assert message =~ "stall"
    end

    test "a body whose end nothing marks is refused unless the request allows it", %{rt: rt} do
      server = HTTPServer.start(raw("HTTP/1.1 200 OK\r\n\r\nmaybe cut"))
      none = HTTPServer.start(raw("HTTP/1.1 204 No Content\r\n\r\n"))
      http = start(rt, addresses: @loopback)
      req = %{"url" => server.url, "limit" => 100}

      assert_refused(request(rt, http, req), "bad_response", "unmarked_end")

      assert {:ok, {200, [], "maybe cut"}} =
               request(rt, http, Map.put(req, "allow_unmarked_end", true))

      assert {:error, %{"kind" => "type"}} =
               request(rt, http, Map.put(req, "allow_unmarked_end", 1))

      # A response without a body needs no mark.
      assert {:ok, {204, [], ""}} = request(rt, http, %{req | "url" => none.url})
      assert {:ok, {200, [], ""}} = request(rt, http, Map.put(req, "method", "HEAD"))
    end

    test "a marked body that is cut short is refused even then", %{rt: rt} do
      http = start(rt, addresses: @loopback)

      for response <- [
            "content-length: 5\r\n\r\nhi",
            "transfer-encoding: chunked\r\n\r\n2\r\nhi\r\n"
          ] do
        server = HTTPServer.start(raw("HTTP/1.1 200 OK\r\n" <> response))
        req = %{"url" => server.url, "limit" => 100, "allow_unmarked_end" => true}
        assert_refused(request(rt, http, req), "bad_response", "truncated")
      end
    end

    test "chunked bodies are read strictly", %{rt: rt} do
      http = start(rt, addresses: @loopback)

      results =
        for body <- [
              "2;a=b;c=\"d;\\\"e\" ; f\r\nhi\r\n0\r\nx-sum: 1\r\n\r\n",
              "2;\r\nhi\r\n0\r\n\r\n",
              "2 x\r\nhi\r\n0\r\n\r\n",
              "0x2\r\nhi\r\n0\r\n\r\n",
              "2\nhi\r\n0\r\n\r\n",
              "2\r\nhi!\r\n0\r\n\r\n",
              "2\r\nhi\r\n0\r\nbroken\r\n\r\n",
              "2\r\nhi\r\n0\r\nContent-Length: 9\r\n\r\n",
              "2;" <> String.duplicate("a", 1100) <> "\r\nhi\r\n0\r\n\r\n",
              "2\r\nhi\r\n0\r\nx: " <> String.duplicate("a", 5000) <> "\r\n\r\n"
            ] do
          server =
            HTTPServer.start(raw("HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n" <> body))

          case request(rt, http, %{"url" => server.url, "limit" => 100}) do
            {:ok, {200, _, body}} -> body
            {:error, error} -> error["reason"]
          end
        end

      assert results == ["hi" | List.duplicate("malformed", 9)]
    end

    test "malformed framing is refused", %{rt: rt} do
      both =
        HTTPServer.start(fn _req, conn ->
          HTTPServer.write(
            conn,
            "HTTP/1.1 200 OK\r\ncontent-length: 2\r\ntransfer-encoding: chunked\r\n\r\nhi"
          )
        end)

      lengths =
        HTTPServer.start(fn _req, conn ->
          HTTPServer.write(
            conn,
            "HTTP/1.1 200 OK\r\ncontent-length: 2\r\ncontent-length: 3\r\n\r\nhi!"
          )
        end)

      folded =
        HTTPServer.start(fn _req, conn ->
          HTTPServer.write(
            conn,
            "HTTP/1.1 200 OK\r\nx-a: 1\r\n x-b: 2\r\ncontent-length: 0\r\n\r\n"
          )
        end)

      repeated =
        HTTPServer.start(
          raw("HTTP/1.1 200 OK\r\ncontent-length: 2\r\ncontent-length: 2\r\n\r\nhi")
        )

      http = start(rt, addresses: @loopback)

      for server <- [both, lengths, folded, repeated] do
        assert_refused(
          request(rt, http, %{"url" => server.url, "limit" => 10}),
          "bad_response",
          "malformed"
        )
      end
    end
  end

  describe "bound credentials" do
    test "reach their origin, are dropped on a redirect elsewhere, and never show", %{rt: rt} do
      elsewhere = HTTPServer.start(ok("elsewhere"))

      bound =
        HTTPServer.start(fn req, conn ->
          if req.target == "/away",
            do: HTTPServer.respond(conn, 302, [{"location", elsewhere.url}], ""),
            else: HTTPServer.respond(conn, 200, [], "bound")
        end)

      http =
        start(rt,
          addresses: @loopback,
          credentials: %{bound.origin => %{"x-api-key" => @secret}}
        )

      req = %{"url" => bound.url, "limit" => 10, "headers" => %{"X-Api-Key" => "guest's own"}}
      assert {:ok, {200, _, "bound"}} = request(rt, http, req)
      assert_received {:http_request, _, seen}
      assert HTTPServer.header(seen, "x-api-key") == @secret
      assert length(for {"x-api-key", _} <- seen.headers, do: 1) == 1

      away = %{
        "url" => bound.url <> "/away",
        "limit" => 10,
        "redirects" => 1,
        "headers" => %{"authorization" => "Bearer guest"}
      }

      assert {:ok, {200, _, "elsewhere"}} = request(rt, http, away)
      bound_port = bound.port
      assert_received {:http_request, ^bound_port, first}
      assert HTTPServer.header(first, "x-api-key") == @secret
      elsewhere_port = elsewhere.port
      assert_received {:http_request, ^elsewhere_port, second}
      assert HTTPServer.header(second, "x-api-key") == nil
      assert HTTPServer.header(second, "authorization") == nil

      # Nothing the guest or a log can see holds the key.
      {:ok, scoped} = Runtime.call(rt, http, {:scope, bound.origin})
      refute inspect(http) =~ @secret
      refute inspect(scoped) =~ @secret

      {:ok, state} =
        HTTP.init(credentials: %{bound.origin => %{"x-api-key" => @secret}}, cacerts: [])

      refute inspect(state) =~ @secret
      refute inspect(Glebe.Describe.reference(http.pid, http.gates)) =~ @secret

      {:ok, _} = Code.load(rt, %{"agent" => @agent})
      {:ok, agent, _} = Runtime.spawn_root(rt, "agent.Agent")

      assert {:ok, {"http", "bad_response", "too_large"}} =
               Runtime.call(rt, agent, {:failed, http, %{"url" => bound.url, "limit" => 1}})
    end

    test "a bound field must be a valid header", %{rt: rt} do
      assert {:error, %{"kind" => "type", "message" => message}} =
               HTTP.start(rt,
                 credentials: %{"https://api.example.com" => %{"x-key" => "a\r\nb" <> @secret}}
               )

      refute message =~ @secret

      assert {:error, %{"kind" => "type"}} =
               HTTP.start(rt, credentials: %{"https://api.example.com/v1" => %{}})
    end
  end

  describe "unix sockets" do
    # A socket's path must fit in about 100 bytes, so it goes under the
    # system's temporary directory rather than the test's.
    defp socket_path do
      Path.join(System.tmp_dir!(), "glebe-#{System.unique_integer([:positive])}.sock")
    end

    test "carry an origin's requests, and only that origin's", %{rt: rt} do
      path = socket_path()
      on_exit(fn -> File.rm(path) end)

      HTTPServer.start(
        fn req, conn -> HTTPServer.respond(conn, 200, [{"etag", "e1"}], req.body) end,
        unix: path
      )

      network = HTTPServer.start(ok("network"))
      origin = "http://local-api.sock"
      http = start(rt, addresses: [], unix_sockets: %{origin => path})

      req = %{
        "url" => origin <> "/v0/config?x=1",
        "method" => "POST",
        "headers" => %{"if-match" => "e0"},
        "body" => "{}",
        "limit" => 100
      }

      assert {:ok, {200, headers, "{}"}} = request(rt, http, req)
      assert {"etag", "e1"} in headers
      assert_received {:http_request, ^path, seen}
      assert seen.target == "/v0/config?x=1"
      assert HTTPServer.header(seen, "host") == "local-api.sock"
      assert HTTPServer.header(seen, "if-match") == "e0"

      # The address policy still governs every other origin, and a
      # scoped reference reaches the socket's origin alone.
      assert_refused(
        request(rt, http, %{"url" => network.url, "limit" => 10}),
        "not_sent",
        "forbidden"
      )

      {:ok, scoped} = Runtime.call(rt, http, {:scope, origin})
      assert {:ok, {200, _, ""}} = request(rt, scoped, %{"url" => origin, "limit" => 10})

      assert_refused(
        request(rt, scoped, %{"url" => "http://local-api.sock:81/", "limit" => 10}),
        "not_sent",
        "forbidden"
      )
    end

    test "a socket nobody listens on refuses before anything is sent", %{rt: rt} do
      http = start(rt, addresses: [], unix_sockets: %{"http://api.sock" => socket_path()})

      assert_refused(
        request(rt, http, %{"url" => "http://api.sock/", "limit" => 10}),
        "not_sent",
        "connect"
      )
    end

    test "only an http origin names an absolute path", %{rt: rt} do
      for sockets <- [
            %{"https://api.sock" => "/tmp/api.sock"},
            %{"http://api.sock/v0" => "/tmp/api.sock"},
            %{"http://api.sock" => "api.sock"},
            %{"http://api.sock" => :api},
            [{"http://api.sock", "/tmp/api.sock"}]
          ] do
        assert {:error, %{"kind" => "type"}} = HTTP.start(rt, unix_sockets: sockets)
      end
    end
  end

  describe "guest code" do
    test "uses the library module", %{rt: rt} do
      server =
        HTTPServer.start(fn _req, conn ->
          HTTPServer.respond(conn, 201, [{"x-served-by", "me"}], "made")
        end)

      http = start(rt, addresses: @loopback)
      {:ok, _} = Code.load(rt, %{"agent" => @agent})
      {:ok, agent, _} = Runtime.spawn_root(rt, "agent.Agent")

      assert {:ok, {201, "me", "made"}} = Runtime.call(rt, agent, {:get, http, server.url})
      assert {:ok, "made"} = Runtime.call(rt, agent, {:scoped, http, server.origin, server.url})

      assert {:ok, {"http", "not_sent", "forbidden"}} =
               Runtime.call(rt, agent, {:failed, start(rt), %{"url" => server.url, "limit" => 1}})
    end
  end
end
