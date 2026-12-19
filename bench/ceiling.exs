# Estimates what compiling Glebe to BEAM code could gain, before any
# compiler exists. Four loops from bench/core.glebe are written by hand
# the way a compiler would emit them, in three variants:
#
#   * Pdict: locals are Erlang variables and loops are tail calls. Every
#     operator checks its operands' types and falls back to `Glebe.Ops`.
#     Fuel is charged at the same points and in the same amounts as the
#     closure compiler charges it, in the process dictionary.
#   * Reg: the same, with the fuel count carried in a variable. It is
#     written to the process dictionary before any call that can charge
#     or throw, and read back after one that can charge.
#   * Free: the same with no fuel.
#
#     heavy --budget 5m -- mix run bench/ceiling.exs

defmodule Ceiling.Rt do
  # What the generated code calls for anything but the fast paths.
  alias Glebe.{Cost, Heap, Ops, Turn}

  def get({:obj, id}, key), do: Heap.get(Turn.heap(), id, key, &Cost.charge_key/1)

  def get({:tup, elements, _}, key),
    do: elem(elements, Heap.index!(key, tuple_size(elements), "tuple"))

  def get({:bytes, data}, key), do: :binary.at(data, Heap.index!(key, byte_size(data), "bytes"))

  def add(a, b) when is_binary(a) and is_binary(b) do
    Cost.charge("+", byte_size(a) + byte_size(b))
    a <> b
  end

  def add(a, b), do: Ops.binary(:+, a, b, Turn.heap())

  def compare(op, a, b, accept),
    do: Ops.compare(op, a, b, Turn.heap(), &Cost.charge_compare/1) in accept

  def range_end(n) when is_integer(n), do: n - 1
end

defmodule Ceiling.Macros do
  @small_max Bitwise.bsl(1, 59) - 1

  # An integer result, checked against the cap only when it is a bignum.
  defmacro small(expr) do
    quote do
      case unquote(expr) do
        n when n > unquote(@small_max) or n < unquote(-@small_max) -> Glebe.Ops.int(n)
        n -> n
      end
    end
  end

  defmacro add(a, b, slow) do
    quote do
      if is_integer(unquote(a)) and is_integer(unquote(b)),
        do: small(unquote(a) + unquote(b)),
        else: unquote(slow)
    end
  end

  defmacro sub(a, b, slow) do
    quote do
      if is_integer(unquote(a)) and is_integer(unquote(b)),
        do: small(unquote(a) - unquote(b)),
        else: unquote(slow)
    end
  end

  defmacro mul(a, b, slow) do
    quote do
      if is_integer(unquote(a)) and is_integer(unquote(b)),
        do: small(unquote(a) * unquote(b)),
        else: unquote(slow)
    end
  end

  # A floored modulo by a positive constant.
  defmacro mod(a, c, slow) do
    quote do
      if is_integer(unquote(a)) do
        case rem(unquote(a), unquote(c)) do
          r when r < 0 -> r + unquote(c)
          r -> r
        end
      else
        unquote(slow)
      end
    end
  end

  defmacro index(c, i, slow) do
    quote do
      case unquote(c) do
        {:bytes, bin}
        when is_integer(unquote(i)) and unquote(i) >= 0 and unquote(i) < byte_size(bin) ->
          :binary.at(bin, unquote(i))

        _ ->
          unquote(slow)
      end
    end
  end

  defmacro cmp(op, a, b, slow) do
    quote do
      if is_number(unquote(a)) and is_number(unquote(b)),
        do: unquote(op)(unquote(a), unquote(b)),
        else: unquote(slow)
    end
  end
end

