defmodule Glebe.SseTest do
  use ExUnit.Case, async: true

  alias Glebe.{Code, HTTP, Runtime}
  alias Glebe.Test.HTTPServer

  @guest """
  import "glebe/http"
  import "glebe/sse"

  actor Reader {
    events = nil
    seen = []

    on new(status, headers) {
      Sse.new(status, headers)
      return "ok"
    }

    on parse(parts) {
      let parser = Sse.new(200, [("content-type", "text/event-stream")])
      let out = []
      for part in parts {
        for event in Sse.feed(parser, part) {
          List.push(out, (event["event"], event["data"], event["id"]))
        }
      }
      return out
    }

    on open(http, req) {
      let status, headers, stream = Http.stream(http, req, this)
      this.events = Sse.new(status, headers)
      Http.next(stream)
      return nil
    }

    on http_data(stream, text) {
      for event in Sse.feed(this.events, text) {
        List.push(this.seen, event["data"])
      }
      Http.next(stream)
    }

    on http_end(stream) { List.push(this.seen, "end") }
    on http_failed(stream, error) { List.push(this.seen, error) }
    on seen() { return this.seen }
  }
  """

  setup do
    {:ok, rt} = Runtime.start_link()
    {:ok, _} = Code.load(rt, %{"guest" => @guest})
    {:ok, reader, _} = Runtime.spawn_root(rt, "guest.Reader")
    %{rt: rt, reader: reader}
  end

  defp parse(ctx, parts) do
    assert {:ok, events} = Runtime.call(ctx.rt, ctx.reader, {:parse, parts})
    events
  end

  test "reads fields, comments and several data lines", ctx do
    text = """
    : a comment
    event: delta
    id: 7
    data: {"a": 1}

    data:no space
    data:  two
    data
    retry: 10
    unknown: x

    event: nothing

    data: last
    id

    """

    assert parse(ctx, [text]) == [
             {"delta", ~s({"a": 1}), "7"},
             {"message", "no space\n two\n", "7"},
             {"message", "last", ""}
           ]
  end

  test "gives the same events however the text is cut and lines end", ctx do
    text = "\uFEFFevent: é\ndata: one\n\ndata: a: b\ndata: 🦃\n\n: ping\n\ndata: unfinished\n"
    want = [{"é", "one", ""}, {"message", "a: b\n🦃", ""}]

    for ending <- ["\n", "\r\n", "\r"] do
      text = String.replace(text, "\n", ending)
      assert parse(ctx, [text]) == want
      assert parse(ctx, String.graphemes(text) |> Enum.flat_map(&String.codepoints/1)) == want

      for i <- 1..(String.length(text) - 1),
          do: assert(parse(ctx, Tuple.to_list(String.split_at(text, i))) == want)
    end
  end

  test "refuses a response that isn't an event stream", ctx do
    new = fn status, headers -> Runtime.call(ctx.rt, ctx.reader, {:new, status, headers}) end

    assert {:ok, "ok"} = new.(200, [{"content-type", "Text/Event-Stream; charset=utf-8"}])
    assert {:error, %{"kind" => "sse"}} = new.(500, [{"content-type", "text/event-stream"}])
    assert {:error, %{"kind" => "sse"}} = new.(200, [{"content-type", "application/json"}])
    assert {:error, %{"kind" => "sse"}} = new.(200, [])
  end

  test "reads events from a stream as they arrive", %{rt: rt, reader: reader} do
    server =
      HTTPServer.start(fn _req, conn ->
        HTTPServer.write(
          conn,
          "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ntransfer-encoding: chunked\r\n\r\n"
        )

        for part <- ["data: he", "llo\n\nda", "ta: you\n\n"] do
          HTTPServer.write(conn, "#{Integer.to_string(byte_size(part), 16)}\r\n#{part}\r\n")
          Process.sleep(20)
        end

        HTTPServer.write(conn, "0\r\n\r\n")
      end)

    {:ok, http} = HTTP.start(rt, addresses: ["127.0.0.0/8"])
    {:ok, nil} = Runtime.call(rt, reader, {:open, http, %{"url" => server.url, "limit" => 1000}})
    assert await_end(rt, reader, 300) == ["hello", "you", "end"]
  end

  defp await_end(rt, reader, tries) do
    {:ok, seen} = Runtime.call(rt, reader, {:seen})

    if List.last(seen) == "end" or tries == 0,
      do: seen,
      else: Process.sleep(10) && await_end(rt, reader, tries - 1)
  end
end
