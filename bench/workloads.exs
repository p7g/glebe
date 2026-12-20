# Measures workloads that an agent written in Glebe runs: framing
# WebSocket messages, parsing HTTP requests, rendering HTML, JSON, editing
# source text, and passing large values between actors. Each is timed with
# fuel charging compiled in, with it left out, and as plain Elixir.
#
#     heavy --budget 10m -- mix run bench/workloads.exs [name ...]
#
# Each timing is the median of several runs after a warm-up run: at least
# 7, and more for a workload that takes under 7 ms.

defmodule Work do
  alias Glebe.{Code, Heap, Turn, Value}

  @dir Path.join(__DIR__, "workloads")
  @default_fuel 1_000_000
  @sample_us 50_000
  @most_runs 2_000

  def source(name), do: File.read!(Path.join(@dir, name <> ".glebe"))

  def load(name, opts \\ []) do
    {:ok, %{"main" => module}} = Glebe.load(%{"main" => source(name)}, opts)
    module
  end

  # Returns the median time of `fun` in microseconds, over at least `runs`
  # runs after a warm-up run.
  def time(fun, runs \\ 7) do
    {warm_up, _} = :timer.tc(fun)

    # Time a short workload more often, until the runs add up to about
    # @sample_us. The median of 7 runs of a 40 microsecond workload moved
    # by 15% from one run of this script to the next, which read as a
    # change in the interpreter when there was none.
    runs = runs |> max(div(@sample_us, max(warm_up, 1))) |> min(@most_runs)

    1..runs
    |> Enum.map(fn _ -> elem(:timer.tc(fun), 0) end)
    |> Enum.sort()
    |> Enum.at(div(runs, 2))
  end

  # Runs `fun` in a process of its own, so one workload's garbage doesn't
  # slow the next.
  def isolated(fun) do
    Task.async(fun) |> Task.await(:infinity)
  end

  # Returns a function that calls `name` in `module` with `args`, which
  # are converted to Glebe values once, before any timing. The function
  # returns `{fuel, reductions, result}`, with the result as an Elixir
  # term when `result?` is true.
  def runner(module, name, args, result? \\ false) do
    index = Map.fetch!(module.functions, name)
    args = Enum.map(args, &Value.from_elixir/1)

    fn ->
      Heap.scratch(fn ->
        {:reductions, before} = Process.info(self(), :reductions)

        {:ok, value, _, fuel} =
          Turn.run({}, 1_000_000_000_000, fn -> Code.call(module.hash, index, args) end)

        {:reductions, later} = Process.info(self(), :reductions)
        {fuel, later - before, if(result?, do: Value.to_elixir(value))}
      end)
    end
  end

  # Measures the Glebe function `name` of the workload file `file` on
  # `args` against the Elixir function `elixir`, checks that they agree
  # when `check` is given, and prints a row.
  def measure(label, file, name, args, elixir, check \\ nil) do
    row =
      isolated(fn ->
        metered = load(file)
        unmetered = load(file, fuel: false)
        {fuel, reductions, result} = runner(metered, name, args, true).()
        expected = elixir.()
        if check && !check.(result, expected), do: raise("#{label}: Glebe and Elixir disagree")
        on = time(runner(metered, name, args))
        off = time(runner(unmetered, name, args))
        native = time(elixir)

        [
          label,
          fuel,
          fits(fuel),
          ms(on),
          ms(off),
          ms(native),
          ratio(on, native),
          div(reductions, max(fuel, 1))
        ]
      end)

    print(row)
  end

  def header do
    print(
      ~w(workload fuel fits_1M metered_ms unmetered_ms elixir_ms glebe/elixir reductions/fuel)
    )
  end

  def print(cells), do: IO.puts(Enum.join(cells, "\t"))

  def fits(fuel),
    do:
      if(fuel <= @default_fuel, do: "yes", else: "no (x#{Float.round(fuel / @default_fuel, 1)})")

  def ms(us), do: Float.round(us / 1000, 3)
  def ratio(_a, 0), do: "-"
  def ratio(a, b), do: "#{Float.round(a / b, 1)}x"
