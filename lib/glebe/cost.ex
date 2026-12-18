defmodule Glebe.Cost do
  @moduledoc """
  Holds the fuel prices of the built-in functions whose work grows with
  their input, and of joining strings with `+`.

  Every other built-in, and every call of one, costs only the expression
  nodes it is made of. A price is in thousandths of a unit of fuel per unit
  of work, and a charge is the price times the units, rounded up. The unit
  is named with each price below: an element read or built, a byte read or
  built, or a comparison.

  Prices change only with `version/0`, so a turn that runs on one version
  of the table always uses the same fuel. A test records the fuel of a set
  of small programs, so a change to a price shows up there.
  """

  alias Glebe.Turn

  @version 2

  # Version 2 adds compare, key and store to version 1. Both set one unit of fuel to about 10 ns of built-in work, as
  # measured by the builtins section of bench/micro.exs on an Apple M4 Max
  # with OTP 28. Interpreted code gets 8 to 18 ns per unit of fuel
  # there, so a unit of fuel never buys much more time in a built-in than in
  # interpreted code. Each price is the larger of two runs' time per unit,
  # divided by 10 ns and rounded up to a tenth, and at least a tenth: a string built for
  # less would be bounded only by the memory limit.
  @prices %{
    # Per element of the list.
    "List.contains" => 1000,
    "List.index_of" => 1300,
    "List.reverse" => 2000,
    "List.slice" => 2800,
    "List.sum" => 1100,
    "List.enumerate" => 7300,
    "List.insert" => 1900,
    "List.remove_at" => 1900,
    # Per element of the list, besides what the function it calls costs.
    "List.map" => 7600,
    "List.filter" => 7800,
    "List.find" => 6000,
    "List.any" => 7000,
    "List.all" => 6200,
    "List.count" => 6300,
    "List.reduce" => 6600,
    # Per comparison: n times the base-2 logarithm of n + 1, rounded up.
    "List.sort" => 900,
    # Per element of both lists.
    "List.concat" => 1800,
    # Per byte of the string built.
    "List.join" => 300,
    # Per entry of the map, or of both maps for merge.
    "Map.keys" => 5800,
    "Map.values" => 6000,
    "Map.items" => 6600,
    "Map.merge" => 19_300,
    # Per byte of the string read.
    "String.len" => 100,
    "String.upper" => 1000,
    "String.lower" => 700,
    "String.trim" => 100,
    "String.split" => 600,
    "String.contains" => 100,
    "String.starts_with" => 100,
    "String.ends_with" => 100,
    "String.slice" => 4700,
    "String.codes" => 1400,
    "int" => 800,
    "float" => 700,
    # Per byte of the string built.
    "String.replace" => 1000,
    "String.repeat" => 100,
    "+" => 100,
    "inspect" => 2900,
    "string" => 2900,
    # Per element of the list read.
    "String.from_codes" => 1600,
    # Per element, entry and tuple element copied.
    "copy" => 2600,
    # Per pair of elements, entries or tuple elements compared by ==, !=,
    # is, ordering, List.contains, List.index_of, List.sort, min and max,
    # and per 256 bytes of a pair of strings compared. Charged a pair at a
    # time, so it rounds up to whole fuel.
    "compare" => 2000,
    # Per tuple element of a map key normalized.
    "key" => 2000,
    # Per element of a tuple, or of a function's captures, stored in a
    # list, map or box, counted as Glebe.Ops.size/1 counts: the collector
    # walks it once for each place it is stored.
    "store" => 1000
  }

  @compare_fuel div(Map.fetch!(@prices, "compare") + 999, 1000)
  @key_fuel div(Map.fetch!(@prices, "key") + 999, 1000)
  @store_milli Map.fetch!(@prices, "store")

  @doc "Returns the version of the price table."
  def version, do: @version

  @doc "Returns the price table: each name's price in thousandths of fuel per unit."
  def prices, do: @prices

  @doc """
  Returns the fuel `units` of work in the built-in `name` cost. Raises
  `KeyError` if `name` has no price.
  """
  def price(name, units), do: div(Map.fetch!(@prices, name) * units + 999, 1000)

  @doc """
  Charges the running turn for `units` of work in the built-in `name`.
  Throws as `Glebe.Turn.charge/1` does once the budget is spent.
  """
  def charge(name, units), do: Turn.charge(price(name, units))

  @doc """
  Charges the running turn for comparing `units` pairs. Pass it as the
  `charge` of `Glebe.Ops.equal?/4`, `Glebe.Ops.compare/5` and
  `Glebe.Ops.same?/3`.
  """
  def charge_compare(units), do: Turn.charge(units * @compare_fuel)

  @doc """
  Charges the running turn for normalizing `units` tuple elements of a map
  key. Pass it as the `charge` of `Glebe.Heap.key/2` and the map functions.
  """
  def charge_key(units), do: Turn.charge(units * @key_fuel)

  @doc """
  Charges the running turn for storing tuples and functions of total size
  `units`, as `charge("store", units)` does without looking up the price.
  """
  def charge_store(units), do: Turn.charge(div(units * @store_milli + 999, 1000))
end
