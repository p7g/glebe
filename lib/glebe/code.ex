defmodule Glebe.Code do
  @moduledoc """
  Holds compiled modules and calls their functions.

  A compiled module is stored under its version hash in `:persistent_term`,
  so any process can call it without copying it. Function values name
  their code by hash and index, `{:fn, hash, index, captures}`, so they
  stay valid in any process that has the module loaded.
  """

  import Glebe.Error, only: [raise_error: 2]
  alias Glebe.{Heap, Ops, Turn}

  defmodule Entry do
    @moduledoc """
    One compiled function, constant, field initializer, helper, handler,
    migration or lambda.

      * `:name` - its name, for messages.
      * `:arity` - the number of parameters.
      * `:frame_size` - the number of local slots a call needs.
      * `:params` - the local ids of the parameters.
      * `:captures` - for a lambda, the local ids its captured boxes go in.
      * `:boxed` - the local ids that hold a box rather than a value.
      * `:metered?` - false when the code charges no fuel (see
        `Glebe.Compile.run/2`).
      * `:body` - the compiled body, a function from a frame to a result
        (see `Glebe.Compile`).
    """
    defstruct [
      :name,
      :arity,
      :frame_size,
      :body,
      params: [],
      captures: [],
      boxed: MapSet.new(),
      metered?: true
    ]
  end

  defmodule Module do
    @moduledoc """
    A compiled module.

      * `:path` and `:hash` - its path and version hash.
      * `:entries` - a tuple of `Glebe.Code.Entry`, indexed by the numbers
        below and in function values.
      * `:constants` and `:functions` - maps from name to entry index.
      * `:actors` - a map from name to its definition: `:index`, its
        position among the module's actors; `:fields`, entry indexes in
        field order; and `:helpers`, `:handlers` and `:migrations`, maps
        from name (or schema version) to entry index.
    """
    defstruct [:path, :hash, entries: {}, constants: %{}, functions: %{}, actors: %{}]
  end

  @doc "Stores `module` so code in any process can call it."
  def register(%Module{hash: hash} = module) do
    key = {__MODULE__, hash}
    if :persistent_term.get(key, nil) == nil, do: :persistent_term.put(key, module)
    :ok
  end

  @doc "Returns the registered module with version `hash`."
  def fetch(hash), do: :persistent_term.get({__MODULE__, hash})

  @doc "Calls entry `index` of the module `hash` with `args`."
  def call(hash, index, args), do: invoke(elem(fetch(hash).entries, index), args, {})

  @doc """
  Calls the function value `f` with `args`. Raises `type` when `f` isn't a
  function or takes a different number of arguments.
  """
  def apply_value({:fn, hash, index, captures}, args) do
    entry = elem(fetch(hash).entries, index)

    if length(args) != entry.arity do
      raise_error(:type, "the function takes #{entry.arity} arguments, not #{length(args)}")
    end

    invoke(entry, args, captures)
  end

  def apply_value({:builtin, module, name}, args) do
    arities =
      if module, do: Glebe.Builtins.function(module, name), else: Glebe.Builtins.function(name)

    if length(args) not in arities do
      expected = Enum.map_join(arities, " or ", &Integer.to_string/1)
      raise_error(:type, "the function takes #{expected} arguments, not #{length(args)}")
    end

    Glebe.Builtins.Impl.call(module, name, args)
  end

  def apply_value(value, _args),
    do: raise_error(:type, "#{Ops.describe(value, Turn.heap())} can't be called")

  @doc """
  Runs `entry` with `args` and a lambda's `captures`, and returns its
  result, or nil when its body ends without `return`.
  """
  def invoke(%Entry{} = entry, args, captures) do
    if entry.metered?, do: Turn.charge(1)
    frame = :erlang.make_tuple(entry.frame_size, nil)

    frame =
      entry.captures
      |> Enum.zip(Tuple.to_list(captures))
      |> Enum.reduce(frame, fn {id, box}, frame -> put_elem(frame, id, box) end)

    frame =
      entry.params
      |> Enum.zip(args)
      |> Enum.reduce(frame, fn {id, value}, frame ->
        if MapSet.member?(entry.boxed, id),
          do: put_elem(frame, id, Turn.alloc(&Heap.new_box(&1, value))),
          else: put_elem(frame, id, value)
      end)

    case entry.body.(frame) do
      {:return, value} -> value
      _ -> nil
    end
  end
end