end

defmodule Work.Data do
  # Builds each workload's input. Everything is derived from a fixed seed.

  def bytes(n) do
    :rand.seed(:exsss, {1, 2, 3})
    for _ <- 1..n, do: :rand.uniform(256) - 1
  end

  # A final masked text frame, as bytes.
  def frame(payload, key, masked?) do
    len = length(payload)

    size =
      cond do
        len < 126 -> [len]
        len < 65536 -> [126, div(len, 256), rem(len, 256)]
        true -> [127 | :binary.bin_to_list(<<len::64>>)]
      end

    [first | rest] = size

    body =
      if masked?,
        do:
          key ++
            (payload
             |> Enum.with_index()
             |> Enum.map(fn {b, i} -> Bitwise.bxor(b, Enum.at(key, rem(i, 4))) end)),
        else: payload

    [129, if(masked?, do: 128 + first, else: first)] ++ rest ++ body
  end

  def http_request(body_size) do
    body = String.duplicate("field=value+with+spaces&", div(body_size, 24))

    headers = [
      {"Host", "agent.example.com"},
      {"User-Agent", "GitHub-Hookshot/7c2d1b4"},
      {"Accept", "*/*"},
      {"Content-Type", "application/x-www-form-urlencoded"},
      {"Content-Length", Integer.to_string(byte_size(body))},
      {"X-GitHub-Delivery", "72d3162e-cc78-11e3-81ab-4c9367dc0958"},
      {"X-GitHub-Event", "push"},
      {"X-GitHub-Hook-ID", "292430182"},
      {"X-GitHub-Hook-Installation-Target-ID", "79929171"},
      {"X-GitHub-Hook-Installation-Target-Type", "repository"},
      {"X-Hub-Signature", "sha1=7d38cdd689735b008b3c702edd92eea23791c5f6"},
      {"X-Hub-Signature-256",
       "sha256=d57c68ca6f92289e6987922ff26938930f6e66a2d161ef06abdf1859230aa23c"},
      {"X-Forwarded-For", "140.82.115.42, 10.0.3.7"},
      {"X-Forwarded-Proto", "https"},
      {"X-Request-Id", "b0b7c2f0-5d5a-4f55-9d3c-0f6f6c1e2c11"},
      {"Accept-Encoding", "gzip, deflate"},
      {"Connection", "keep-alive"},
      {"Cookie", "session=eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJvd25lciJ9.c2lnbmF0dXJl; theme=dark"},
      {"Cache-Control", "no-cache"},
      {"Referer", "https://agent.example.com/proposals?status=waiting"}
    ]

    "POST /hooks/github?installation=79929171&attempt=1 HTTP/1.1\r\n" <>
      Enum.map_join(headers, fn {k, v} -> "#{k}: #{v}\r\n" end) <> "\r\n" <> body
  end

  # A urlencoded form whose one large field is JSON, as Slack sends.
  def form(size) do
    json =
      JSON.encode!(%{
        "type" => "block_actions",
        "text" => String.duplicate("a \"quoted\" value, ", div(size, 30))
      })

    "token=abc123&team_id=T0001&payload=" <> URI.encode_www_form(json)
  end

  def proposals(n) do
    for i <- 1..n do
      %{
        "id" => i,
        "note" => "Change <#{i}> of the \"conversation\" module & its helpers",
        "status" => Enum.at(["waiting", "approved", "rejected"], rem(i, 3)),
        "files" => ["conversation.glebe", "model.glebe", "notes/plan_#{i}.md"],
        "diff" =>
          for j <- 1..8 do
            prefix = Enum.at(["+", "-", " "], rem(i + j, 3))
            "#{prefix}    if this.count < #{j} && name != \"probe\" { List.push(out, <<#{i}>>) }"
          end
      }
    end
  end

  # A push event of about `size` bytes of JSON.
  def webhook(size) do
    commits =
      for i <- 1..div(size, 900) do
        %{
          "id" => String.duplicate("#{rem(i, 10)}a3f", 10),
          "tree_id" => String.duplicate("#{rem(i, 10)}c7e", 10),
          "distinct" => true,
          "message" =>
            "Change the handling of case #{i}\n\nWe now retry a request that fails, because the upstream API is flaky.",
          "timestamp" => "2026-12-19T10:#{rem(i, 60)}:00-05:00",
          "url" => "https://github.com/example/agent/commit/#{i}",
          "author" => %{
            "name" => "Author #{rem(i, 7)}",
            "email" => "author#{rem(i, 7)}@example.com",
            "username" => "author#{rem(i, 7)}"
          },
          "committer" => %{
            "name" => "GitHub",
            "email" => "noreply@github.com",
            "username" => "web-flow"
          },
          "added" => ["lib/new_#{i}.ex"],
          "removed" => [],
          "modified" => [
            "lib/agent/handler_#{i}.ex",
            "test/agent/handler_#{i}_test.exs",
            "README.md"
          ]
        }
      end

    JSON.encode!(%{
      "ref" => "refs/heads/main",
      "before" => String.duplicate("0", 40),
      "after" => String.duplicate("f", 40),
      "repository" => %{
        "id" => 79_929_171,
        "full_name" => "example/agent",
        "private" => true,
        "stargazers_count" => 12,
        "size" => 10_240.5
      },
      "pusher" => %{"name" => "owner", "email" => nil},
      "commits" => commits
    })
  end

  # Glebe source of `lines` lines, each different.
  def source_file(lines) do
    Enum.map_join(1..lines, "\n", fn i ->
      case rem(i, 8) do
        0 -> "  }"
        1 -> "  /// Returns item #{i} of the list the actor holds."
        2 -> "  on item_#{i}(index, fallback) {"
        3 -> "    let value_#{i} = Map.get(this.items, index, fallback)"
        4 -> "    if value_#{i} == nil && this.strict {"
        5 -> "      raise {\"kind\": \"missing\", \"message\": \"no item \" + string(index)}"
        6 -> "    }"
        7 -> "    return value_#{i}"
      end
    end)
  end

  def sources(modules, bytes_each) do
    Map.new(1..modules, fn i ->
      {"module_#{i}", String.slice(source_file(div(bytes_each, 30)), 0, bytes_each)}
    end)
  end