defmodule Ceiling.Pdict do
  import Ceiling.Macros
  alias Ceiling.Rt
  alias Glebe.{Ops, Turn}
  alias Glebe.Builtins.Impl

  @left Turn.left_key()

  defmacrop charge(cost) do
    quote do
      left = :erlang.get(@left) - unquote(cost)
      :erlang.put(@left, left)
      if left < 0, do: Turn.refill()
    end
  end

  def count(n) do
    charge(6)
    count_loop(0, n)
  end

  defp count_loop(i, n) do
    if cmp(:<, i, n, Rt.compare(:<, i, n, [:lt])) do
      charge(6)
      count_loop(add(i, 1, Rt.add(i, 1)), n)
    else
      charge(2)
      i
    end
  end

  def checksum(data) do
    charge(10)
    last = Rt.range_end(Glebe.Builtins.Bytes.len(data))
    checksum_loop(0, last, data, 1, 0)
  end

  defp checksum_loop(i, last, data, a, b) when i <= last do
    charge(17)
    x = index(data, i, Rt.get(data, i))
    t = add(a, x, Rt.add(a, x))
    a = mod(t, 65521, Ops.binary(:%, t, 65521, nil))
    t = add(b, a, Rt.add(b, a))
    b = mod(t, 65521, Ops.binary(:%, t, 65521, nil))
    checksum_loop(i + 1, last, data, a, b)
  end

  defp checksum_loop(_i, _last, _data, a, b) do
    charge(7)
    t = mul(b, 65536, Ops.binary(:*, b, 65536, nil))
    add(t, a, Rt.add(t, a))
  end

  def fib(n) do
    charge(4)

    if cmp(:<, n, 2, Rt.compare(:<, n, 2, [:lt])) do
      charge(2)
      n
    else
      charge(12)
      a = fib(sub(n, 1, Ops.binary(:-, n, 1, nil)))
      b = fib(sub(n, 2, Ops.binary(:-, n, 2, nil)))
      add(a, b, Rt.add(a, b))
    end
  end

  def hex(c) do
    charge(8)

    if cmp(:>=, c, 48, Rt.compare(:>=, c, 48, [:gt, :eq])) and
         cmp(:<=, c, 57, Rt.compare(:<=, c, 57, [:lt, :eq])) do
      charge(4)
      sub(c, 48, Ops.binary(:-, c, 48, nil))
    else
      charge(7)

      if cmp(:>=, c, 65, Rt.compare(:>=, c, 65, [:gt, :eq])) and
           cmp(:<=, c, 70, Rt.compare(:<=, c, 70, [:lt, :eq])) do
        charge(4)
        sub(c, 55, Ops.binary(:-, c, 55, nil))
      else
        charge(7)

        if cmp(:>=, c, 97, Rt.compare(:>=, c, 97, [:gt, :eq])) and
             cmp(:<=, c, 102, Rt.compare(:<=, c, 102, [:lt, :eq])) do
          charge(4)
          sub(c, 87, Ops.binary(:-, c, 87, nil))
        else
          throw({:glebe_error, :http, "a percent escape isn't hexadecimal"})
        end
      end
    end
  end

  def decode(data) do
    charge(13)
    n = Glebe.Builtins.Bytes.len(data)
    out = Turn.alloc(&Glebe.Heap.new_list(&1, []))
    decode_loop(0, n, data, out)
  end

  defp decode_loop(i, n, data, out) do
    if cmp(:<, i, n, Rt.compare(:<, i, n, [:lt])) do
      charge(16)
      c = index(data, i, Rt.get(data, i))
      t = add(i, 2, Rt.add(i, 2))

      if c == 37 and cmp(:<, t, n, Rt.compare(:<, t, n, [:lt])) do
        charge(22)
        j = add(i, 1, Rt.add(i, 1))
        h = hex(index(data, j, Rt.get(data, j)))
        k = add(i, 2, Rt.add(i, 2))
        l = hex(index(data, k, Rt.get(data, k)))
        m = mul(h, 16, Ops.binary(:*, h, 16, nil))
        Impl.list_push(out, add(m, l, Rt.add(m, l)))
        decode_loop(add(i, 3, Rt.add(i, 3)), n, data, out)
      else
        charge(3)

        c =
          if c == 43 do
            charge(3)
            32
          else
            c
          end

        charge(9)
        Impl.list_push(out, c)
        decode_loop(add(i, 1, Rt.add(i, 1)), n, data, out)
      end
    else
      charge(5)
      Impl.call("Bytes", "from", [out])
    end
  end
end

