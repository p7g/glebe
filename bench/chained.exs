# Measures what a statement pays to get an expression's value from
# another closure.
#
#     mix run bench/chained.exs
#
# The loop is `while i < n { i += 1 }`, 6 fuel per pass, hand-written as
# closures with the argument list `Glebe.Compile` uses: the fuel count,
# 8 locals, a tuple and `k`. Each variant works out `i < n` and `i + 1`
# in a different place. None handles operands that aren't small integers.
defmodule Chained do
  alias Glebe.Turn
  @left Turn.left_key()
  @slow :"$glebe_slow"
  @in_dict :in_dict

  defmacrop pay(f, cost) do
    quote do
      left =
        case unquote(f) do
          count when is_integer(count) -> count - unquote(cost)
          _ -> :erlang.get(@left) - unquote(cost)
        end

      if left < 0 do
        :erlang.put(@left, left)
        Turn.refill()
        @in_dict
      else
        left
      end
    end
  end

  # n in r0, i in r1.

  # 1. As `Glebe.Compile` did before its expressions passed their value
  # on: a statement calls an expression closure and waits for its value. The call isn't the statement's last
  # action, so the statement saves every local on the stack before it
  # and reads them back after.
  def direct do
    test = fn r0, r1, _r2, _r3, _r4, _r5, _r6, _r7, _o ->
      if is_number(r1) and is_number(r0), do: r1 < r0, else: @slow
    end

    plus = fn _r0, r1, _r2, _r3, _r4, _r5, _r6, _r7, _o ->
      if is_integer(r1), do: r1 + 1, else: @slow
    end

    head = fn f, r0, r1, r2, r3, r4, r5, r6, r7, o, k ->
      case test.(r0, r1, r2, r3, r4, r5, r6, r7, o) do
        true -> elem(k, 4).(pay(f, 6), r0, r1, r2, r3, r4, r5, r6, r7, o, k)
        false -> elem(k, 1).(f, r0, r1, r2, r3, r4, r5, r6, r7, o, elem(k, 2))
      end
    end

    store = fn f, r0, r1, r2, r3, r4, r5, r6, r7, o, k ->
      case plus.(r0, r1, r2, r3, r4, r5, r6, r7, o) do
        @slow -> throw(:slow)
        new -> head.(f, r0, new, r2, r3, r4, r5, r6, r7, o, k)
      end
    end

    run(head, store)
  end

  # 2. As `Glebe.Compile` does now, but with the value as the last
  # argument, not the first: an expression closure doesn't return, it
  # calls the closure that takes its value. Every call is a closure's
  # last action, so nothing is saved.
  def chained do
    decide = fn f, r0, r1, r2, r3, r4, r5, r6, r7, o, k, value ->
      case value do
        true -> elem(k, 4).(pay(f, 6), r0, r1, r2, r3, r4, r5, r6, r7, o, k)
        false -> elem(k, 1).(f, r0, r1, r2, r3, r4, r5, r6, r7, o, elem(k, 2))
      end
    end

    head = fn f, r0, r1, r2, r3, r4, r5, r6, r7, o, k ->
      if is_number(r1) and is_number(r0),
        do: decide.(f, r0, r1, r2, r3, r4, r5, r6, r7, o, k, r1 < r0),
        else: throw(:slow)
    end

    put = fn f, r0, _r1, r2, r3, r4, r5, r6, r7, o, k, value ->
      head.(f, r0, value, r2, r3, r4, r5, r6, r7, o, k)
    end

    store = fn f, r0, r1, r2, r3, r4, r5, r6, r7, o, k ->
      if is_integer(r1),
        do: put.(f, r0, r1, r2, r3, r4, r5, r6, r7, o, k, r1 + 1),
        else: throw(:slow)
    end

    run(head, store)
  end

  # 3. The expression is worked out in the statement's own closure. A
  # compiler needs one such closure for each statement, operator and
  # place its operands can be.
  def fused do
    head = fn f, r0, r1, r2, r3, r4, r5, r6, r7, o, k ->
      if is_number(r1) and is_number(r0) do
        if r1 < r0,
          do: elem(k, 4).(pay(f, 6), r0, r1, r2, r3, r4, r5, r6, r7, o, k),
          else: elem(k, 1).(f, r0, r1, r2, r3, r4, r5, r6, r7, o, elem(k, 2))
      else
        throw(:slow)
      end
    end

    store = fn f, r0, r1, r2, r3, r4, r5, r6, r7, o, k ->
      if is_integer(r1),
        do: head.(f, r0, r1 + 1, r2, r3, r4, r5, r6, r7, o, k),
        else: throw(:slow)
    end

    run(head, store)
  end

  # 4. As 2, with every closure taking the value `v` and a list of saved
  # values `w` as its last arguments, so all closures have one shape.
  def chained_one_shape do
    decide = fn f, r0, r1, r2, r3, r4, r5, r6, r7, o, k, v, w ->
      case v do
        true -> elem(k, 4).(pay(f, 6), r0, r1, r2, r3, r4, r5, r6, r7, o, k, v, w)
        false -> elem(k, 1).(f, r0, r1, r2, r3, r4, r5, r6, r7, o, elem(k, 2), v, w)
      end
    end

    head = fn f, r0, r1, r2, r3, r4, r5, r6, r7, o, k, _v, w ->
      if is_number(r1) and is_number(r0),
        do: decide.(f, r0, r1, r2, r3, r4, r5, r6, r7, o, k, r1 < r0, w),
        else: throw(:slow)
    end

    put = fn f, r0, _r1, r2, r3, r4, r5, r6, r7, o, k, v, w ->
      head.(f, r0, v, r2, r3, r4, r5, r6, r7, o, k, v, w)
    end

    store = fn f, r0, r1, r2, r3, r4, r5, r6, r7, o, k, _v, w ->
      if is_integer(r1),
        do: put.(f, r0, r1, r2, r3, r4, r5, r6, r7, o, k, r1 + 1, w),
        else: throw(:slow)
    end

    done = fn f, _r0, r1, _r2, _r3, _r4, _r5, _r6, _r7, _o, _k, _v, _w ->
      :erlang.put(@left, f)
      r1
    end

    fn n ->
      f = :erlang.get(@left) - 8
      head.(f, n, 0, nil, nil, nil, nil, nil, nil, nil, {head, done, nil, nil, store}, nil, [])
    end
  end

  defp run(head, store) do
    done = fn f, _r0, r1, _r2, _r3, _r4, _r5, _r6, _r7, _o, _k ->
      :erlang.put(@left, f)
      r1
    end

    fn n ->
      f = :erlang.get(@left) - 8
      head.(f, n, 0, nil, nil, nil, nil, nil, nil, nil, {head, done, nil, nil, store})
    end
  end

  def measure(name, fun, n) do
    times =
      for _ <- 1..15 do
        {us, {:ok, ^n, _, fuel}} =
          :timer.tc(fn -> Turn.run({}, 1_000_000_000_000, fn -> fun.(n) end) end)

        {us, fuel}
      end

    {us, fuel} = Enum.min(times)
    IO.puts("#{name}\t#{fuel}\t#{Float.round(us * 1000 / n, 1)} ns/pass")
  end
end

n = 200_000
Chained.measure("direct", Chained.direct(), n)
Chained.measure("chained", Chained.chained(), n)
Chained.measure("chained, one shape", Chained.chained_one_shape(), n)
Chained.measure("fused", Chained.fused(), n)