end

defmodule Work.Plain do
  # The same work as the Glebe programs, written as plain Elixir.
  import Bitwise

  def ws_parse(<<fin::1, _::3, opcode::4, mask::1, len::7, rest::binary>>) do
    {len, rest} =
      case len do
        126 -> (fn <<l::16, r::binary>> -> {l, r} end).(rest)
        127 -> (fn <<l::64, r::binary>> -> {l, r} end).(rest)
        _ -> {len, rest}
      end

    if mask == 1 do
      <<key::binary-size(4), payload::binary-size(len), _::binary>> = rest
      {fin == 1, opcode, mask(payload, key, 0, [])}
    else
      <<payload::binary-size(len), _::binary>> = rest
      {fin == 1, opcode, payload}
    end
  end

  def ws_build(opcode, payload, key) do
    len = byte_size(payload)

    size =
      cond do
        len < 126 -> <<1::1, len::7>>
        len < 65536 -> <<1::1, 126::7, len::16>>
        true -> <<1::1, 127::7, len::64>>
      end

    IO.iodata_to_binary([<<1::1, 0::3, opcode::4>>, size, key, mask(payload, key, 0, [])])
  end

  def ws_mask(payload, key), do: mask(payload, key, 0, [])

  # XOR each byte with the key's, one byte at a time.
  defp mask(<<b, rest::binary>>, key, i, acc),
    do: mask(rest, key, i + 1, [bxor(b, :binary.at(key, rem(i, 4))) | acc])

  defp mask(<<>>, _key, _i, acc), do: acc |> Enum.reverse() |> :erlang.list_to_binary()

  def http_parse(text) do
    [head | rest] = String.split(text, "\r\n\r\n")
    body = Enum.join(rest, "\r\n\r\n")
    [request | lines] = String.split(head, "\r\n")
    [method, target, version] = String.split(request, " ")

    headers =
      Map.new(lines, fn line ->
        [name | value] = String.split(line, ":")
        {String.downcase(String.trim(name)), String.trim(Enum.join(value, ":"))}
      end)

    if byte_size(body) < String.to_integer(Map.get(headers, "content-length", "0")),
      do: nil,
      else: %{
        "method" => method,
        "target" => target,
        "version" => version,
        "headers" => headers,
        "body" => body
      }
  end

  def form_decode(body) do
    Map.new(String.split(body, "&"), fn pair ->
      [k | v] = String.split(pair, "=")
      {percent_decode(k, []), percent_decode(Enum.join(v, "="), [])}
    end)
  end

  defp percent_decode(<<?%, a, b, rest::binary>>, acc),
    do: percent_decode(rest, [hex(a) * 16 + hex(b) | acc])

  defp percent_decode(<<?+, rest::binary>>, acc), do: percent_decode(rest, [32 | acc])
  defp percent_decode(<<c, rest::binary>>, acc), do: percent_decode(rest, [c | acc])
  defp percent_decode(<<>>, acc), do: acc |> Enum.reverse() |> :erlang.list_to_binary()

  defp hex(c) when c in ?0..?9, do: c - ?0
  defp hex(c) when c in ?A..?F, do: c - 55
  defp hex(c) when c in ?a..?f, do: c - 87

  def escape(s) do
    s
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
  end

  def page(title, proposals) do
    head = [
      "<!doctype html>",
      "<html>",
      "<head>",
      "  <meta charset=\"utf-8\">",
      "  <title>" <> escape(title) <> "</title>",
      "  <link rel=\"stylesheet\" href=\"/static/site.css\">",
      "</head>",
      "<body>",
      "  <h1>" <> escape(title) <> "</h1>",
      "  <p class=\"count\">#{length(proposals)} waiting</p>"
    ]

    sections =
      Enum.flat_map(proposals, fn p ->
        id = Integer.to_string(p["id"])

        [
          "  <section class=\"proposal " <> escape(p["status"]) <> "\" id=\"p" <> id <> "\">",
          "    <h2>Proposal " <> id <> "</h2>",
          "    <p class=\"note\">" <> escape(p["note"]) <> "</p>",
          "    <ul class=\"files\">"
        ] ++
          Enum.map(p["files"], &("      <li><code>" <> escape(&1) <> "</code></li>")) ++
          ["    </ul>", "    <pre class=\"diff\">"] ++
          Enum.map(p["diff"], fn line ->
            kind =
              cond do
                String.starts_with?(line, "+") -> "added"
                String.starts_with?(line, "-") -> "removed"
                true -> "same"
              end

            "<span class=\"" <> kind <> "\">" <> escape(line) <> "</span>"
          end) ++
          [
            "    </pre>",
            "    <form method=\"post\" action=\"/proposals/" <> id <> "\">",
            "      <button name=\"decision\" value=\"approve\">Approve</button>",
            "      <button name=\"decision\" value=\"reject\">Reject</button>",
            "    </form>",
            "  </section>"
          ]
      end)

    Enum.join(head ++ sections ++ ["</body>", "</html>"], "\n")
  end

  def webhook(text) do
    event = JSON.decode!(text)

    {authors, paths} =
      Enum.reduce(event["commits"], {%{}, 0}, fn c, {authors, paths} ->
        {Map.update(authors, c["author"]["name"], 1, &(&1 + 1)),
         paths + length(c["added"]) + length(c["modified"]) + length(c["removed"])}
      end)

    JSON.encode!(%{
      "ref" => event["ref"],
      "commits" => length(event["commits"]),
      "authors" => authors,
      "paths" => paths
    })
  end

  @context 4

  def str_replace(text, old, replacement) do
    1 = length(String.split(text, old)) - 1
    [before, later] = String.split(text, old)
    edited = before <> replacement <> later
    line = length(String.split(before, "\n"))
    {edited, excerpt(edited, line, line + length(String.split(replacement, "\n")) - 1)}
  end

  def view(text) do
    lines = String.split(text, "\n")
    numbered(lines, 1, length(lines))
  end

  def insert(text, at, added) do
    lines = String.split(text, "\n")
    added_lines = String.split(added, "\n")

    edited =
      Enum.join(
        Enum.slice(lines, 0, at) ++ added_lines ++ Enum.slice(lines, at, length(lines)),
        "\n"
      )

    {edited, excerpt(edited, at + 1, at + length(added_lines))}
  end

  defp excerpt(text, first, last) do
    lines = String.split(text, "\n")
    numbered(lines, max(first - @context, 1), min(last + @context, length(lines)))
  end

  defp numbered(lines, first, last) do
    lines
    |> Enum.slice(first - 1, last - first + 1)
    |> Enum.with_index(first)
    |> Enum.map_join("\n", fn {line, i} ->
      String.pad_leading(Integer.to_string(i), 6) <> "\t" <> line
    end)
  end

  def strip_numbers(text) do
    text
    |> String.split("\n")
    |> Enum.map_join("\n", fn line ->
      [_, rest] = Regex.run(~r/^ *[0-9]+\t(.*)$/s, line)
      rest
    end)
  end
