defmodule Glebe.Turn do
  @moduledoc """
  Runs a turn and holds its state: the actor's heap, its fields, the fuel
  used and the budget.

  The state lives in the process dictionary of the process running the
  turn, which is the actor's own process. Compiled code reads and changes
  it in place, so an error thrown anywhere in a turn, even inside
  `Glebe.Ops`, never loses the changes made before it. A turn that fails
  is undone by putting back the heap and fields from before it, which
  copies nothing because both are immutable.
  """

  alias Glebe.{Heap, Value}
  require Logger

  @heap :glebe_heap
  @fields :glebe_fields
  @fuel :glebe_fuel
  @budget :glebe_budget
  @self :glebe_self
  @cpu :glebe_cpu

  # Check the reduction count each time the fuel used passes a multiple of
  # this, and when the turn ends.
  @cpu_interval 1024

  @doc """
  Runs `fun` as a turn with `heap` and `fields`, and at most `budget` fuel.

  Options:

    * `:cpu` - the most reductions the turn may use. Past it the turn
      fails with `cpu`. Fuel should run out long before, so passing it
      points to a built-in priced too low. Default: no limit.
    * `:self` - the reference `this` returns.

  Returns `{:ok, value, heap, fields, fuel}` with what `fun` returned and
  the state it left, or `{:error, error, fuel}` where `error` is an Elixir
  map with `"kind"` and `"message"`, converted with the heap as it was when
  the error was raised. An Elixir exception from a bug in the library is
  logged and becomes an error of kind `internal`.
  """
  def run(heap, fields, budget, fun, opts \\ []) do
    Process.put(@heap, heap)
    Process.put(@fields, fields)
    Process.put(@fuel, 0)
    Process.put(@budget, budget)
    Process.put(@self, Keyword.get(opts, :self, {:ref, nil}))

    case Keyword.get(opts, :cpu) do
      nil -> Process.delete(@cpu)
      limit -> Process.put(@cpu, {reductions(), limit})
    end

    try do
      value = fun.()
      check_cpu()
      {:ok, value, Process.get(@heap), Process.get(@fields), Process.get(@fuel)}
    catch
      :throw, thrown ->
        {:error, error(thrown), Process.get(@fuel)}

      kind, reason ->
        Logger.error("Glebe internal error: " <> Exception.format(kind, reason, __STACKTRACE__))
        {:error, %{"kind" => "internal", "message" => "the runtime failed"}, Process.get(@fuel)}
    after
      Enum.each([@heap, @fields, @fuel, @budget, @self, @cpu], &Process.delete/1)
    end
  end

  defp error({:glebe_error, kind, message}),
    do: %{"kind" => Atom.to_string(kind), "message" => message}

  # `raise` has checked that the value is a map with a "kind" string. If
  # it can't leave the actor, report that instead.
  defp error({:glebe_raise, value}) do
    Value.to_elixir(value, heap())
  catch
    {:glebe_error, kind, message} -> error({:glebe_error, kind, message})
  end

  defp error(:glebe_fuel), do: %{"kind" => "fuel", "message" => "the turn ran out of fuel"}

  defp error(:glebe_cpu),
    do: %{"kind" => "cpu", "message" => "the turn used far more CPU than its fuel accounts for"}

  @doc "Returns the current turn's heap."
  def heap, do: Process.get(@heap)

  @doc "Replaces the current turn's heap."
  def put_heap(heap) do
    Process.put(@heap, heap)
    :ok
  end

  @doc "Returns field `index` of the actor running the turn."
  def field(index), do: elem(Process.get(@fields), index)

  @doc "Returns the fields of the actor running the turn, as a tuple."
  def field_values, do: Process.get(@fields)

  @doc "Sets field `index` of the actor running the turn."
  def set_field(index, value) do
    Process.put(@fields, put_elem(Process.get(@fields), index, value))
    :ok
  end

  @doc """
  Returns the reference to the actor running the turn. Until references
  exist (stage 3), this is a placeholder.
  """
  def this, do: Process.get(@self)

  @doc """
  Adds `cost` to the fuel used. Throws `:glebe_fuel` once the total passes
  the budget, and `:glebe_cpu` once the turn's reductions pass its `:cpu`
  limit. No `try` in the program catches either.
  """
  def charge(cost) do
    before = Process.get(@fuel)
    used = before + cost
    Process.put(@fuel, used)
    if used > Process.get(@budget), do: throw(:glebe_fuel)
    if div(used, @cpu_interval) != div(before, @cpu_interval), do: check_cpu()
    :ok
  end

  defp check_cpu do
    case Process.get(@cpu) do
      nil -> :ok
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