defmodule Ceiling.Reg do
  import Ceiling.Macros
  alias Ceiling.Rt
  alias Glebe.{Ops, Turn}
  alias Glebe.Builtins.Impl

  @left Turn.left_key()

  # Counts `cost` off the fuel in the variable `f`.
  defmacrop charge(f, cost) do
    quote do
      case unquote(f) - unquote(cost) do
        left when left < 0 ->
          :erlang.put(@left, left)
          Turn.refill()
          :erlang.get(@left)

        left ->
          left
      end
    end
  end

  # Runs `call`, which can charge, with the process dictionary holding
  # the fuel count. Returns `{result, fuel}` without building the tuple.
  defmacrop synced(f, call) do
    quote do
      :erlang.put(@left, unquote(f))
      result = unquote(call)
      {result, :erlang.get(@left)}
    end
  end

  def count(n) do
    f = charge(:erlang.get(@left), 6)
    count_loop(0, n, f)
  end

  defp count_loop(i, n, f) when is_integer(i) and is_integer(n) do
    if i < n do
      f = charge(f, 6)
      count_loop(small(i + 1), n, f)
    else
      :erlang.put(@left, charge(f, 2))
      i
    end
  end

  def checksum(data) do
    f = charge(:erlang.get(@left), 10)
    last = Rt.range_end(Glebe.Builtins.Bytes.len(data))
    checksum_loop(0, last, data, 1, 0, f)
  end

  defp checksum_loop(i, last, data, a, b, f) when i <= last do
    f = charge(f, 17)

    # The slow paths write the count back first and read it after.
    {x, f} =
      case data do
        {:bytes, bin} when i >= 0 and i < byte_size(bin) -> {:binary.at(bin, i), f}
        _ -> synced(f, Rt.get(data, i))
      end

    {t, f} =
      if is_integer(a) and is_integer(x), do: {small(a + x), f}, else: synced(f, Rt.add(a, x))

    {a, f} =
      if is_integer(t),
        do: {mod(t, 65521, nil), f},
        else: synced(f, Ops.binary(:%, t, 65521, nil))

    {t, f} =
      if is_integer(b) and is_integer(a), do: {small(b + a), f}, else: synced(f, Rt.add(b, a))

    {b, f} =
      if is_integer(t),
        do: {mod(t, 65521, nil), f},
        else: synced(f, Ops.binary(:%, t, 65521, nil))

    checksum_loop(i + 1, last, data, a, b, f)
  end

  defp checksum_loop(_i, _last, _data, a, b, f) do
    :erlang.put(@left, charge(f, 7))
    t = mul(b, 65536, Ops.binary(:*, b, 65536, nil))
    add(t, a, Rt.add(t, a))
  end

  # A call passes the fuel count in the process dictionary, so a function
  # reads it on entry and writes it before each call and return.
  def fib(n) do
    f = charge(:erlang.get(@left), 4)

    if cmp(:<, n, 2, Rt.compare(:<, n, 2, [:lt])) do
      :erlang.put(@left, charge(f, 2))
      n
    else
      :erlang.put(@left, charge(f, 12))
      a = fib(sub(n, 1, Ops.binary(:-, n, 1, nil)))
      b = fib(sub(n, 2, Ops.binary(:-, n, 2, nil)))
      add(a, b, Rt.add(a, b))
    end
  end

  # Like `fib/1`, but a call passes the fuel count as an argument and
  # returns it in the process dictionary.
  def fib_arg(n) do
    r = fib_arg(n, :erlang.get(@left))
    r
  end

  defp fib_arg(n, f) do
    f = charge(f, 4)

    if cmp(:<, n, 2, Rt.compare(:<, n, 2, [:lt])) do
      :erlang.put(@left, charge(f, 2))
      n
    else
      f = charge(f, 12)
      a = fib_arg(sub(n, 1, Ops.binary(:-, n, 1, nil)), f)
      b = fib_arg(sub(n, 2, Ops.binary(:-, n, 2, nil)), :erlang.get(@left))
      add(a, b, Rt.add(a, b))
    end
  end

  # hex takes and returns the fuel count through the process dictionary.
  def hex(c, f) do
    f = charge(f, 8)

    if is_integer(c) do
      cond do
        c >= 48 and c <= 57 ->
          :erlang.put(@left, charge(f, 4))
          c - 48

        true ->
          f = charge(f, 7)

          cond do
            c >= 65 and c <= 70 ->
              :erlang.put(@left, charge(f, 4))
              c - 55

            true ->
              f = charge(f, 7)

              if c >= 97 and c <= 102 do
                :erlang.put(@left, charge(f, 4))
                c - 87
              else
                :erlang.put(@left, f)
                throw({:glebe_error, :http, "a percent escape isn't hexadecimal"})
              end
          end
      end
    else
      :erlang.put(@left, f)
      Ceiling.Pdict.hex(c)
    end
  end

  def decode(data) do
    :erlang.put(@left, charge(:erlang.get(@left), 13))
    n = Glebe.Builtins.Bytes.len(data)
    out = Turn.alloc(&Glebe.Heap.new_list(&1, []))
    decode_loop(0, n, data, out, :erlang.get(@left))
  end

  defp decode_loop(i, n, {:bytes, bin} = data, out, f)
       when is_integer(i) and is_integer(n) and i >= 0 do
    if i < n do
      f = charge(f, 16)
      c = if i < byte_size(bin), do: :binary.at(bin, i), else: Rt.get(data, i)

      if c == 37 and i + 2 < n do
        f = charge(f, 22)
        h = hex(Rt.get(data, i + 1), f)
        l = hex(Rt.get(data, i + 2), :erlang.get(@left))
        Impl.list_push(out, h * 16 + l)
        decode_loop(i + 3, n, data, out, :erlang.get(@left))
      else
        f = charge(f, 3)
        {c, f} = if c == 43, do: {32, charge(f, 3)}, else: {c, f}
        f = charge(f, 9)
        # List.push can throw but not charge, so write the count and keep it.
        :erlang.put(@left, f)
        Impl.list_push(out, c)
        decode_loop(i + 1, n, data, out, f)
      end
    else
      :erlang.put(@left, charge(f, 5))
      Impl.call("Bytes", "from", [out])
    end
  end
