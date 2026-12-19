defmodule Glebe.Turn do
  @moduledoc """
  Runs a turn and holds its state: the actor's heap, its fields, the fuel
  used and the budget.

  The state lives in the process dictionary of the process running the
  turn, which is the actor's own process. Compiled code reads and changes
  it in place, so an error thrown anywhere in a turn, even inside
  `Glebe.Ops`, never loses the changes made before it. A turn that fails
  is undone by putting back the fields from before it, which copies
  nothing because they are immutable, and by `Glebe.Heap.rollback/1`,
  which puts back the heap objects the turn changed.
  """

  alias Glebe.{Heap, Value}
  require Logger

  @heap :glebe_heap
  # The heap's count of stored sizes as of the last charge for it.
  @charged :glebe_stored_charged
  @fields :glebe_fields
  @left :glebe_left
  @reserve :glebe_reserve
  @budget :glebe_budget
  @self :glebe_self
  @cpu :glebe_cpu

  # Check the reduction count each time about this much fuel is used, and
  # when the turn ends.
  @cpu_interval 1024

  @doc """
  Runs `fun` as a turn with `heap` and `fields`, and at most `budget` fuel.

  Options:

    * `:cpu` - the most reductions the turn may use. Past it the turn
      fails with `cpu`. Fuel should run out long before, so passing it
      points to a built-in priced too low. Default: no limit.
    * `:self` - the reference `this` returns.
    * `:errors` - `:elixir` (the default) or `{:packed, max}`, the form
      of the error returned when the turn fails, with `max` the most
      values a packed error may hold.

  Returns `{:ok, value, heap, fields, fuel}` with what `fun` returned and
  the state it left, or `{:error, error, fuel}`. With `errors: :elixir`,
  `error` is an Elixir map with `"kind"` and `"message"`; with
  `{:packed, max}`, it is the error value packed by `Glebe.Value.pack/4`
  for another actor.
  Either is made from the heap as it was when the error was raised. An
  Elixir exception from a bug in the library is logged and becomes an
  error of kind `internal`. After an error, the heap's objects and
  counters are as they were before the turn, so `heap` is still current.

  `heap` must be the calling process's current heap: the one the last
  turn in this process returned, or a new one.
  """
  def run(heap, fields, budget, fun, opts \\ []) do
    :erlang.put(@heap, heap)
    checkpoint = Heap.begin()
    :erlang.put(@charged, Heap.stored())
    :erlang.put(@fields, fields)
    :erlang.put(@budget, budget)
    fill(budget)
    :erlang.put(@self, Keyword.get(opts, :self, {:ref, nil, []}))
    form = Keyword.get(opts, :errors, :elixir)

    case Keyword.get(opts, :cpu) do
      nil -> Process.delete(@cpu)
      limit -> :erlang.put(@cpu, {reductions(), limit})
    end

    try do
      value = fun.()
      check_cpu()
      Heap.commit()
      {:ok, value, :erlang.get(@heap), :erlang.get(@fields), used()}
    catch
      # Build the error before rolling back, since it may read the heap.
      :throw, thrown ->
        error = error(form, thrown)
        Heap.rollback(checkpoint)
        {:error, error, used()}

      kind, reason ->
        Logger.error("Glebe internal error: " <> Exception.format(kind, reason, __STACKTRACE__))
        Heap.rollback(checkpoint)
        {:error, error(form, {:glebe_error, :internal, "the runtime failed"}), used()}
    after
      Enum.each(
        [@heap, @charged, @fields, @left, @reserve, @budget, @self, @cpu],
        &Process.delete/1
      )
    end
  end

  defp error(:elixir, {:glebe_error, kind, message}),
    do: %{"kind" => Atom.to_string(kind), "message" => message}

  # `raise` has checked that the value is a map with a "kind" string. If
  # it can't leave the actor, report that instead.
  defp error(:elixir, {:glebe_raise, value}) do
    Value.to_elixir(value, heap())
  catch
    {:glebe_error, kind, message} -> error(:elixir, {:glebe_error, kind, message})
  end

  defp error({:packed, _max}, {:glebe_error, kind, message}),
    do: Value.packed_error(kind, message)

  defp error({:packed, max} = form, {:glebe_raise, value}) do
    {packed, _count} = Value.pack(value, heap(), max)
    packed
  catch
    {:glebe_error, kind, message} -> error(form, {:glebe_error, kind, message})
  end

  defp error(form, :glebe_fuel),
    do: error(form, {:glebe_error, :fuel, "the turn ran out of fuel"})

  defp error(form, :glebe_cpu),
    do:
      error(
        form,
        {:glebe_error, :cpu, "the turn used far more CPU than its fuel accounts for"}
      )

  @doc "Returns the current turn's heap."
  def heap, do: :erlang.get(@heap)

  @doc """
  Replaces the current turn's heap, and charges for the tuples and
  functions stored since the heap it replaces (see `Glebe.Heap`).
  """
  def put_heap(_heap), do: charge_stored()

  @doc """
  Charges for the tuples and functions stored in the heap since the last
  call, or since the turn began (see `Glebe.Heap`).
  """
  def charge_stored do
    stored = Heap.stored()

    case :erlang.get(@charged) do
      ^stored ->
        :ok

      charged ->
        :erlang.put(@charged, stored)
        Glebe.Cost.charge_store(stored - charged)
    end
  end

  @doc "Returns field `index` of the actor running the turn."
  def field(index), do: elem(:erlang.get(@fields), index)

  @doc "Returns the fields of the actor running the turn, as a tuple."
  def field_values, do: :erlang.get(@fields)

  @doc "Sets field `index` of the actor running the turn."
  def set_field(index, value) do
    :erlang.put(@fields, put_elem(:erlang.get(@fields), index, value))
    :ok
  end

  @doc false
  # Replaces all the fields of the actor running the turn with the tuple
  # `fields`, which may differ in size, for an upgrade.
  def put_fields(fields) when is_tuple(fields) do
    :erlang.put(@fields, fields)
    :ok
  end

  @doc "Returns the reference to the actor running the turn."
  def this, do: :erlang.get(@self)

  @doc """
  Adds `cost` to the fuel used. Throws `:glebe_fuel` once the total passes
  the budget, and `:glebe_cpu` once the turn's reductions pass its `:cpu`
  limit. No `try` in the program catches either.
  """
  def charge(cost) do
    # Count down only to the next reduction check, so the common case is
    # one read, one write and one comparison. The rest of the budget waits
    # in the reserve until the count goes below zero.
    left = :erlang.get(@left) - cost
    :erlang.put(@left, left)
    if left < 0, do: refill()
    :ok
  end

  @doc """
  Returns the process dictionary key of the fuel left until the next
  check, so compiled code can count it down as `charge/1` does without a
  call. When the count goes below zero, the code must call `refill/0`.
  """
  def left_key, do: @left

  @doc """
  Moves fuel from the reserve to the count, after the count went below
  zero. Throws as `charge/1` does.
  """
  def refill do
    total = :erlang.get(@left) + :erlang.get(@reserve)
    if total < 0, do: throw(:glebe_fuel)
    check_cpu()
    # Answer a collection pass here, so a long turn doesn't hold it up.
    Glebe.Actor.answer_in_turn()
    fill(total)
  end

  # Splits `total` fuel between the count and the reserve.
  defp fill(total) do
    left = min(total, @cpu_interval)
    :erlang.put(@left, left)
    :erlang.put(@reserve, total - left)
  end

  defp used, do: :erlang.get(@budget) - :erlang.get(@left) - :erlang.get(@reserve)

  defp check_cpu do
    case :erlang.get(@cpu) do
      :undefined -> :ok
      {start, limit} -> if reductions() - start > limit, do: throw(:glebe_cpu), else: :ok
    end
  end

  defp reductions do
    {:reductions, n} = Process.info(self(), :reductions)
    n
  end

  @doc """
  Allocates with `fun`, which takes the heap and returns `{value, heap}`,
  and returns the value.
  """
  def alloc(fun) do
    {value, heap} = fun.(heap())
    put_heap(heap)
    value
  end

  @doc "Returns the empty heap a new actor starts with."
  def new_heap, do: Heap.new()
end
