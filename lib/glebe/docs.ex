defmodule Glebe.Docs do
  @moduledoc """
  Gathers the docs of everything guest code can use without loading it,
  by module path, for the built-in `docs`.

  Three kinds of code have docs at a path:

    * the built-in functions (`Glebe.Builtins`): `glebe` for the global
      functions and `glebe/bytes` for the module `Bytes`, and so on;
    * the standard library's Glebe modules (`Glebe.Library`), such as
      `glebe/http`, from their `///` doc comments;
    * native actors, each at the path its `use Glebe.Native` declares,
      such as `glebe/http` for `Glebe.HTTP`.

  A path may hold more than one kind, and its docs hold them all. Docs
  go by kind of code, not by running actor, so a path is documented
  whether or not anything running holds such an actor.

  Glebe's own native actors are listed here. A host adds its own with
  the `:native_actors` setting of the `:glebe` application, a list of
  modules that `use Glebe.Native`:

      config :glebe, native_actors: [MyApp.Mailer]

  No Glebe module can take a documented path: `Glebe.Check` refuses a
  source at one, so a path names the same code for every reader.
  """

  alias Glebe.{Builtins, Declaration, Library, Native, Syntax}

  @natives [
    Glebe.Clock,
    Glebe.CodeLoader,
    Glebe.Files,
    Glebe.HTTP,
    Glebe.Listener,
    Glebe.Random,
    Glebe.Registry,
    Glebe.Runtimes,
    Glebe.Runtimes.Child,
    Glebe.Sandbox,
    Glebe.Secrets,
    Glebe.Socket,
    Glebe.Socket.Connection,
    Glebe.Store
  ]

  # Width of the comment lines docs wraps.
  @width 68

  @doc """
  Returns the native actor modules whose declarations are documented:
  Glebe's own, then those of the `:native_actors` setting.
  """
  def natives, do: @natives ++ Application.get_env(:glebe, :native_actors, [])

  @doc """
  Returns every documented path, sorted.
  """
  def paths, do: known().paths

  @doc """
  Returns an error for each of `paths` that is documented, and so can't
  be a Glebe module's path, as `Glebe.Check` reports errors: a map with
  `:module`, `:line`, `:column` and `:message`.
  """
  def taken(paths) do
    documented = known().entries

    for path <- paths, Map.has_key?(documented, path) do
      message =
        if Map.has_key?(Library.sources(), path),
          do: ~s(the path "#{path}" is the standard library's module, so no other module can take it),
          else: ~s(the path "#{path}" is declared by native code, so no module can take it)

      %{module: path, line: 1, column: 1, message: message}
    end
  end

  @doc """
  Returns the docs at `path` as text, or nil when `path` is documented
  by nothing. `""` returns the list of documented paths, a line for
  each with what lives there.

  The text starts with a line naming the path. Then come, as each is
  present: the standard library module's leading comment and each of
  its functions, a signature with no body after its `///` doc comment;
  each native actor declared at the path, as an `actor` with an `on`
  line per handler; and the built-in functions. A library module's
  actors appear with their handlers, but without their helpers or the
  handlers whose names start with an underscore.
  """
  def docs(path) when is_binary(path) do
    rendered = cached(:rendered, fn -> render(known()) end)
    if path == "", do: rendered.index, else: Map.get(rendered.docs, path)
  end

  # Returns `%{entries: %{path => {library, actors}}, paths: sorted}`:
  # what lives at each documented path, with `library` the library
  # module's source or nil and `actors` the declarations there. Every
  # load reads it to refuse the documented paths, so it parses nothing.
  defp known, do: cached(:known, &entries/0)

  # Returns what `build` returns, built once for each list of native
  # actors and kept in a persistent term, since it changes only when
  # the code or the `:native_actors` setting does.
  defp cached(key, build) do
    natives = natives()

    case :persistent_term.get({__MODULE__, key}, nil) do
      {^natives, value} ->
        value

      _ ->
        value = build.()
        :persistent_term.put({__MODULE__, key}, {natives, value})
        value
    end
  end

  defp entries do
    declarations =
      natives()
      |> Enum.map(&Native.declaration/1)
      |> Enum.reject(&is_nil/1)

    by_path = Enum.group_by(declarations, & &1.path)

    paths =
      Enum.sort(
        Enum.uniq(
          Builtins.paths() ++ Map.keys(Library.sources()) ++ Enum.map(declarations, & &1.path)
        )
      )

    entries =
      Map.new(paths, fn path ->
        {path, {Library.sources()[path], Map.get(by_path, path, [])}}
      end)

    %{entries: entries, paths: paths}
  end

  # Returns `%{docs: %{path => text}, index: text}`.
  defp render(%{entries: entries, paths: paths}) do
    docs =
      Map.new(entries, fn {path, {library, actors}} ->
        parts =
          [
            library && library(library),
            actors != [] && Enum.map_join(actors, "\n", &actor(&1, library != nil)),
            Builtins.docs(path)
          ]
          |> Enum.filter(&is_binary/1)

        heading = "// docs(#{inspect(path)}): #{kinds(path, library, actors)}.\n"
        {path, Enum.join([heading | parts], "\n")}
      end)

    index =
      Declaration.comment(
        "//",
        Declaration.wrap(
          "Every path docs(path) documents, each with what lives there and the first " <>
            "sentence of its doc. A library module needs an `import` of its path; a native " <>
            "actor is reached only through a reference a host or another actor passes on.",
          @width
        )
      ) <>
        "\n" <>
        Enum.map_join(paths, fn path ->
          {library, actors} = entries[path]
          "#{path} - #{kinds(path, library, actors)}. #{summary(path, library, actors)}\n"
        end)

    %{docs: docs, index: index}
  end

  # Returns what lives at `path`, such as "the library module and the
  # native actor HTTP".
  defp kinds(path, library, actors) do
    names = Enum.map(actors, & &1.name)

    [
      library && "the library module",
      names != [] && "the native #{plural(names, "actor")} #{join(names)}",
      builtins(path)
    ]
    |> Enum.filter(&is_binary/1)
    |> join()
  end

  defp builtins(path) do
    case Builtins.at(path) do
      {:ok, nil} -> "the built-in global functions"
      {:ok, module} -> "the built-in module #{module}"
      :error -> nil
    end
  end

  defp plural([_], word), do: word
  defp plural(_, word), do: word <> "s"

  defp join([one]), do: one
  defp join(list), do: Enum.join(Enum.drop(list, -1), ", ") <> " and " <> List.last(list)

  # Returns the first sentence of the first doc at the path.
  defp summary(path, library, actors) do
    doc =
      case {actors, library, Builtins.at(path)} do
        {[actor | _], _, _} -> actor.doc
        {[], library, _} when is_binary(library) -> leading_comment(library) || ""
        {[], nil, {:ok, nil}} -> "Functions such as `spawn`, `call` and `string`."
        {[], nil, {:ok, module}} -> elem(Builtins.declarations(module), 1)
      end

    first_sentence(doc)
  end

  defp first_sentence(text) do
    text = text |> String.replace("\n", " ") |> String.trim()

    case Regex.run(~r/\A.*?[.!?](?=\s|\z)/, text) do
      [sentence] -> sentence
      nil -> text
    end
  end

  # Returns a native actor's declaration as an `actor` with an `on` line
  # per handler, behind its doc as comments. `wrapped?` is whether a
  # library module at the same path wraps its messages.
  defp actor(d, wrapped?) do
    handlers =
      for {name, params, _arities, doc} <- d.handlers, not String.starts_with?(name, "_") do
        indent(Declaration.comment("///", doc) <> "on #{name}(#{Enum.join(params, ", ")})\n")
      end
      |> Enum.join("\n")

    optional? = Enum.any?(d.handlers, fn {_, _, arities, _} -> length(arities) > 1 end)

    # Point readers of a wrapped actor at the library functions, which
    # check their argument counts at load; a raw message is checked only
    # when it arrives.
    reach =
      if wrapped?,
        do:
          "Code that holds a reference to one calls the library functions above, " <>
            "which send it the messages below.",
        else:
          "Code that holds a reference to one sends it a message per `on` below " <>
            "with `call` or `send`, such as `call(ref, #{example(d)})`."

    header =
      "The native actor #{d.name}. " <> reach <>
        if(optional?, do: " A parameter that ends in `?` may be left out.", else: "")

    Declaration.comment("//", Declaration.wrap(header, @width) <> "\n\n" <> d.doc) <>
      "actor #{d.name} {\n" <> handlers <> "}\n"
  end

  defp example(%{handlers: [first | _]}), do: Native.message(first)
  defp example(_), do: "(:name,)"

  defp indent(text) do
    text
    |> String.split("\n")
    |> Enum.map_join("\n", fn
      "" -> ""
      line -> "  " <> line
    end)
  end

  # Returns a library module's docs: its leading comment, then each
  # function and actor with its doc comment and no body.
  defp library(source) do
    {:ok, body, docs} = Syntax.parse_documented(source)

    declared =
      Enum.flat_map(body, fn
        {:fn_def, _pos, name, params, _body} ->
          [doc(docs[{:fn, name}]) <> "fn #{name}(#{Enum.join(params, ", ")})\n"]

        {:actor, _pos, name, members} ->
          handlers =
            for {:on, _pos, handler, params, _body} <- members.handlers,
                not String.starts_with?(handler, "_") do
              indent(
                doc(docs[{:handler, name, handler}]) <>
                  "on #{handler}(#{Enum.join(params, ", ")})\n"
              )
            end

          [doc(docs[{:actor, name}]) <> "actor #{name} {\n" <> Enum.join(handlers, "\n") <> "}\n"]

        _ ->
          []
      end)

    leading =
      case leading_comment(source) do
        nil -> []
        text -> [Declaration.comment("//", text)]
      end

    Enum.join(leading ++ declared, "\n")
  end

  defp doc(nil), do: ""
  defp doc(text), do: Declaration.comment("///", text)

  # Returns the text of the `//` comment lines that start `source`, or
  # nil when it starts with none.
  defp leading_comment(source) do
    lines =
      source
      |> String.split("\n")
      |> Enum.take_while(&(String.starts_with?(&1, "//") and not String.starts_with?(&1, "///")))

    if lines == [] do
      nil
    else
      Enum.map_join(lines, "\n", fn line ->
        line |> String.replace_prefix("//", "") |> String.replace_prefix(" ", "")
      end)
    end
  end
end
