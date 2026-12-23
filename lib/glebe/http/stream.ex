defmodule Glebe.HTTP.Stream do
  @moduledoc false
  # The body of one response, as a native actor of its own, which
  # `(:stream, req, target)` of `Glebe.HTTP` starts. The library module
  # glebe/http documents the messages it takes and the ones it sends to
  # its owner, the actor that `target` reaches.
  #
  # `init/1` sends the request and reads the response's head, so the
  # process owns the connection from the start. Then the socket is in
  # active-once mode: the process reads ahead until its buffer holds a
  # chunk, and stops asking the socket for more, so the server's writes
  # wait in the network until the owner asks.

  use Glebe.Native,
    path: "glebe/http",
    doc: """
    The body of a response, which `stream` returns. Guest code reaches it
    through the functions of the library module glebe/http.
    """,
    handlers: [
      {"next()", "Asks for the next chunk; see `Http.next`."},
      {"rest(limit)", "Returns the rest of the body; see `Http.rest`."},
      {"close()", "Closes the stream; see `Http.close`."}
    ]

  alias Glebe.{Actor, Cost, Native, Ref}
  alias Glebe.HTTP
  alias Glebe.HTTP.{Body, Client}

  # The most bytes one `(:http_data, ...)` message carries.
  @chunk 65_536

  # How long a stream that failed waits to report it, in milliseconds.
  @linger 60_000

  @messages ~w(http_data http_end http_failed)

  # Returns the names of the messages a stream sends its owner.
  def messages, do: @messages

  # Returns `{status, headers}` of the response the stream `pid` reads.
  # Called once, by the process that started the stream.
  def head(pid) do
    monitor = Process.monitor(pid)
    send(pid, {:glebe_http_head, self(), monitor})

    receive do
      {^monitor, head} ->
        Process.demonitor(monitor, [:flush])
        head

      {:DOWN, ^monitor, :process, _pid, _reason} ->
        exit(:stream_ended)
    end
  end

  @impl Native
  def init(opts) do
    opts = Map.new(opts)
    # Monitor the owner first, so an owner that ended while we waited for
    # the response ends the stream at once.
    owner = Process.monitor(opts.target.pid)

    with {:ok, response} <- HTTP.guarded(fn -> Client.open(opts.request, opts.ctx) end) do
      left = max(response.deadline - System.monotonic_time(:millisecond), 0)
      Process.send_after(self(), :glebe_http_deadline, left)

      # Keep nothing of the request, whose headers may hold credentials.
      state = %{
        head: {response.status, response.headers},
        conn: %{response.conn | buffer: ""},
        body: response.body,
        bytes: opts.request.bytes,
        stall: response.stall,
        target: opts.target,
        owner: owner,
        ref: %Ref{pid: self(), gates: []},
        max: opts.max,
        # Decoded bytes that haven't been delivered.
        buffer: "",
        # What the owner waits for: nil, `:chunk` or `{:rest, from, limit}`.
        wanted: nil,
        # Runs until the owner first asks.
        unclaimed: Process.send_after(self(), :glebe_http_unclaimed, response.stall),
        # The stall timer while the socket will send one more message, or
        # nil.
        reading: nil,
        # Nil while the body goes on, then `:done` or the error that ended
        # it.
        ended: nil,
        # The timer that ends a stream whose failure nobody asks for.
        linger: nil,
        # The stream is over, and the actor is about to end.
        stopped: false,
        # Bytes delivered since the owner last asked, which its next ask
        # pays for.
        unpaid: 0
      }

      {:ok, state |> feed(response.conn.buffer) |> step()}
    end
  end

  # Holds no guest values but the owner's reference and a waiting caller.
  @impl Native
  def references(%{wanted: {:rest, from, _limit}} = state), do: [state.target, from]
  def references(state), do: state.target

  @impl Native
  def handle_message(_message, _from, %{stopped: true} = state) do
    {:error, %{"kind" => "stopped", "message" => "the stream has ended"}, state}
  end

  def handle_message({:next}, from, state) do
    cond do
      not Native.call?(from) ->
        {:error, type("next must be called, not sent, since it charges the caller"), state}

      match?({:rest, _, _}, state.wanted) ->
        {:error, taken(), state}

      true ->
        Native.reply(from, nil, Cost.price("socket", state.unpaid))
        {:noreply, step(%{claimed(state) | wanted: :chunk, unpaid: 0})}
    end
  end

  def handle_message({:rest, limit}, from, state) do
    cond do
      not Native.call?(from) ->
        {:error, type("rest must be called, not sent, since it returns the body"), state}

      not (is_integer(limit) and limit >= 0) ->
        {:error, type("rest takes the most bytes to accept, an integer of at least 0"), state}

      match?({:rest, _, _}, state.wanted) ->
        {:error, taken(), state}

      state.wanted == :chunk ->
        {:error, type("a chunk that next asked for hasn't arrived yet"), state}

      true ->
        {:noreply, step(%{claimed(state) | wanted: {:rest, from, limit}})}
    end
  end

  def handle_message({:close}, _from, state) do
    answer_rest(state, HTTP.error("bad_response", "closed", "the stream was closed"))
    {:reply, nil, stop(%{state | wanted: nil})}
  end

  def handle_message(_message, _from, state) do
    {:error,
     %{
       "kind" => "no_handler",
       "message" => "a stream takes (:next,), (:rest, limit) and (:close,)"
     }, state}
  end

  @impl Native
  def handle_info({:glebe_http_head, pid, tag}, state) do
    send(pid, {tag, state.head})
    {:noreply, %{state | head: nil}}
  end

  def handle_info(message, %{stopped: true} = state) when message != :glebe_http_stop,
    do: {:noreply, state}

  def handle_info({kind, socket, data}, %{conn: %{socket: socket}} = state)
      when kind in [:tcp, :ssl] do
    {:noreply, state |> read() |> feed(data) |> step()}
  end

  def handle_info({kind, socket}, %{conn: %{socket: socket}} = state)
      when kind in [:tcp_closed, :ssl_closed] do
    state = read(state)

    ended =
      case Body.closed(state.body) do
        :ok -> :done
        {:error, reason, message} -> bad(reason, message)
      end

    {:noreply, state |> finish(ended) |> step()}
  end

  def handle_info({kind, socket, reason}, %{conn: %{socket: socket}} = state)
      when kind in [:tcp_error, :ssl_error] do
    error = bad("closed", "reading the response body failed: #{inspect(reason)}")
    {:noreply, state |> read() |> finish(error) |> step()}
  end

  # A timer's message may already be in the queue when it is canceled, so
  # the stall's names the read it is for.
  def handle_info({:glebe_http_stall, read}, %{reading: {read, _timer}} = state) do
    error = bad("stall", "nothing arrived for too long while waiting for the response body")
    {:noreply, state |> read() |> finish(error) |> step()}
  end

  def handle_info(:glebe_http_deadline, state) do
    {:noreply, abandon(state, bad("timeout", "the deadline passed before the body was read"))}
  end

  def handle_info(:glebe_http_unclaimed, %{unclaimed: timer} = state) when timer != nil do
    {:noreply, abandon(state, bad("stall", "nobody asked for the response body for too long"))}
  end

  # The owner's handler for a chunk failed, and its fields are back to
  # what they were before that chunk, so going on would leave a gap.
  def handle_info({:glebe_failed, {:http_data}, error}, state) do
    answer_rest(state, error)
    tell(state, {:http_failed, state.ref, error})
    {:noreply, stop(%{state | wanted: nil})}
  end

  def handle_info({:DOWN, owner, :process, _pid, _reason}, %{owner: owner} = state) do
    Client.close(state.conn)
    answer_rest(state, HTTP.error("bad_response", "closed", "the stream's owner ended"))
    {:stop, state}
  end

  def handle_info(:glebe_http_stop, state) do
    Client.close(state.conn)
    {:stop, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # Closes the connection, and ends the actor once the messages already in
  # its queue have been refused.
  defp stop(state) do
    send(self(), :glebe_http_stop)
    %{finish(state, :done) | stopped: true}
  end

  defp claimed(%{unclaimed: nil} = state), do: state

  defp claimed(state) do
    Process.cancel_timer(state.unclaimed)
    %{state | unclaimed: nil}
  end

  # Notes that the socket has sent the message it was asked for.
  defp read(%{reading: {_read, timer}} = state) do
    Process.cancel_timer(timer)
    %{state | reading: nil}
  end

  defp read(state), do: state

  # Decodes `data` from the connection into the buffer.
  defp feed(%{ended: nil} = state, data) do
    case Body.feed(state.body, data) do
      {:ok, decoded, body} ->
        state = %{state | body: body, buffer: append(state.buffer, decoded)}
        if Body.done?(body), do: finish(state, :done), else: state

      {:error, decoded, reason, message} ->
        finish(%{state | buffer: append(state.buffer, decoded)}, bad(reason, message))
    end
  end

  defp feed(state, _data), do: state

  defp append(buffer, decoded), do: buffer <> IO.iodata_to_binary(decoded)

  # Closes the connection once the body has ended, with `:done` or an
  # error. The owner still gets what the buffer holds first.
  defp finish(%{ended: nil} = state, ended) do
    Client.close(state.conn)
    %{state | ended: ended}
  end

  defp finish(state, _ended), do: state

  # Closes the connection and drops the buffer, since the owner didn't ask
  # in time. Reports the error if the owner is waiting, or else keeps it
  # for the next ask, for a while.
  defp abandon(state, error) do
    Client.close(state.conn)
    # Keep the first timer when both the unclaimed limit and the deadline
    # pass.
    linger = state.linger || Process.send_after(self(), :glebe_http_stop, @linger)
    step(%{read(claimed(state)) | ended: error, buffer: "", linger: linger})
  end

  # Gives the owner what it waits for, if that has arrived, and otherwise
  # reads on.
  defp step(%{wanted: :chunk} = state) do
    case chunk(state) do
      {"", _rest} when state.ended == nil ->
        read_ahead(state)

      {"", ""} when state.ended == :done ->
        tell(state, {:http_end, state.ref})
        stop(%{state | wanted: nil})

      {"", _rest} when is_map(state.ended) ->
        tell(state, {:http_failed, state.ref, state.ended})
        stop(%{state | wanted: nil})

      # What is left can't be text, since the body has ended or the bytes
      # are invalid.
      {"", _rest} ->
        {:error, error} = Client.not_text()
        tell(state, {:http_failed, state.ref, error})
        stop(%{state | wanted: nil})

      {:not_text, ""} ->
        {:error, error} = Client.not_text()
        tell(state, {:http_failed, state.ref, error})
        stop(%{state | wanted: nil})

      {data, rest} ->
        # Copy the chunk, so the owner holds only its own bytes rather
        # than a view that keeps the whole buffer alive.
        value = value(state, :binary.copy(data))

        # A failure of the handler comes back here, and `tell/2` reports
        # it through the target, so nothing passes the target's narrowing.
        Actor.send_message(state.target, {:http_data, state.ref, value},
          from: self(),
          on_error: {:http_data},
          max: state.max
        )

        read_ahead(%{
          state
          | buffer: :binary.copy(rest),
            wanted: nil,
            unpaid: state.unpaid + byte_size(data)
        })
    end
  end

  defp step(%{wanted: {:rest, from, limit}} = state) do
    size = byte_size(state.buffer) + (Body.remaining(state.body) || 0)

    cond do
      is_map(state.ended) ->
        answer_rest(state, state.ended)
        stop(%{state | wanted: nil})

      # `Body.remaining/1` counts a declared length, so a body over the
      # limit fails before it is read.
      size > limit ->
        {:error, reason, message} = Body.too_large(limit)
        answer_rest(state, bad(reason, message))
        stop(%{state | wanted: nil})

      state.ended == nil ->
        read_ahead(state)

      not state.bytes and not String.valid?(state.buffer) ->
        {:error, error} = Client.not_text()
        answer_rest(state, error)
        stop(%{state | wanted: nil})

      true ->
        fuel = Cost.price("socket", state.unpaid + byte_size(state.buffer))
        Native.reply(from, value(state, state.buffer), fuel)
        stop(%{state | wanted: nil})
    end
  end

  defp step(state), do: read_ahead(state)

  # Returns `{chunk, rest}` of the buffer: the next chunk to deliver, ""
  # when there is none yet, and what stays. A text chunk ends at a
  # character's end, and `{:not_text, ""}` means the buffer starts with
  # bytes that aren't UTF-8.
  defp chunk(%{buffer: buffer, bytes: bytes}) do
    size = min(byte_size(buffer), @chunk)
    <<head::binary-size(^size), rest::binary>> = buffer

    if bytes do
      {head, rest}
    else
      case :unicode.characters_to_binary(head) do
        text when is_binary(text) -> {text, rest}
        {:incomplete, text, cut} -> {text, cut <> rest}
        {:error, "", _} -> {:not_text, ""}
        {:error, text, bad} -> {text, bad <> rest}
      end
    end
  end

  defp value(%{bytes: true}, data), do: %Glebe.Bytes{data: data}
  defp value(_state, data), do: data

  # Asks the socket for one more message while the buffer holds less than
  # a chunk, or the owner waits for the whole body. The stall limit runs
  # only while we wait for the server.
  defp read_ahead(%{ended: nil, reading: nil} = state) do
    if byte_size(state.buffer) < @chunk or match?({:rest, _, _}, state.wanted) do
      # The socket fails to take the option only once it is closed, and
      # its closed message then never comes.
      case setopts(state.conn) do
        :ok ->
          read = make_ref()
          timer = Process.send_after(self(), {:glebe_http_stall, read}, state.stall)
          %{state | reading: {read, timer}}

        {:error, _} ->
          ended =
            case Body.closed(state.body) do
              :ok -> :done
              {:error, reason, message} -> bad(reason, message)
            end

          state |> finish(ended) |> step()
      end
    else
      state
    end
  end

  defp read_ahead(state), do: state

  defp setopts(%{transport: :gen_tcp, socket: socket}), do: :inet.setopts(socket, active: :once)
  defp setopts(%{transport: :ssl, socket: socket}), do: :ssl.setopts(socket, active: :once)

  # Sends the owner `msg`, which ends the stream, as if the owner had sent
  # it to itself, so a failure goes where unhandled errors go.
  defp tell(state, msg) do
    Actor.send_message(state.target, msg, from: state.target.pid, max: state.max)
  end

  defp answer_rest(%{wanted: {:rest, from, _limit}}, error), do: Native.reply_error(from, error)
  defp answer_rest(_state, _error), do: :ok

  defp bad(reason, message), do: HTTP.error("bad_response", reason, message)

  defp taken,
    do: HTTP.error("bad_response", "taken", "the rest of the body was already asked for")

  defp type(message), do: %{"kind" => "type", "message" => message}
end
