defmodule Experiments.Style.Measure do
  @moduledoc """
  Counts what a Glebe program's structure looks like, from its syntax
  tree.
  """

  alias Glebe.Syntax

  # Messages the rooms task defines for people's clients. `:topic` is
  # often a handler of the program's own too, so one of these counts only
  # in a `call`.
  @client_messages ["message", "topic", "closed"]

  @doc """
  Measures `sources`, a map from module path to source text that parses.

  Returns a map with:

    * `:modules`, `:actors` - how many there are.
    * `:functions_outside` - functions directly in a module.
    * `:helpers`, `:handlers` - functions and handlers inside actors.
    * `:share_outside` - the part of the program's functions, handlers
      and helpers that is outside actors, by syntax tree nodes, from 0
      to 1.
    * `:record_functions_outside`, `:record_functions_inside` - functions
      that read or set a constant string key of one of their parameters.
    * `:record_modules` - modules without an actor that hold at least two
      of those.
    * `:map_get_own` - `Map.get` with a constant key that the program
      itself sets, outside migrations.
    * `:late_keys` - keys set with `x["key"] = ...` that no map literal
      in the program holds.
    * `:raw` - messages to the program's own actors written anywhere but
      in a function directly in the module that defines the actor.
    * `:wrapped` - those written in such a function.
    * `:wrapper_calls` - calls of those functions from other modules.
  """
  def run(sources) do
    modules =
      Map.new(sources, fn {path, source} ->
        {:ok, body} = Syntax.parse(source)
        {path, body}
      end)

    outside = for {path, body} <- modules, {:fn_def, _, _, _, _} = f <- body, do: {path, f}
    actors = for {path, body} <- modules, {:actor, _, name, m} <- body, do: {path, name, m}
    helpers = for {_, _, m} <- actors, f <- m.functions, do: f
    handlers = for {_, _, m} <- actors, h <- m.handlers, do: h

    defines =
      for {path, _, m} <- actors, {:on, _, name, _, _} <- m.handlers, into: MapSet.new() do
        {path, name}
      end

    own = MapSet.new(defines, &elem(&1, 1))
    {literal, assigned} = keys(modules)
    record_outside = Enum.filter(outside, fn {_, f} -> reads_record?(f) end)

    wrappers =
      for {path, {:fn_def, _, name, _, body}} <- outside,
          Enum.any?(messages(body, own), &({path, &1} in defines)),
          into: MapSet.new(),
          do: {module_name(path), name}

    wrapped =
      for {path, f} <- outside, name <- messages(f, own), {path, name} in defines, do: name

    all = Enum.flat_map(modules, fn {_, body} -> messages(body, own) end)

    %{
      modules: map_size(modules),
      actors: length(actors),
      functions_outside: length(outside),
      helpers: length(helpers),
      handlers: length(handlers),
      share_outside: share(Enum.map(outside, &elem(&1, 1)), helpers ++ handlers),
      record_functions_outside: length(record_outside),
      record_functions_inside: Enum.count(helpers ++ handlers, &reads_record?/1),
      record_modules:
        Enum.count(modules, fn {path, body} ->
          not Enum.any?(body, &match?({:actor, _, _, _}, &1)) and
            Enum.count(record_outside, &(elem(&1, 0) == path)) >= 2
        end),
      map_get_own:
        modules
        |> without_migrations()
        |> collect(fn
          {:call, _, {:qualified, _, "Map", "get"}, [_, {:lit, _, key} | _]}
          when is_binary(key) ->
            [key]

          _ ->
            []
        end)
        |> Enum.count(&(&1 in literal or &1 in assigned)),
      late_keys: assigned |> MapSet.difference(literal) |> Enum.sort(),
      raw: length(all) - length(wrapped),
      wrapped: length(wrapped),
      wrapper_calls:
        length(
          collect(modules, fn
            {:call, _, {:qualified, _, m, f}, _} -> if {m, f} in wrappers, do: [f], else: []
            _ -> []
          end)
        )
    }
  end

  defp share(outside, inside) do
    size = &length(collect(&1, fn _ -> [1] end))
    Float.round(size.(outside) / max(size.(outside) + size.(inside), 1), 2)
  end

  # Returns the names of the program's own handlers that messages in `tree`
  # name, except messages an actor sends itself. A message counts when it
  # is written as an argument of `call`, `send` or a helper that passes it
  # on, such as `ask(room, (:post, text))`.
  defp messages(tree, own) do
    collect(tree, fn
      {:call, _, {:var, _, how}, [target | _] = args} ->
        client? = how != "call"

        for {:tuple, _, [{:sym, _, name} | _]} <- Enum.take(args, 2),
            name in own,
            not match?({:this, _}, target),
            not backend?(target),
            not (client? and name in @client_messages),
            do: name

      _ ->
        []
    end)
  end

  # The credits task's `backend` is a program of the host, whose messages
  # can share a name with a handler of the program.
  defp backend?({kind, _, "backend"}) when kind in [:var, :field], do: true
  defp backend?(_target), do: false

  defp reads_record?({kind, _, _, params, body}) when kind in [:fn_def, :on] do
    collect(body, fn
      {:index, _, {:var, _, name}, {:lit, _, key}} when is_binary(key) -> [name]
      {:call, _, {:qualified, _, "Map", "get"}, [{:var, _, name}, {:lit, _, _} | _]} -> [name]
      _ -> []
    end)
    |> Enum.any?(&(&1 in params))
  end

  # Returns the constant string keys of the map literals, without those
  # in errors that are raised, and the keys set by assignment.
  defp keys(modules) do
    modules = without_migrations(modules)

    raised =
      collect(modules, fn
        {:raise, _, {:map, pos, _}} -> [pos]
        _ -> []
      end)

    literal =
      collect(modules, fn
        {:map, pos, pairs} ->
          if pos in raised, do: [], else: for({{:lit, _, k}, _} when is_binary(k) <- pairs, do: k)

        _ ->
          []
      end)

    assigned =
      collect(modules, fn
        {:assign, _, _, {:index, _, _, {:lit, _, key}}, _} when is_binary(key) -> [key]
        _ -> []
      end)

    {MapSet.new(literal), MapSet.new(assigned)}
  end

  defp without_migrations(modules) do
    Map.new(modules, fn {path, body} ->
      {path,
       Enum.map(body, fn
         {:actor, pos, name, m} -> {:actor, pos, name, %{m | migrations: []}}
         other -> other
       end)}
    end)
  end

  defp module_name(path) do
    path |> String.split("/") |> List.last() |> Macro.camelize() |> upcase_first()
  end

  defp upcase_first(<<c::utf8, rest::binary>>), do: String.upcase(<<c::utf8>>) <> rest

  # Returns the concatenation of `f(node)` for every node of `tree`.
  defp collect(tree, f) do
    below =
      cond do
        is_list(tree) -> Enum.flat_map(tree, &collect(&1, f))
        is_tuple(tree) -> tree |> Tuple.to_list() |> collect(f)
        is_map(tree) and not is_struct(tree) -> tree |> Map.values() |> collect(f)
        true -> []
      end

    if is_tuple(tree), do: f.(tree) ++ below, else: below
  end
end