end

defmodule Ceiling.Free do
  import Ceiling.Macros
  alias Ceiling.Rt
  alias Glebe.{Ops, Turn}
  alias Glebe.Builtins.Impl

  def count(n), do: count_loop(0, n)

  defp count_loop(i, n) do
    if cmp(:<, i, n, Rt.compare(:<, i, n, [:lt])),
      do: count_loop(add(i, 1, Rt.add(i, 1)), n),
      else: i
  end

  def checksum(data) do
    last = Rt.range_end(Glebe.Builtins.Bytes.len(data))
    checksum_loop(0, last, data, 1, 0)
  end

  defp checksum_loop(i, last, data, a, b) when i <= last do
    x = index(data, i, Rt.get(data, i))
    t = add(a, x, Rt.add(a, x))
    a = mod(t, 65521, Ops.binary(:%, t, 65521, nil))
    t = add(b, a, Rt.add(b, a))
    b = mod(t, 65521, Ops.binary(:%, t, 65521, nil))
    checksum_loop(i + 1, last, data, a, b)
  end

  defp checksum_loop(_i, _last, _data, a, b) do
    t = mul(b, 65536, Ops.binary(:*, b, 65536, nil))
    add(t, a, Rt.add(t, a))
  end

  def fib(n) do
    if cmp(:<, n, 2, Rt.compare(:<, n, 2, [:lt])) do
      n
    else
      a = fib(sub(n, 1, Ops.binary(:-, n, 1, nil)))
      b = fib(sub(n, 2, Ops.binary(:-, n, 2, nil)))
      add(a, b, Rt.add(a, b))
    end
  end

  def hex(c) do
    cond do
      cmp(:>=, c, 48, false) and cmp(:<=, c, 57, false) -> sub(c, 48, nil)
      cmp(:>=, c, 65, false) and cmp(:<=, c, 70, false) -> sub(c, 55, nil)
      cmp(:>=, c, 97, false) and cmp(:<=, c, 102, false) -> sub(c, 87, nil)
    end
  end

  def decode(data) do
    n = Glebe.Builtins.Bytes.len(data)
    out = Turn.alloc(&Glebe.Heap.new_list(&1, []))
    decode_loop(0, n, data, out)
  end

  defp decode_loop(i, n, data, out) do
    if cmp(:<, i, n, Rt.compare(:<, i, n, [:lt])) do
      c = index(data, i, Rt.get(data, i))
      t = add(i, 2, Rt.add(i, 2))

      if c == 37 and cmp(:<, t, n, Rt.compare(:<, t, n, [:lt])) do
        j = add(i, 1, Rt.add(i, 1))
        h = hex(index(data, j, Rt.get(data, j)))
        k = add(i, 2, Rt.add(i, 2))
        l = hex(index(data, k, Rt.get(data, k)))
        m = mul(h, 16, Ops.binary(:*, h, 16, nil))
        Impl.list_push(out, add(m, l, Rt.add(m, l)))
        decode_loop(add(i, 3, Rt.add(i, 3)), n, data, out)
      else
        c = if c == 43, do: 32, else: c
        Impl.list_push(out, c)
        decode_loop(add(i, 1, Rt.add(i, 1)), n, data, out)
      end
    else
      Impl.call("Bytes", "from", [out])
    end
  end
