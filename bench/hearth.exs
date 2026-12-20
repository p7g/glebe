# Measures hearth, an agent written in Glebe, doing two things: one
# conversation step, from the owner's message to the model's reply, and
# one smoke trial. Run it from a hearth checkout whose `:glebe` dependency
# is this working tree:
#
#     heavy --budget 10m -- mix run /path/to/bench/hearth.exs [unmetered]
#
# The model is a script, so no time is spent waiting for one. With
# `unmetered`, every module is compiled without fuel charging.
#
# Each turn's fuel and time come from the runtime's `:turns` option. The
# benchmark passes `runtime: [turns: pid]` to Hearth.Host.start/1 and
# Hearth.Trial.smoke/2, so hearth must hand that option to
# Glebe.Runtime.start_link/1.

defmodule HearthBench do
  alias Hearth.{Host, Trial}

  @guest Application.app_dir(:hearth, "priv/guest")

  # Runs `fun` in a runtime that reports its turns to this process.
  # Returns `{microseconds, turns, result}`, with `turns` a list of
  # `{definition, handler, fuel, microseconds}` for the turns that ended
  # while `fun` ran and shortly after.
  def probed(fun) do
    drain([])
    {us, result} = :timer.tc(fun)
    # Let the turns still running finish.
    Process.sleep(200)
    {us, drain([]), result}
  end

  defp drain(acc) do
    receive do
      {:glebe_turn, t} -> drain([{t.definition, t.handler, t.fuel, t.time} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  def report(label, us, turns) do
    fuel = turns |> Enum.map(&elem(&1, 2)) |> Enum.sum()
    {actor, handler, most, _} = Enum.max_by(turns, &elem(&1, 2))

    IO.puts(
      "#{label}\twall_ms=#{Float.round(us / 1000, 1)}\tturns=#{length(turns)}\tfuel_total=#{fuel}\tlargest_turn=#{most} (#{actor}.#{handler})"
    )

    turns
    |> Enum.group_by(fn {actor, handler, _, _} -> "#{actor}.#{handler}" end)
    |> Enum.map(fn {name, ts} ->
      {name, length(ts), ts |> Enum.map(&elem(&1, 2)) |> Enum.sum(),
       ts |> Enum.map(&elem(&1, 2)) |> Enum.max(), ts |> Enum.map(&elem(&1, 3)) |> Enum.sum()}
    end)
    |> Enum.sort_by(&(-elem(&1, 2)))
    |> Enum.take(8)
    |> Enum.each(fn {name, n, fuel, max, micros} ->
      IO.puts(
        "    #{name}\tturns=#{n}\tfuel=#{fuel}\tmax_turn=#{max}\tms_with_waits=#{Float.round(micros / 1000, 2)}"
      )
    end)
  end

  # Writes a conversation log of about `bytes` bytes in `data`.
  def write_log(data, bytes) do
    File.mkdir_p!(data)

    text =
      String.duplicate(
        "The owner asked about the plan, and the agent answered at some length. ",
        22
      )

    lines =
      for i <- 1..div(bytes, 1650)//1 do
        role = if rem(i, 2) == 1, do: "user", else: "assistant"

        JSON.encode!(%{
          "role" => role,
          "content" => [%{"type" => "text", "text" => "#{i}: #{text}"}]
        })
      end

    if lines != [],
      do: File.write!(Path.join(data, "conversation.jsonl"), Enum.join(lines, "\n") <> "\n")
  end

  # Boots a host on a log of `bytes` bytes, then times `steps` exchanges,
  # each one model step.
  def conversation(bytes, steps) do
    dir = Path.join(System.tmp_dir!(), "hearth-bench-#{System.unique_integer([:positive])}")
    data = Path.join(dir, "data")
    write_log(data, bytes)
    me = self()

    opts = [
      data_dir: data,
      model: %{"backend" => "cli", "model" => "scripted"},
      script: List.duplicate(%{"text" => "Here is a short answer."}, steps + 1),
      trials: :skip,
      review: :skip,
      notify: &send(me, {:owner, &1}),
      runtime: [turns: me]
    ]

    {boot_us, {:ok, host}} = :timer.tc(fn -> Host.start(opts) end)
    IO.puts("boot with a #{div(bytes, 1000)} KB log\twall_ms=#{Float.round(boot_us / 1000, 1)}")

    exchange = fn ->
      :ok = Host.say(host, "What is the next step of the plan?")

      receive do
        {:owner, {:reply, _, _}} -> :ok
        {:owner, {:failed, error}} -> raise "the exchange failed: #{inspect(error)}"
      after
        10_000 -> raise "no reply within 10 s"
      end
    end

    label = "conversation step, #{div(bytes, 1000)} KB log"

    try do
      # Warm up, then report the median exchange by time. Each exchange
      # adds two short messages to the conversation, so the exchanges'
      # fuel differs by a few hundred.
      exchange.()
      runs = for _ <- 1..steps, do: probed(exchange)
      {us, turns, _} = runs |> Enum.sort_by(&elem(&1, 0)) |> Enum.at(div(steps, 2))
      # The probe waits 200 ms after each exchange; `us` doesn't include it.
      report(label, us, turns)
    rescue
      error -> IO.puts("#{label}\tfailed: #{Exception.message(error)}")
    end

    Host.stop(host)
    File.rm_rf(dir)
  end

  def smoke do
    sources = Host.sources(@guest)
    opts = [runtime: [turns: self()]]
    Trial.smoke(sources, opts)
    runs = for _ <- 1..3, do: probed(fn -> %{"passed" => true} = Trial.smoke(sources, opts) end)
    {us, turns, _} = runs |> Enum.sort_by(&elem(&1, 0)) |> Enum.at(1)
    report("smoke trial", us, turns)
  end

  def main(args) do
    if "unmetered" in args, do: Application.put_env(:glebe, :compile_opts, fuel: false)
    IO.puts(if "unmetered" in args, do: "== unmetered ==", else: "== metered ==")
    conversation(0, 5)
    conversation(200_000, 5)
    conversation(1_000_000, 5)
    smoke()
  end
end

HearthBench.main(System.argv())
