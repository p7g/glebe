defmodule Glebe.Native do
  @moduledoc """
  Actors written in Elixir.

  A native actor is a process that guest code reaches through an
  ordinary reference. Guest code can't tell it from a guest actor: it
  receives tuples, `call` returns its reply, `send` reports its errors
  through the sender's `on_error`, and `revocable` works on references to
  it. Storage, clocks, network access and anything else that touches the
  world reach guest code this way.

      defmodule MyApp.Mailer do
        @behaviour Glebe.Native

        def init(opts), do: {:ok, %{smtp: opts[:smtp]}}

        def handle_message({:send, to, subject, body}, _from, state) do
          case deliver(state.smtp, to, subject, body) do
            :ok -> {:reply, nil, state}
            {:error, reason} -> {:error, %{"kind" => "mail_failed", "message" => reason}, state}
          end
        end
      end

      {:ok, mailer} = Glebe.Native.start(rt, MyApp.Mailer, smtp: smtp_config)

  A native actor that guest code reaches declares itself with
  `use Glebe.Native` (see `__using__/1`): a module path, a doc, and each
  handler as a signature with its doc. `describe(ref)` and `docs(path)`
  return what it declares, and `Glebe.Docs` lists the declared paths,
  which no Glebe module can take.

  A native actor handles one message at a time, like a guest actor. Its
  state is ordinary Elixir state, with no fuel, memory limit or turn
  rollback: its code is the host's, which the runtime trusts. It lives
  until its runtime stops, the host stops it with `stop/1`, or its
  `handle_info/2` returns `{:stop, state}`.

  Messages arrive as Elixir terms, converted as `Glebe.Value` converts
  them, so a symbol arrives as an atom when that atom exists. Replies go
  back through the same conversion. A reply with no Glebe equivalent
  reaches the caller as a `bad_value` error.

  An error is a map with string keys `"kind"` and `"message"`, as guest
  errors are, plus any other fields. An Elixir exception in a callback,
  or a return value the behaviour doesn't allow, reaches the caller as an
  error of kind `native_crash` and goes to the runtime's `on_error` with
  reason `:native_crash`. The actor then goes on with the state it had
  before the message, as a guest actor does after a failed turn. Calls
  waiting for a later reply stay valid. Effects outside the state, such
  as writes to a file or an ETS table, aren't undone.

  The runtime sees no wait edges inside a native actor, so deadlock
  detection stops there. A native actor that calls back into a guest
  actor can complete a cycle the runtime won't detect; the caller's
  deadline is the only protection.
  """

  alias Glebe.{Actor, Heap, Ref, Value}

  # Process dictionary key: the gates that references made by
  # `facet_ref/1` keep, while a message is handled.
  @inherited :glebe_inherited_gates

  @typedoc "Where a message came from, for `reply/2` and `reply_error/2`."
  @opaque from ::
            {:call, reference(), pos_integer(), term()}
            | {:send, pid(), term(), term(), map(), term()}

  @typedoc "An error: a map with string keys `\"kind\"` and `\"message\"`."
  @type error :: %{required(String.t()) => term()}

  @doc """
  Returns the actor's first state, from the options `start/3` took. An
  `{:error, error}` makes `start/3` return it.
  """
  @callback init(opts :: keyword()) :: {:ok, state :: term()} | {:error, error()}

  @doc """
  Handles `message`, a tuple whose first element names the message.

  Returns `{:reply, value, state}` to answer, `{:error, error, state}` to
  fail the call or send, or `{:noreply, state}` to answer later with
  `reply/2` or `reply_error/2`. A message that came by `send` takes no
  reply, and an error for it goes to the sender's `on_error`.
  """
  @callback handle_message(message :: tuple(), from(), state :: term()) ::
              {:reply, term(), term()} | {:noreply, term()} | {:error, error(), term()}

  @doc """
  Handles any other Elixir message the process receives, such as a
  timer's. Returns `{:noreply, state}`, or `{:stop, state}` to end the
  actor as `stop/1` does. Without it, such messages are dropped.

  When a message the actor sent with `Glebe.Actor.send_message/3`, with
  `from: self()` and an `:on_error`, fails in its receiver, this gets
  `{:glebe_failed, on_error, error}`.
  """
  @callback handle_info(message :: term(), state :: term()) ::
              {:noreply, term()} | {:stop, term()}

  @doc """
  Returns the actor's declaration, which `use Glebe.Native` defines from
  its options. Without it, `docs` documents nothing for the actor.
  """
  @callback declaration() :: declaration()

  @doc """
  Returns what `describe` returns for this actor, as `Glebe.Describe`
  lays it out. `use Glebe.Native` defines it from the declaration. A
  module without a declaration may define it by hand; without either,
  `describe` gives the module's last name and no handlers. It runs in
  the process that calls `describe`, not in the actor's.
  """
  @callback describe() :: map()

  @doc """
  Returns the part of `state` that holds guest values: messages, replies
  or `from` values kept for later, and `Glebe.Value.Opaque` values. A
  collection pass keeps the code that any function or definition in it
  names (see `Glebe.Collector`). Without it, the pass walks the whole
  state. Return nil from a state that never holds a function, such as a
  store's, to skip the walk.

  Keep guest values in the state, never only in a timer's message, an
  ETS table or another process, where no pass can find them.
  """
  @callback references(state :: term()) :: term()

  @optional_callbacks handle_info: 2, declaration: 0, describe: 0, references: 1

  @typedoc """
  What a native actor declares about itself for guest code: the module
  path it is documented at, its name, its doc, and each handler as
  `{name, params, arities, doc}`, as `Glebe.Declaration.parse/1` returns
  it, in the order declared.
  """
  @type declaration :: %{
          path: String.t(),
          name: String.t(),
          doc: String.t(),
          handlers: [{String.t(), [String.t()], [non_neg_integer()], String.t()}]
        }

  @doc """
  Makes the calling module a native actor that declares its interface.
  Sets `@behaviour Glebe.Native`, defines `declaration/0` from the
  options and `describe/0` from the declaration, and appends the doc and the handlers to the module's
  `@moduledoc`, so the Elixir docs and the guest's docs come from one
  declaration. The `@moduledoc` itself says what the host needs: how to
  start the actor and its options.

      use Glebe.Native,
        path: "glebe/clock",
        doc: "Tells the time and sends messages later.",
        handlers: [
          {"now()", "Returns the seconds since the Unix epoch, as a float."},
          {"after(seconds, target, msg, on_error)", "Sends `msg` to `target` ..."}
        ]

  Options:

    * `:path` - the module path the actor is documented at, such as
      `"glebe/clock"`: segments of lowercase letters, digits and
      underscores, separated by `/`. Several actors may share a path,
      and a standard library module may sit at it too. No Glebe module
      can take it. Required.
    * `:doc` - what the actor is for and what its handlers share, or,
      when a library module at the same path wraps its handlers, what
      the actor is and that guest code reaches it through that module.
      Required.
    * `:handlers` - each message the actor takes, as `{signature, doc}`,
      where the signature is the handler's name and parameters, such as
      `"keys(prefix?)"` (see `Glebe.Declaration`). A doc starts with a
      verb and says what the handler returns and raises. When a library
      module at the same path wraps the handler, its doc is one line
      that names the function, such as "Returns the time; see
      `Clock.now`.", and the function's `///` doc holds the rest.
      Required.
    * `:name` - the name `describe` gives the actor. The module's last
      name by default.

  A host whose own native actors guest code should find by path lists
  them in the `:native_actors` setting of the `:glebe` application (see
  `Glebe.Docs`).
  """
  defmacro __using__(opts) do
    quote do
      @behaviour Glebe.Native
      @glebe_declaration Glebe.Native.declare(__MODULE__, unquote(opts))
      @before_compile Glebe.Native

      @impl Glebe.Native
      def declaration, do: @glebe_declaration

      @impl Glebe.Native
      def describe, do: Glebe.Native.description(__MODULE__)
    end
  end

  @doc false
  defmacro __before_compile__(env) do
    declaration = Module.get_attribute(env.module, :glebe_declaration)

    case Module.get_attribute(env.module, :moduledoc) do
      {line, text} when is_binary(text) ->
        Module.put_attribute(env.module, :moduledoc, {line, text <> moduledoc(declaration)})

      _ ->
        :ok
    end

    nil
  end

  @doc false
  # Returns the declaration `use Glebe.Native` makes for `module` from
  # `opts`. Raises `ArgumentError` at compile time for a missing or
  # malformed option.
  def declare(module, opts) do
    path = Keyword.get(opts, :path)
    doc = Keyword.get(opts, :doc)

    unless is_binary(path) and Regex.match?(~r{\A[a-z][a-z0-9_]*(/[a-z][a-z0-9_]*)*\z}, path),
      do: raise(ArgumentError, "#{inspect(module)}: :path must be a module path, not #{inspect(path)}")

    unless is_binary(doc) and String.trim(doc) != "",
      do: raise(ArgumentError, "#{inspect(module)}: :doc must be a string that isn't empty")

    %{
      path: path,
      name: Keyword.get_lazy(opts, :name, fn -> module |> Module.split() |> List.last() end),
      doc: String.trim_trailing(doc),
      handlers: Glebe.Declaration.parse_all(Keyword.fetch!(opts, :handlers))
    }
  end

  # Returns the moduledoc section that lists the handlers of `declaration`.
  defp moduledoc(declaration) do
    handlers =
      for {name, _params, _arities, doc} = handler <- declaration.handlers,
          not String.starts_with?(name, "_") do
        "  * `#{message(handler)}` - " <> String.replace(doc, "\n", "\n    ")
      end
      |> Enum.join("\n")

    """

    ## Messages

    Guest code reads what follows with `docs("#{declaration.path}")`.

    #{declaration.doc}

    #{declaration.name} takes:

    #{handlers}
    """
  end

  @doc false
  # Returns the message a handler takes, as Glebe writes it, such as
  # `(:keys, prefix?)` or `(:now,)`.
  def message({name, [], _arities, _doc}), do: "(:#{name},)"
  def message({name, params, _arities, _doc}), do: "(:#{name}, #{Enum.join(params, ", ")})"

  @doc false
  # Returns `module`'s declaration, or nil when it declares none.
  def declaration(module) do
    Code.ensure_loaded(module)
    if function_exported?(module, :declaration, 0), do: module.declaration()
  end

  @doc false
  # Returns `module`'s description, as `Glebe.Describe` lays it out:
  # from its declaration, or else from a `describe/0` written by hand,
  # with defaults for what that leaves out.
  def description(module) do
    case declaration(module) do
      nil ->
        own = if function_exported?(module, :describe, 0), do: module.describe(), else: %{}

        %{
          "name" => Map.get(own, "name", module |> Module.split() |> List.last()),
          "module" => Map.get(own, "module"),
          "doc" => Map.get(own, "doc"),
          "handlers" =>
            for(
              handler <- Map.get(own, "handlers", []),
              not String.starts_with?(handler["name"], "_"),
              do: Map.merge(%{"params" => [], "doc" => nil}, handler)
            )
        }

      d ->
        %{
          "name" => d.name,
          "module" => d.path,
          "doc" => d.doc,
          "handlers" =>
            for(
              {name, params, _arities, doc} <- d.handlers,
              not String.starts_with?(name, "_"),
              do: %{"name" => name, "params" => params, "doc" => doc}
            )
        }
    end
  end

  @doc """
  Starts a native actor running `module` in the runtime `rt`, which owns
  it, and calls `module.init(opts)` in its process.

  Returns `{:ok, ref}` with a `Glebe.Ref` to the actor, or
  `{:error, error}` with the error `init/1` returned, or a
  `native_crash` error when it raised.
  """
  def start(rt, module, opts \\ []) do
    config = Glebe.Runtime.native_config(rt)
    :proc_lib.start(__MODULE__, :init, [module, opts, config, self()])
  end

  @doc """
  Ends the native actor `ref` and returns once it has ended. Calls and
  sends still waiting in its queue are answered as for an actor that has
  ended.
  """
  def stop(%Ref{pid: pid}), do: Actor.stop(pid)

  @doc """
  Answers the call `from` with `value`, for a `handle_message/3` that
  returned `{:noreply, state}`. Any process may call it, once per call.
  Does nothing for a message that came by `send`. Returns `:ok`.

  A positive `fuel` charges the calling turn that many units once the
  reply arrives, as a built-in charges for work that grows with its
  input. The turn ends with `fuel` if that passes its budget, though the
  work is done. A message that came by `send` has no turn waiting, so
  nothing is charged for it.
  """
  def reply(from, value, fuel \\ 0)

  def reply({:call, reply_to, max, _facet}, value, fuel) do
    result =
      case pack_reply(value, max) do
        {:ok, packed} when fuel > 0 -> {:ok, packed, fuel}
        result -> result
      end

    send(reply_to, {:glebe_reply, reply_to, result})
    :ok
  end

  def reply({:send, _sender, _on_error, _msg, _context, _facet}, _value, _fuel), do: :ok

  @doc """
  Returns true when `from` is a `call`, whose caller waits for the reply,
  and false for a `send`.
  """
  def call?({:call, _reply_to, _max, _facet}), do: true
  def call?({:send, _sender, _on_error, _msg, _context, _facet}), do: false

  @doc """
  Fails the call or send `from` with `error`, as if `handle_message/3`
  had returned it. Returns `:ok`.
  """
  def reply_error({:call, reply_to, max, _facet}, error) do
    send(reply_to, {:glebe_reply, reply_to, {:error, pack_error(error, max)}})
    :ok
  end

  def reply_error({:send, sender, on_error, msg, context, _facet}, error) do
    Actor.bounce(sender, on_error, pack_error(error, context.max), msg, context)
  end

  @doc """
  Returns a `Glebe.Ref` to the running native actor that carries
  `facet`, any Elixir term. Messages through it, and through references
  made from it with `revocable`, give `facet(from)` that term. Call it
  only in the native actor's own process, such as in
  `handle_message/3`.

  A facet lets one actor hand out references with different authority,
  as the store's `(:scope, prefix)` does. Guest code can't make or
  change one: it can only pass on the references it was given.

  Called while handling a message, the reference keeps the revocation
  tokens and the narrowing (see the built-in `narrow`) of the reference
  the message came through: revoking that one revokes this one too, and
  this one reaches no handler that one couldn't.
  """
  def facet_ref(facet),
    do: %Ref{pid: self(), gates: [{:facet, facet} | Process.get(@inherited, [])]}

  @doc """
  Returns the facet of the reference a message came through, or nil for
  a reference with none.
  """
  def facet({:call, _reply_to, _max, facet}), do: facet
  def facet({:send, _sender, _on_error, _msg, _context, facet}), do: facet

  # ---------------------------------------------------------------------
  # Process

  @doc false
  def init(module, opts, config, parent) do
    context = %{
      name: inspect(module),
      version: nil,
      errors: config.errors,
      max: config.message,
      pid: self()
    }

    Process.monitor(config.runtime)
    Actor.start_revocations()
    Glebe.Describe.record(self(), {:native, module})
    Glebe.Census.watch(self(), [])

    case run_init(module, opts) do
      {:ok, state} ->
        :proc_lib.init_ack(parent, {:ok, %Ref{pid: self(), gates: []}})

        loop(%{
          module: module,
          context: context,
          state: state,
          runtime: config.runtime
        })

      {:error, error} ->
        :proc_lib.init_ack(parent, {:error, error})
    end
  end

  # Returns `{:ok, state}` or `{:error, error}` from `module.init(opts)`.
  defp run_init(module, opts) do
    case module.init(opts) do
      {:ok, state} -> {:ok, state}
      {:error, error} -> {:error, error}
      other -> {:error, crash("init returned #{inspect(other)}")}
    end
  rescue
    exception -> {:error, crash(Exception.message(exception))}
  catch
    kind, reason -> {:error, crash(Exception.format(kind, reason))}
  end

  defp loop(s) do
    receive do
      {:glebe_call, reply_to, msg, _deadline, gates} ->
        from = {:call, reply_to, s.context.max, gate_facet(gates)}
        s |> message(msg, gates, from) |> loop()

      {:glebe_send, sender, msg, on_error, gates} ->
        from = {:send, sender, on_error, msg, s.context, gate_facet(gates)}
        s |> message(msg, gates, from) |> loop()

      {:glebe_host_stop} ->
        finish(s)

      {:DOWN, _ref, :process, pid, _reason} when pid == s.runtime ->
        finish(s)

      # Deadlock probes stop here.
      {:glebe_probe, _, _, _, _} ->
        loop(s)

      # A message the actor sent with itself as `:from` failed. Only an
      # actor that asked for the error back gets this.
      {:glebe_failed, on_error, error} ->
        failed = {:glebe_failed, Value.packed_to_elixir(on_error), Value.packed_to_elixir(error)}

        case info(s, failed) do
          {:stop, s} -> finish(s)
          s -> loop(s)
        end

      {:glebe_host_info, reply_to, _key} ->
        send(reply_to, {:glebe_reply, reply_to, nil})
        loop(s)

      {:glebe_code_report, pass} ->
        Glebe.Collector.answer(pass, Glebe.Collector.hashes(held(s), MapSet.new()))
        loop(s)

      other ->
        case info(s, other) do
          {:stop, s} -> finish(s)
          s -> loop(s)
        end
    end
  end

  # Returns the part of the state that holds guest values. Walk the whole
  # state when `references/1` fails, since keeping too much is safe.
  defp held(s) do
    if function_exported?(s.module, :references, 1),
      do: s.module.references(s.state),
      else: s.state
  rescue
    _ -> s.state
  catch
    _, _ -> s.state
  end

  # Handles `msg`, packed, that came through a reference with `gates`, and
  # returns the new loop state.
  defp message(s, msg, {:revoker, token}, from) do
    case tag(msg) do
      {"revoke", 0} ->
        Actor.revoke(token)
        reply(from, nil)
        s

      _ ->
        reply_error(from, error(:no_handler, "a revoker takes only the message (:revoke,)"))
        s
    end
  end

  defp message(s, msg, gates, from) do
    # A native actor has no control capability, so a control gate can't
    # name it.
    revoked = Actor.revoked()

    if Enum.any?(gates, &(MapSet.member?(revoked, &1) or match?({:control, _}, &1))) do
      reply_error(from, error(:revoked, "this reference was revoked"))
      s
    else
      {name, _arity} = tag(msg)

      with nil <- Ref.unreached(gates, name),
           {:ok, term} <- Value.packed_to_elixir_result(msg) do
        # A reference the handler makes with `facet_ref/1` keeps the
        # revocation tokens and narrowing of the one this message came
        # through, so passing it on never widens what the caller holds.
        Process.put(@inherited, Ref.inherited(gates))

        try do
          handle(s, term, msg, from)
        after
          Process.delete(@inherited)
        end
      else
        message when is_binary(message) ->
          reply_error(from, error(:no_handler, message))
          s

        {:error, error} ->
          reply_error(from, error)
          s
      end
    end
  end

  defp handle(s, term, packed, from) do
    case s.module.handle_message(term, from, s.state) do
      {:reply, value, state} ->
        reply(from, value)
        %{s | state: state}

      {:noreply, state} ->
        %{s | state: state}

      {:error, error, state} ->
        reply_error(from, error)
        %{s | state: state}

      other ->
        crashed(s, packed, from, "handle_message returned #{inspect(other)}")
    end
  rescue
    exception -> crashed(s, packed, from, Exception.message(exception))
  catch
    kind, reason -> crashed(s, packed, from, Exception.format(kind, reason))
  end

  defp info(s, message) do
    if function_exported?(s.module, :handle_info, 2) do
      case s.module.handle_info(message, s.state) do
        {:noreply, state} -> %{s | state: state}
        {:stop, state} -> {:stop, %{s | state: state}}
        other -> crashed(s, nil, nil, "handle_info returned #{inspect(other)}")
      end
    else
      s
    end
  rescue
    exception -> crashed(s, nil, nil, Exception.message(exception))
  catch
    kind, reason -> crashed(s, nil, nil, Exception.format(kind, reason))
  end

  # Answers `from` with `native_crash` and reports the crash. Returns `s`
  # unchanged, so the actor keeps the state it had before the message.
  defp crashed(s, packed, from, reason) do
    error = crash(reason)
    if from, do: answer_crash(from, error, s.context.max)
    report(s, error, packed, :native_crash)
    s
  end

  # Fails the call with `error`. For a send, the error goes to the
  # sender's `on_error` without a second report of the crash.
  defp answer_crash({:call, _, _, _} = from, error, _max), do: reply_error(from, error)
  defp answer_crash({:send, _, nil, _, _, _}, _error, _max), do: :ok
  defp answer_crash(from, error, _max), do: reply_error(from, error)

  defp report(s, error, packed, reason) do
    Actor.unhandled(s.context, pack_error(error, s.context.max), packed, reason)
  end

  # Answers what is left in the queue as if the actor had already ended,
  # then ends it.
  defp finish(s) do
    stopped = error(:stopped, "the actor no longer exists")

    receive do
      {:glebe_call, reply_to, _msg, _deadline, _gates} ->
        reply_error({:call, reply_to, s.context.max, nil}, stopped)
        finish(s)

      {:glebe_send, sender, msg, on_error, _gates} ->
        reply_error({:send, sender, on_error, msg, s.context, nil}, stopped)
        finish(s)
    after
      0 -> exit(:normal)
    end
  end

  defp gate_facet({:revoker, _token}), do: nil

  defp gate_facet(gates) do
    case List.keyfind(gates, :facet, 0) do
      {:facet, facet} -> facet
      nil -> nil
    end
  end

  # Returns the handler name and number of arguments of a packed message.
  defp tag({{:tup, elements, _}, _objects}) do
    {:sym, _, name} = elem(elements, 0)
    {name, tuple_size(elements) - 1}
  end

  defp crash(message), do: error(:native_crash, message)

  defp error(kind, message), do: %{"kind" => Atom.to_string(kind), "message" => message}

  # Returns `value` from Elixir packed as a reply, or a packed bad_value
  # error when it has no Glebe equivalent.
  defp pack_reply(value, max) do
    {:ok, pack(value, max)}
  catch
    {:glebe_error, kind, message} -> {:error, Value.packed_error(kind, message)}
  end

  # Returns the error map `error` packed, or a packed native_crash error
  # when it isn't a valid error.
  defp pack_error(%{"kind" => kind, "message" => message} = error, max)
       when is_binary(kind) and is_binary(message) do
    pack(error, max)
  catch
    {:glebe_error, kind, message} -> Value.packed_error(kind, message)
  end

  defp pack_error(error, _max) do
    Value.packed_error(
      :native_crash,
      "a native actor returned #{inspect(error)}, not a map with \"kind\" and \"message\""
    )
  end

  defp pack(value, max) do
    Heap.scratch(fn ->
      {packed, _count} = value |> Value.from_elixir() |> Value.pack(max)
      packed
    end)
  end
end