end

defmodule Ceiling.Closures do
  # The loops as closures over a frame tuple, the way the closure compiler
  # could build them with three changes: an assignment builds the new frame
  # from the old one's elements instead of calling `setelement/3`, a
  # statement returns the frame itself instead of `{:ok, frame}`, and the
  # integer and bytes cases of each operator are inline. Fuel is charged
  # as today.
  import Ceiling.Macros
  alias Ceiling.Rt
  alias Glebe.{Ops, Turn}

  @left Turn.left_key()

  defmacrop charge(cost) do
    quote do
      left = :erlang.get(@left) - unquote(cost)
      :erlang.put(@left, left)
      if left < 0, do: Turn.refill()
    end
  end

  # Frame: {n, i}
  def count do
    body = fn {n, i} ->
      charge(6)
      {n, add(i, 1, Rt.add(i, 1))}
    end

    loop = fn loop, {n, i} = frame ->
      if cmp(:<, i, n, Rt.compare(:<, i, n, [:lt])) do
        case body.(frame) do
          frame when is_tuple(frame) -> loop.(loop, frame)
          other -> other
        end
      else
        frame
      end
    end

    first = fn {n, _} -> {n, 0} end
    last = fn frame -> [:return | elem(frame, 1)] end

    fn n ->
      charge(6)
      frame = loop.(loop, first.({n, nil}))
      charge(2)
      [:return | value] = last.(frame)
      value
    end
  end

  # Frame: {data, a, b, i}
  def checksum do
    index = fn frame ->
      c = elem(frame, 0)
      k = elem(frame, 3)
      index(c, k, Rt.get(c, k))
    end

    plus1 = fn frame ->
      a = elem(frame, 1)
      b = index.(frame)
      add(a, b, Rt.add(a, b))
    end

    mod1 = fn frame ->
      t = plus1.(frame)
      mod(t, 65521, Ops.binary(:%, t, 65521, nil))
    end

    stmt1 = fn {d, _, b, i} = frame -> {d, mod1.(frame), b, i} end

    plus2 = fn frame ->
      a = elem(frame, 2)
      b = elem(frame, 1)
      add(a, b, Rt.add(a, b))
    end

    mod2 = fn frame ->
      t = plus2.(frame)
      mod(t, 65521, Ops.binary(:%, t, 65521, nil))
    end

    stmt2 = fn {d, a, _, i} = frame -> {d, a, mod2.(frame), i} end

    body = fn frame ->
      charge(17)

      case stmt1.(frame) do
        frame when is_tuple(frame) -> stmt2.(frame)
        other -> other
      end
    end

    fn data ->
      charge(10)
      last = Rt.range_end(Glebe.Builtins.Bytes.len(data))
      {_, a, b, _} = for_range(0, last, {data, 1, 0, nil}, body)
      charge(7)
      t = mul(b, 65536, Ops.binary(:*, b, 65536, nil))
      add(t, a, Rt.add(t, a))
    end
  end

  defp for_range(i, last, {d, a, b, _}, body) when i <= last do
    case body.({d, a, b, i}) do
      frame when is_tuple(frame) -> for_range(i + 1, last, frame, body)
      other -> other
    end
  end

  defp for_range(_i, _last, frame, _body), do: frame
end

