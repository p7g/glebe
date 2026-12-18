defmodule Glebe.ErrorsTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  alias Glebe.{Code, Ref, Runtime, Value}

  @source """
  actor App {
    on fail(n) {
      raise {"kind": "app_failed", "message": "failure " + string(n)}
    }

    on block(gate) {
      call(gate, (:wait,))
    }

    // Sends a failing message to `target` with an on_error, then ends
    // before the error comes back.
    on send_and_exit(target) {
      send(target, (:fail, 1), (:failed,))
      exit()
    }

    on send_failing(target, on_error) {
      send(target, (:fail, 2), on_error)
    }

    on failed(e) {
      raise {"kind": "handler_failed", "message": "failed handling " + e["kind"]}
    }
  }
  """

  defp start!(opts \\ []) do
    test = self()
    opts = Keyword.put_new(opts, :on_error, &Kernel.send(test, {:glebe_event, &1}))
    {:ok, rt} = Runtime.start_link(opts)
    {:ok, %{"app" => version}} = Code.load(rt, %{"app" => @source})
    {rt, version}
  end

  defp root!(rt) do
    {:ok, app, _} = Runtime.spawn_root(rt, "app.App")
    app
  end

  defp ended?(pid) do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, _, _} -> true
    after
      1_000 -> false
    end
  end

  test "a send with no on_error reports its error as no_on_error" do
    {rt, version} = start!()
    app = root!(rt)
    :ok = Runtime.send(rt, app, {:fail, 7})

    assert_receive {:glebe_event, event}

    assert event == %{
             error: %{"kind" => "app_failed", "message" => "failure 7"},
             actor: app,
             definition: "App",
             version: version,
             message: {:fail, 7},
             reason: :no_on_error,
             dropped: 0
           }
  end

  test "an error for a sender that has ended is reported as sender_ended" do
    {rt, _} = start!()
    sender = root!(rt)
    target = root!(rt)

    # Keep the target busy until the sender has ended, with this process
    # standing in for an actor the target calls.
    :ok = Runtime.send(rt, target, {:block, %Ref{pid: self(), gates: []}})
    assert_receive {:glebe_call, reply_to, _msg, _deadline, _gates}

    {:ok, nil} = Runtime.call(rt, sender, {:send_and_exit, target})
    assert ended?(sender.pid)

    {nil_packed, _} = Value.pack(nil, Glebe.Heap.new(), 10)
    send(reply_to, {:glebe_reply, reply_to, {:ok, nil_packed}})

    assert_receive {:glebe_event, %{reason: :sender_ended, actor: ^target, message: {:fail, 1}}}
  end

  test "an on_error handler that raises is reported as on_error_failed" do
    {rt, _} = start!()
    sender = root!(rt)
    target = root!(rt)
    {:ok, nil} = Runtime.call(rt, sender, {:send_failing, target, {:failed}})

    assert_receive {:glebe_event, event}
    assert %{reason: :on_error_failed, actor: ^sender, message: {:failed}} = event
    assert event.error == %{"kind" => "handler_failed", "message" => "failed handling app_failed"}
  end

  test "an on_error with no handler reports the error it carried" do
    {rt, _} = start!()
    sender = root!(rt)
    target = root!(rt)
    {:ok, nil} = Runtime.call(rt, sender, {:send_failing, target, {:missing}})

    assert_receive {:glebe_event, %{reason: :on_error_failed, actor: ^sender} = event}
    assert event.error["kind"] == "app_failed"
    assert event.message == {:missing}
  end

  test "events arrive in the order they happened" do
    {rt, _} = start!()
    app = root!(rt)
    for n <- 1..50, do: :ok = Runtime.send(rt, app, {:fail, n})

    for n <- 1..50 do
      assert_receive {:glebe_event, %{message: {:fail, ^n}}}
    end
  end

  test "an on_error that raises doesn't stop later events" do
    test = self()

    on_error = fn
      %{message: {:fail, 1}} -> raise "broken hook"
      event -> send(test, {:glebe_event, event})
    end

    {rt, _} = start!(on_error: on_error)
    app = root!(rt)

    log =
      capture_log(fn ->
        :ok = Runtime.send(rt, app, {:fail, 1})
        :ok = Runtime.send(rt, app, {:fail, 2})
        assert_receive {:glebe_event, %{message: {:fail, 2}}}
      end)

    assert log =~ "broken hook"
  end

  defmodule Handler do
    @moduledoc false
    # A logger handler that sends each log event's text to a test process.
    # Logger handlers run in the process that logs, so the text arrives
    # before that process goes on.
    def log(%{msg: msg}, %{config: %{test: test}}), do: send(test, {:logged, text(msg)})

    defp text({:string, chardata}), do: IO.chardata_to_string(chardata)
    defp text({format, args}), do: :io_lib.format(format, args) |> IO.chardata_to_string()
    defp text(report), do: inspect(report)
  end

  test "the default on_error logs each event" do
    id = :"glebe_errors_test_#{System.unique_integer([:positive])}"
    :ok = :logger.add_handler(id, Handler, %{config: %{test: self()}})
    on_exit(fn -> :logger.remove_handler(id) end)

    {:ok, rt} = Runtime.start_link()
    {:ok, _} = Code.load(rt, %{"app" => @source})
    app = root!(rt)
    :ok = Runtime.send(rt, app, {:fail, 3})

    assert logged("failure 3") =~ "no_on_error"
  end

  # Returns the first line logged that contains `text`. Other tests log
  # too, so skip their lines.
  defp logged(text) do
    receive do
      {:logged, line} -> if line =~ text, do: line, else: logged(text)
    after
      1_000 -> flunk("nothing logged contains #{inspect(text)}")
    end
  end

  test "past the backlog, the oldest events are dropped and counted" do
    test = self()

    on_error = fn
      %{message: {:fail, 1}} = event ->
        # Hold the dispatcher until the test has queued the rest.
        send(test, {:holding, self()})
        receive do: (:go -> :ok)
        send(test, {:glebe_event, event})

      event ->
        send(test, {:glebe_event, event})
    end

    {rt, _} = start!(on_error: on_error, backlog: 5)
    app = root!(rt)
    :ok = Runtime.send(rt, app, {:fail, 1})
    assert_receive {:holding, dispatcher}

    for n <- 2..11, do: :ok = Runtime.send(rt, app, {:fail, n})
    wait_until(fn -> Process.info(dispatcher, :message_queue_len) == {:message_queue_len, 10} end)
    send(dispatcher, :go)

    assert_receive {:glebe_event, %{message: {:fail, 1}, dropped: 0}}
    # Events 2 to 5 are dropped while more than 5 wait behind them.
    assert_receive {:glebe_event, %{message: {:fail, 6}, dropped: 4}}
    for n <- 7..11, do: assert_receive({:glebe_event, %{message: {:fail, ^n}, dropped: 0}})
  end

  defp wait_until(fun, tries \\ 100) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("the condition never held")
      true -> Process.sleep(10) && wait_until(fun, tries - 1)
    end
  end
end