end

defmodule Work.Run do
  alias Work.{Data, Plain}

  def ws do
    key = [0x37, 0xFA, 0x21, 0x3D]

    for size <- [125, 4_096, 65_536] do
      payload = Data.bytes(size)
      masked = Data.frame(payload, key, true)
      plain = Data.frame(payload, key, false)
      bin = :erlang.list_to_binary(payload)
      table = xor_table()

      Work.measure(
        "ws parse masked #{size} B",
        "ws_lists",
        "parse",
        [masked, table],
        fn -> Plain.ws_parse(:erlang.list_to_binary(masked)) end,
        fn {true, 1, got}, {true, 1, want} -> :erlang.list_to_binary(got) == want end
      )

      Work.measure(
        "ws parse unmasked #{size} B",
        "ws_lists",
        "parse",
        [plain, table],
        fn -> Plain.ws_parse(:erlang.list_to_binary(plain)) end,
        fn {true, 1, got}, {true, 1, want} -> :erlang.list_to_binary(got) == want end
      )

      Work.measure(
        "ws build masked #{size} B",
        "ws_lists",
        "build",
        [1, payload, key, table],
        fn -> Plain.ws_build(1, bin, :erlang.list_to_binary(key)) end,
        fn got, want -> :erlang.list_to_binary(got) == want end
      )
    end
  end

  defp xor_table, do: for(a <- 0..15, b <- 0..15, do: Bitwise.bxor(a, b))

  # The same frames with the bytes type, Bytes.xor and the bitwise Int
  # functions.
  def ws_bytes do
    key = <<0x37, 0xFA, 0x21, 0x3D>>
    bytes = fn bin -> %Glebe.Bytes{data: bin} end

    for size <- [125, 4_096, 65_536] do
      payload = :erlang.list_to_binary(Data.bytes(size))

      masked =
        :erlang.list_to_binary(
          Data.frame(:binary.bin_to_list(payload), :binary.bin_to_list(key), true)
        )

      plain =
        :erlang.list_to_binary(
          Data.frame(:binary.bin_to_list(payload), :binary.bin_to_list(key), false)
        )

      same = fn {true, 1, %Glebe.Bytes{data: got}}, {true, 1, want} -> got == want end

      Work.measure(
        "ws parse masked #{size} B, bytes",
        "ws_bytes",
        "parse",
        [bytes.(masked)],
        fn -> Plain.ws_parse(masked) end,
        same
      )

      Work.measure(
        "ws parse unmasked #{size} B, bytes",
        "ws_bytes",
        "parse",
        [bytes.(plain)],
        fn -> Plain.ws_parse(plain) end,
        same
      )

      Work.measure(
        "ws build masked #{size} B, bytes",
        "ws_bytes",
        "build",
        [1, bytes.(payload), bytes.(key)],
        fn -> Plain.ws_build(1, payload, key) end,
        fn %Glebe.Bytes{data: got}, want -> got == want end
      )

      Work.measure(
        "ws mask in a Glebe loop #{size} B, bytes",
        "ws_bytes",
        "mask_loop",
        [bytes.(payload), bytes.(key)],
        fn -> Plain.ws_mask(payload, key) end,
        fn %Glebe.Bytes{data: got}, want -> got == want end
      )
    end
  end

  def http_bytes do
    for size <- [0, 1_024, 65_536] do
      request = Data.http_request(size)

      Work.measure(
        "http parse, #{byte_size(request)} B, bytes",
        "http_bytes",
        "parse_request",
        [%Glebe.Bytes{data: request}],
        fn -> Plain.http_parse(request) end,
        fn got, want -> %{got | "body" => got["body"].data} == want end
      )
    end

    for size <- [1_024, 16_384] do
      form = Data.form(size)

      Work.measure(
        "form decode, #{byte_size(form)} B, bytes",
        "http_bytes",
        "form_decode",
        [%Glebe.Bytes{data: form}],
        fn -> Plain.form_decode(form) end,
        &==/2
      )

      Work.measure(
        "form decode, #{byte_size(form)} B, URL.decode_form",
        "http_bytes",
        "form_decode_url",
        [%Glebe.Bytes{data: form}],
        fn -> Plain.form_decode(form) end,
        &==/2
      )
    end
  end

  def editor_bytes do
    text = Data.source_file(2_000)
    view = Plain.view(String.split(text, "\n") |> Enum.take(200) |> Enum.join("\n"))

    Work.measure(
      "editor strip_numbers, 200 lines, bytes",
      "editor_bytes",
      "strip_numbers",
      [view],
      fn -> Plain.strip_numbers(view) end,
      &==/2
    )
  end

  def http do
    for size <- [0, 1_024, 65_536] do
      request = Data.http_request(size)

      Work.measure(
        "http parse, #{byte_size(request)} B",
        "http",
        "parse_request",
        [request],
        fn -> Plain.http_parse(request) end,
        &==/2
      )
    end

    for size <- [1_024, 16_384] do
      form = Data.form(size)

      Work.measure(
        "form decode, #{byte_size(form)} B",
        "http",
        "form_decode",
        [form],
        fn -> Plain.form_decode(form) end,
        &==/2
      )
    end
  end

  def html do
    for n <- [20, 200] do
      proposals = Data.proposals(n)
      lines = length(String.split(Plain.page("Approvals", proposals), "\n"))

      Work.measure(
        "html page, #{lines} lines",
        "html",
        "page",
        ["Approvals", proposals],
        fn -> Plain.page("Approvals", proposals) end,
        &==/2
      )
    end
  end

  def json do
    for size <- [20_000, 250_000] do
      text = Data.webhook(size)
      value = JSON.decode!(text)
      label = "#{div(byte_size(text), 1000)} KB"

      Work.measure(
        "json decode #{label}",
        "json",
        "decode",
        [text],
        fn -> JSON.decode!(text) end,
        &==/2
      )

      Work.measure(
        "json encode #{label}",
        "json",
        "encode",
        [value],
        fn -> JSON.encode!(value) end,
        fn got, _ -> JSON.decode!(got) == value end
      )

      Work.measure(
        "json webhook #{label}",
        "json",
        "handle",
        [text],
        fn -> Plain.webhook(text) end,
        fn got, want -> JSON.decode!(got) == JSON.decode!(want) end
      )
    end
  end

  def editor do
    text = Data.source_file(2_000)
    old = "    let value_1203 = Map.get(this.items, index, fallback)"
    new = "    let value_1203 = Map.get(this.items, index, fallback)\n    this.reads += 1"
    numbered = "  1203\t" <> old
    label = "#{div(byte_size(text), 1000)} KB, 2,000 lines"

    Work.measure(
      "editor str_replace (#{label})",
      "editor",
      "str_replace",
      [text, old, new],
      fn -> Plain.str_replace(text, old, new) end,
      &==/2
    )

    # The model copied view's line numbers into old_str.
    Work.measure(
      "editor str_replace, numbered old_str",
      "editor",
      "str_replace",
      [text, numbered, new],
      fn -> Plain.str_replace(text, Plain.strip_numbers(numbered), new) end,
      &==/2
    )

    Work.measure(
      "editor view (#{label})",
      "editor",
      "view",
      [text],
      fn -> Plain.view(text) end,
      &==/2
    )

    Work.measure(
      "editor insert (#{label})",
      "editor",
      "insert",
      [text, 1_000, "    // a note\n    let n = 0"],
      fn -> Plain.insert(text, 1_000, "    // a note\n    let n = 0") end,
      &==/2
    )

    # A view copied back with its numbers: every line goes through
    # after_number, which slices one character at a time.
    view = Plain.view(String.split(text, "\n") |> Enum.take(200) |> Enum.join("\n"))

    Work.measure(
      "editor strip_numbers, 200 lines",
      "editor",
      "strip_numbers",
      [view],
      fn -> Plain.strip_numbers(view) end,
      &==/2
    )
  end

  defmodule Server do
    use GenServer
    def init(state), do: {:ok, state}
    def handle_call({:hold, v}, _from, _), do: {:reply, nil, v}

    def handle_call({:relay, target}, _from, v),
      do: {:reply, GenServer.call(target, {:take, v}), v}

    def handle_call({:take, v}, _from, s), do: {:reply, is_map(v) or is_list(v), s}
  end

  # Times an actor passing a held value to another actor and getting a
  # short answer back. The value is copied out of the holder's heap and
  # into the taker's.
  def relay do
    cases = [
      {"sources map, 12 x 30 KB", Data.sources(12, 30_000)},
      {"sources map, 40 x 30 KB", Data.sources(40, 30_000)},
      {"webhook value, 250 KB JSON", JSON.decode!(Data.webhook(250_000))},
      {"list of 65,536 bytes", Data.bytes(65_536)},
      {"bytes, 64 KB", %Glebe.Bytes{data: :crypto.strong_rand_bytes(65_536)}},
      {"bytes, 1 MB", %Glebe.Bytes{data: :crypto.strong_rand_bytes(1_048_576)}}
    ]

    for {label, value} <- cases do
      row =
        Work.isolated(fn ->
          run = fn opts ->
            module = Work.load("relay", opts)
            limits = %{fuel: 1_000_000_000, message: 10_000_000}
            {:ok, holder} = Glebe.Actor.start(module, "Holder", limits)
            {:ok, taker} = Glebe.Actor.start(module, "Taker", limits)
            ref = %Glebe.Ref{pid: taker, gates: []}
            {:ok, nil} = Glebe.Actor.call(holder, {:hold, value}, 60_000, 10_000_000)
            us = Work.time(fn -> {:ok, _} = Glebe.Actor.call(holder, {:relay, ref}, 60_000) end)
            {us, Glebe.Actor.last_fuel(holder), Glebe.Actor.last_fuel(taker)}
          end

          {on, sender_fuel, taker_fuel} = run.([])
          {off, _, _} = run.(fuel: false)
          {:ok, a} = GenServer.start(Server, nil)
          {:ok, b} = GenServer.start(Server, nil)
          GenServer.call(a, {:hold, value})
          native = Work.time(fn -> GenServer.call(a, {:relay, b}) end)

          [
            "relay #{label}",
            "#{sender_fuel}+#{taker_fuel}",
            Work.fits(sender_fuel),
            Work.ms(on),
            Work.ms(off),
            Work.ms(native),
            Work.ratio(on, native),
            "-"
          ]
        end)

      Work.print(row)
    end
  end

  @sections ~w(ws ws_bytes http http_bytes html json editor editor_bytes relay)

  def main(args) do
    names = if args == [], do: @sections, else: args
    Work.header()
    for name <- names, do: apply(__MODULE__, String.to_existing_atom(name), [])
  end
end

Work.Run.main(System.argv())