defmodule Ceiling.Chained do
  # The loops as closures that take the locals and the fuel count as
  # separate arguments. A statement doesn't return: it calls the next
  # statement with the locals as they now are, so the locals stay in
  # variables and no tuple is built. The closures are split as in
  # `Ceiling.Closures`.
  #
  # An expression closure takes the locals and returns a value. It can't
  # return a new fuel count as well, so it does only the work that charges
  # nothing and raises nothing, and returns `@slow` for the rest. The
  # statement then writes the count to the process dictionary, runs the
  # general code, and reads the count back.
  #
  # What runs after a block is a value passed along as `k`: a closure, or
  # a loop's `{test, body, k}`, which `while2/4` and `range4/8` run again.
  alias Ceiling.Rt
  alias Glebe.{Ops, Turn}

  @left Turn.left_key()
  @slow :"$glebe_slow"
  @small_max Bitwise.bsl(1, 59) - 1

  defmacrop charge(f, cost) do
    quote do
      case unquote(f) - unquote(cost) do
        left when left < 0 ->
          :erlang.put(@left, left)
          Turn.refill()
          :erlang.get(@left)

        left ->
          left
      end
    end
  end

  defmacrop add(a, b) do
    quote do
      if is_integer(unquote(a)) and is_integer(unquote(b)) do
        case unquote(a) + unquote(b) do
          n when n > @small_max or n < -@small_max -> @slow
          n -> n
        end
      else
        @slow
      end
    end
  end

  defmacrop mod(a, c) do
    quote do
      if is_integer(unquote(a)) do
        case rem(unquote(a), unquote(c)) do
          r when r < 0 -> r + unquote(c)
          r -> r
        end
      else
        @slow
      end
    end
  end

  # Runs `call`, which can charge or raise, with the process dictionary
  # holding the fuel count `f`. Returns `{result, fuel}`.
  defmacrop synced(f, call) do
    quote do
      :erlang.put(@left, unquote(f))
      result = unquote(call)
      {result, :erlang.get(@left)}
    end
  end

  # Locals: n, i
  def count do
    test = fn n, i -> if is_number(i) and is_number(n), do: i < n, else: @slow end

    body = fn f, n, i, k ->
      f = charge(f, 6)

      case add(i, 1) do
        @slow ->
          {v, f} = synced(f, Rt.add(i, 1))
          resume2(k, f, n, v)

        v ->
          resume2(k, f, n, v)
      end
    end

    done = fn f, _n, i ->
      :erlang.put(@left, charge(f, 2))
      i
    end

    fn n ->
      f = charge(:erlang.get(@left), 6)
      while2({test, body, done}, f, n, 0)
    end
  end

  defp while2({test, body, k} = loop, f, n, i) do
    case test.(n, i) do
      true ->
        body.(f, n, i, loop)

      false ->
        k.(f, n, i)

      @slow ->
        {more?, f} = synced(f, Rt.compare(:<, i, n, [:lt]))
        if more?, do: body.(f, n, i, loop), else: k.(f, n, i)
    end
  end

  defp resume2({_test, _body, _k} = loop, f, n, i), do: while2(loop, f, n, i)
  defp resume2(k, f, n, i), do: k.(f, n, i)

  # Locals: data, a, b, i
  def checksum do
    index = fn d, _a, _b, i ->
      case d do
        {:bytes, bin} when is_integer(i) and i >= 0 and i < byte_size(bin) -> :binary.at(bin, i)
        _ -> @slow
      end
    end

    plus1 = fn d, a, b, i ->
      x = index.(d, a, b, i)
      add(a, x)
    end

    mod1 = fn d, a, b, i ->
      t = plus1.(d, a, b, i)
      mod(t, 65521)
    end

    plus2 = fn _d, a, b, _i -> add(b, a) end

    mod2 = fn d, a, b, i ->
      t = plus2.(d, a, b, i)
      mod(t, 65521)
    end

    stmt2 = fn f, d, a, b, i, k ->
      case mod2.(d, a, b, i) do
        @slow ->
          {v, f} = synced(f, Ops.binary(:%, Rt.add(b, a), 65521, nil))
          resume4(k, f, d, a, v, i)

        v ->
          resume4(k, f, d, a, v, i)
      end
    end

    stmt1 = fn f, d, a, b, i, k ->
      case mod1.(d, a, b, i) do
        @slow ->
          {v, f} = synced(f, Ops.binary(:%, Rt.add(a, Rt.get(d, i)), 65521, nil))
          stmt2.(f, d, v, b, i, k)

        v ->
          stmt2.(f, d, v, b, i, k)
      end
    end

    body = fn f, d, a, b, i, k ->
      f = charge(f, 17)
      stmt1.(f, d, a, b, i, k)
    end

    done = fn f, _d, a, b, _i ->
      :erlang.put(@left, charge(f, 7))
      t = Ops.binary(:*, b, 65536, nil)
      Rt.add(t, a)
    end

    fn data ->
      f = charge(:erlang.get(@left), 10)
      last = Rt.range_end(Glebe.Builtins.Bytes.len(data))
      range4({last, body, done}, f, data, 1, 0, -1)
    end
  end

  # Runs the body for the index after `i`, or the code after the loop.
  defp range4({last, body, k} = loop, f, d, a, b, i) do
    if i < last, do: body.(f, d, a, b, i + 1, loop), else: k.(f, d, a, b, i)
  end

  defp resume4({_last, _body, _k} = loop, f, d, a, b, i), do: range4(loop, f, d, a, b, i)
  defp resume4(k, f, d, a, b, i), do: k.(f, d, a, b, i)
