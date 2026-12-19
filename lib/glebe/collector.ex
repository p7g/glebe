defmodule Glebe.Collector do
  @moduledoc """
  Erases compiled modules that nothing on this node can reach.

  `Glebe.Code` stores each compiled module in `:persistent_term` under its
  version hash, and a function or definition value names its code by
  that hash. This process tracks the registered modules and, in a pass,
  erases those no value, actor or loaded module refers to.

  A module is kept when it is:

    * pinned: loaded into a live runtime under a path (see
      `Glebe.Code.load/3`), loaded by the host with `Glebe.load/2`, or a
      standard library module;
    * the version a live actor runs;
    * named by a function or definition value that a live actor's fields
      reach, or that a native actor's state holds (see
      `c:Glebe.Native.references/1`);
    * copied in a message, call result or spawn while the pass runs, or
      started as an actor's version then;
    * registered after the pass started;
    * referred to by a kept module's code (`Glebe.Code.Module` `:refs`).

  The host is not a root: functions and definitions reach Elixir only as
  `Glebe.Value.Opaque` values, which `Glebe.Runtime.call/4` and
  `Glebe.Runtime.send/3` refuse.

  A pass runs when the number of registered modules reaches a threshold,
  or when the host calls `Glebe.Code.collect/1`. The threshold is twice
  the number kept by the last pass, and at least the application
  environment's `:collect_code_after` (default 1,000), or never when
  that is `:never`.

  An idle actor answers a pass at once. One in a turn answers when it
  next refills its fuel or while it waits for a call's reply, with
  everything the turn could hold (see `Glebe.Actor`). A native actor
  answers between messages. Don't call `Glebe.Code.collect/1` from a
  native actor, which can't answer the pass while it waits.
  """

  use GenServer

  require Logger

  @modules :glebe_code_modules
  @pins :glebe_code_pins
  @seen :glebe_code_seen
  @flags {__MODULE__, :flags}

  # Slots of the flags array: whether a pass is recording, the threshold
  # for the next pass, and the number of the latest pass.
  @recording 1
  @next 2
  @pass 3

  @default_after 1_000
  @warn_after_ms 60_000

  @doc false
  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  Runs a pass and returns `%{erased: n, kept: n}`, the numbers of
  modules erased and still registered. Waits up to `timeout`
  milliseconds.
  """
  def collect(timeout \\ :infinity), do: GenServer.call(__MODULE__, :collect, timeout)

  @doc "Returns the number of registered modules."
  def count, do: :ets.info(@modules, :size)

  @doc false
  # Records `module` as registered, pinned by `holder` when it isn't nil.
  # Call it before the module is stored, so a pass can't erase it in
  # between.
  def registered(%Glebe.Code.Module{hash: hash, path: path, refs: refs}, holder) do
    if holder, do: pin(hash, holder)
    if String.starts_with?(path, Glebe.Library.prefix()), do: pin(hash, :library)

    # An eval can register a module again after a pass started and make
    # new values of it, so note it as if copied.
    note([hash])

    if :ets.insert_new(@modules, {hash, refs}), do: maybe_collect()
    :ok
  end

  @doc false
  # Keeps `hash` while `holder`, a pid, `:host` or `:library`, holds it.
  # A pass drops the pins of a pid that has ended.
  def pin(hash, holder), do: :ets.insert(@pins, {hash, holder})

  @doc false
  def unpin(hash, holder), do: :ets.delete_object(@pins, {hash, holder})

  @doc false
  # Returns true while a pass records the code that values copied between
  # actors refer to.
  def recording? do
    case :persistent_term.get(@flags, nil) do
      nil -> false
      flags -> :atomics.get(flags, @recording) == 1
    end
  end

  @doc false
  # Records `hashes` as reachable when a pass is running.
  def note(hashes) do
    if hashes != [] and recording?(), do: :ets.insert(@seen, Enum.map(hashes, &{&1}))
    :ok
  end

  @doc false
  # Returns the number of the running pass when the calling process
  # hasn't answered it yet, or nil.
  def unanswered do
    with flags when flags != nil <- :persistent_term.get(@flags, nil),
         1 <- :atomics.get(flags, @recording),
         pass = :atomics.get(flags, @pass),
         false <- pass == :erlang.get(:glebe_answered) do
      pass
    else
      _ -> nil
    end
  end

  @doc false
  # Answers the pass numbered `pass` with `hashes`, a `MapSet`.
  def answer(pass, hashes) do
    :erlang.put(:glebe_answered, pass)
    send(__MODULE__, {:glebe_code_refs, pass, self(), hashes})
    :ok
  end

  @doc """
  Returns `acc`, a `MapSet`, with the hash of every function and
  definition value inside `term`, any Elixir term: a packed message, a
  native actor's state or a `Glebe.Value.Opaque`. It may add hashes that
  aren't code, which only keeps more.
  """
  def hashes(term, acc)

  def hashes({:fn, hash, index, captures}, acc) when is_binary(hash) and is_integer(index),
    do: hashes(captures, MapSet.put(acc, hash))

  def hashes({:def, hash, index}, acc) when is_binary(hash) and is_integer(index),
    do: MapSet.put(acc, hash)

  def hashes(term, acc) when is_tuple(term),
    do: term |> Tuple.to_list() |> Enum.reduce(acc, &hashes/2)

  def hashes(term, acc) when is_list(term), do: list_hashes(term, acc)

  def hashes(term, acc) when is_map(term),
    do: Enum.reduce(Map.to_list(term), acc, fn {k, v}, acc -> hashes(v, hashes(k, acc)) end)

  def hashes(_term, acc), do: acc

  # Walk improper lists too.
  defp list_hashes([head | tail], acc), do: list_hashes(tail, hashes(head, acc))
  defp list_hashes([], acc), do: acc
  defp list_hashes(tail, acc), do: hashes(tail, acc)

  defp maybe_collect do
    case Application.get_env(:glebe, :collect_code_after, @default_after) do
      :never ->
        :ok

      after_count ->
        next = :atomics.get(:persistent_term.get(@flags), @next)
        if count() >= max(after_count, next), do: GenServer.cast(__MODULE__, :collect)
    end
  end

  # ---------------------------------------------------------------------
  # Server

  @impl true
  def init(nil) do
    :ets.new(@modules, [:named_table, :public, :set])
    :ets.new(@pins, [:named_table, :public, :bag])
    :ets.new(@seen, [:named_table, :public, :set, write_concurrency: true])
    # Own `Glebe.Code`'s record of recent loads, which lives as long as the
    # modules it names.
    :ets.new(:glebe_code_loads, [:named_table, :public, :set, read_concurrency: true])

    flags = :atomics.new(3, signed: true)
    :persistent_term.put(@flags, flags)
    {:ok, flags}
  end

  @impl true
  def handle_call(:collect, _from, flags), do: {:reply, pass(flags), flags}

  @impl true
  def handle_cast(:collect, flags) do
    # Casts queue up while a pass runs. Run again only if the count still
    # reaches the threshold the last pass set.
    if count() >= :atomics.get(flags, @next), do: pass(flags)
    {:noreply, flags}
  end

  @impl true
  def handle_info({:glebe_code_refs, _pass, _pid, _hashes}, flags), do: {:noreply, flags}

  defp pass(flags) do
    # Only modules registered now can be erased.
    candidates = :ets.select(@modules, [{{:"$1", :_}, [], [:"$1"]}])

    # Turn recording on before asking any actor, so a value that moves to
    # an actor after it reports is recorded on the way.
    # Number the pass before recording starts, so an actor that sees
    # recording on answers this pass.
    :ets.delete_all_objects(@seen)
    pass = :atomics.add_get(flags, @pass, 1)
    :atomics.put(flags, @recording, 1)

    reported = await_reports(Glebe.Describe.pids(), pass)
    seen = :ets.select(@seen, [{{:"$1"}, [], [:"$1"]}])
    marked = mark(pinned() ++ MapSet.to_list(reported) ++ seen, MapSet.new())

    erased =
      for hash <- candidates, not MapSet.member?(marked, hash) do
        :ets.delete(@modules, hash)
        Glebe.Code.erase(hash)
        hash
      end

    :atomics.put(flags, @recording, 0)
    :ets.delete_all_objects(@seen)

    kept = count()
    :atomics.put(flags, @next, 2 * kept)
    %{erased: length(erased), kept: kept}
  end

  # Asks each of `pids` for the code it refers to, and returns the union
  # of the answers. One that ends answers nothing.
  defp await_reports(pids, epoch) do
    waiting =
      Map.new(pids, fn pid ->
        monitor = Process.monitor(pid)
        send(pid, {:glebe_code_report, epoch})
        {pid, monitor}
      end)

    await(waiting, epoch, MapSet.new(), System.monotonic_time(:millisecond))
  end

  defp await(waiting, _epoch, acc, _since) when map_size(waiting) == 0, do: acc

  defp await(waiting, epoch, acc, since) do
    receive do
      {:glebe_code_refs, ^epoch, pid, hashes} when is_map_key(waiting, pid) ->
        Process.demonitor(Map.fetch!(waiting, pid), [:flush])
        await(Map.delete(waiting, pid), epoch, MapSet.union(acc, hashes), since)

      {:DOWN, _monitor, :process, pid, _} when is_map_key(waiting, pid) ->
        await(Map.delete(waiting, pid), epoch, acc, since)

      # Drop an answer to an earlier pass, or a second one to this pass.
      {:glebe_code_refs, _pass, _pid, _hashes} ->
        await(waiting, epoch, acc, since)
    after
      @warn_after_ms ->
        waited = div(System.monotonic_time(:millisecond) - since, 1000)

        Logger.warning(
          "Glebe: collecting code has waited #{waited} s for these actors to finish " <>
            "a turn: " <>
            inspect(
              for pid <- Map.keys(waiting),
                  do: {pid, Process.info(pid, [:current_stacktrace, :dictionary])}
            )
        )

        await(waiting, epoch, acc, since)
    end
  end

  # Returns the pinned hashes, and drops the pins of processes that ended.
  defp pinned do
    for {hash, holder} = pin <- :ets.tab2list(@pins), reduce: [] do
      acc ->
        if is_pid(holder) and not Process.alive?(holder) do
          :ets.delete_object(@pins, pin)
          acc
        else
          [hash | acc]
        end
    end
  end

  # Returns `marked` with `hashes` and every module their code refers to.
  defp mark([], marked), do: marked

  defp mark([hash | rest], marked) do
    if MapSet.member?(marked, hash) do
      mark(rest, marked)
    else
      refs =
        case :ets.lookup(@modules, hash) do
          [{^hash, refs}] -> refs
          [] -> []
        end

      mark(refs ++ rest, MapSet.put(marked, hash))
    end
  end
end
