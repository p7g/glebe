# kostya/benchmarks' bf.ex with its tape moved into a GenServer, so that
# every tape operation is a call to another process. The parser and the
# run loop are bf.ex's. Copyright (c) 2014 Konstantin Makarchev, MIT
# License (see LICENSE); the changes are ours.

defmodule BFServer.Tape do
  use GenServer

  def start, do: GenServer.start(__MODULE__, nil)

  def current(tape), do: GenServer.call(tape, :current)
  def inc(tape, x), do: GenServer.call(tape, {:inc, x})
  def move(tape, x), do: GenServer.call(tape, {:move, x})

  @impl true
  def init(nil), do: {:ok, {:atomics.new(30_000, []), 1, 1}}

  @impl true
  def handle_call(:current, _from, {data, pos, _} = state),
    do: {:reply, :atomics.get(data, pos), state}

  def handle_call({:inc, x}, _from, {data, pos, _} = state) do
    :atomics.add(data, pos, x)
    {:reply, :ok, state}
  end

  def handle_call({:move, x}, _from, {data, pos, max_pos}) do
    new_pos = pos + x

    if new_pos <= max_pos do
      {:reply, :ok, {data, new_pos, max_pos}}
    else
      :atomics.put(data, new_pos, 0)
      {:reply, :ok, {data, new_pos, new_pos}}
    end
  end
end

defmodule BFServer do
  alias BFServer.Tape

  def run([], tape, p), do: p

  def run(program = [op | ops], tape, p) do
    case op do
      {:inc, x} ->
        Tape.inc(tape, x)
        run(ops, tape, p)

      {:move, x} ->
        Tape.move(tape, x)
        run(ops, tape, p)

      {:print, nil} ->
        p = Printer.print(Tape.current(tape), p)
        run(ops, tape, p)

      {:loop, loop_code} ->
        if Tape.current(tape) == 0 do
          run(ops, tape, p)
        else
          p = run(loop_code, tape, p)
          run(program, tape, p)
        end
    end
  end
end