end

defmodule Ceiling do
  alias Glebe.{Bytes, Code, Heap, Turn, Value}

  def time(fun) do
    fun.()

    1..9
    |> Enum.map(fn _ -> elem(:timer.tc(fun), 0) end)
    |> Enum.sort()
    |> Enum.at(4)
  end

  # Returns a function that runs `fun` on `args` in a turn and returns
  # `{fuel, result}`.
  def turn(fun, args) do
    {args, heap} = Enum.map_reduce(args, Heap.new(), &Value.from_elixir/2)

    fn ->
      Heap.scratch(fn ->
        {:ok, value, heap, _, fuel} =
          Turn.run(heap, {}, 1_000_000_000_000, fn -> apply(fun, args) end)

        {fuel, Value.to_elixir(value, heap)}
      end)
    end
  end

  def run do
    :rand.seed(:exsss, {1, 2, 3})
    random = :erlang.list_to_binary(for _ <- 1..65_536, do: :rand.uniform(256) - 1)

    text =
      1..2000
      |> Enum.map_join("\n", fn i -> "line #{i}\tsome words in a row, and a few more of them" end)
      |> binary_part(0, 65_536)

    form = URI.encode_www_form(binary_part(text, 0, 30_000)) |> binary_part(0, 32_768)

    source = File.read!(Path.join(__DIR__, "core.glebe"))
    {:ok, %{"main" => module}} = Glebe.load(%{"main" => source})

    closures = fn name ->
      index = Map.fetch!(module.functions, name)
      fn args -> Code.call(module.hash, index, args) end
    end

    programs = [
      {"count", [200_000], 200_000},
      {"checksum", [%Bytes{data: random}], 65_536},
      {"fib", [24], 150_049},
      {"decode", [%Bytes{data: form}], 32_768}
    ]

    IO.puts(Enum.join(~w(program variant fuel ns/pass), "\t"))

    for {name, args, passes} <- programs do
      atom = String.to_atom(name)
      call = closures.(name)

      built =
        case name do
          "count" ->
            [{"closures2", Ceiling.Closures.count()}, {"closures3", Ceiling.Chained.count()}]

          "checksum" ->
            [
              {"closures2", Ceiling.Closures.checksum()},
              {"closures3", Ceiling.Chained.checksum()}
            ]

          _ ->
            []
        end

      variants =
        [{"closures", fn a -> call.([a]) end}] ++
          built ++
          [
            {"pdict", &apply(Ceiling.Pdict, atom, [&1])},
            {"reg", &apply(Ceiling.Reg, atom, [&1])},
            {"free", &apply(Ceiling.Free, atom, [&1])}
          ] ++ if(name == "fib", do: [{"reg_arg", &Ceiling.Reg.fib_arg/1}], else: [])

      {_, expected} = turn(elem(hd(variants), 1), args).()

      for {variant, fun} <- variants do
        Task.async(fn ->
          run = turn(fun, args)
          {fuel, result} = run.()
          if result != expected, do: raise("#{name} #{variant}: wrong result")
          us = time(run)
          IO.puts(Enum.join([name, variant, fuel, Float.round(us * 1000 / passes, 1)], "\t"))
        end)
        |> Task.await(:infinity)
      end
    end
  end
end

Ceiling.run()
