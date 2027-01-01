defmodule Backend.Functions do
  @moduledoc """
  An app's functions (`Backend.Apps`), as Convex's are: queries and mutations in JavaScript that
  run on the server, next to the rows they read. An app page's `functions` property is one ES
  module — either a single-file module exporting `query(...)` and `mutation(...)` directly, or a
  multi-file directory bundle exporting `__modules` (where each file's exports are namespaced as
  `"path/to/file:exportName"`, skipping non-function helper exports); deploying updates both the
  UI bundles (`ui`) and `functions` together.

  A call runs in a V8 runner (`Backend.Functions.Runner`). The code is read from the app's page
  in the same snapshot or transaction its reads run in, so it's always the code of the moment the
  rows are of. Its reads and writes (`ctx.db`, `Backend.Functions.Database`) come back to this
  process in batches, run as the app's user, against the tables the app binds (`tables`), for the
  person calling (`ctx.auth`).

    * A query runs in the caller's transaction, a live query's snapshot
      (`Backend.LiveQueries.Server`): `{:ok, result, read}`, `read` what it read
      (`%{parts: [read set]}`, as `Backend.LiveQueries.read_set/4` gives them), so it runs again
      when a write may change its result.
    * A mutation commits as Convex's do: no transaction is open while its JavaScript runs. It
      reads committed rows, its writes wait in memory (each batch of reads sees them: they're
      written and rolled back around it), and when it's done they commit in one short
      transaction, if nothing it read was written since it started (`commit/4`), nor its
      block, the block's bound tables or who may read them: else it runs again, after the others
      that conflict over the same rows (`Backend.Functions.Turns`). A mutation that fails
      runs again too if what it read changed: its error may come of reading two moments. Its
      writes are the operations the same writes in the app are, checked as they are.
  """

  require Logger

  alias Backend.{Apps, Authz, Events, Files, PageWrites, Repo}
  alias Backend.Functions.{Cache, Conflict, Database, Http, Invalid, Runner, Runners, Turns}
  alias Backend.LiveQueries.Matching
  alias Backend.Monitoring
  alias Backend.Tables.Changes

  # Conflicting mutations run again, one after another (`Turns`), and after a short random wait
  # when one conflicts all the same.
  @max_attempts 20
  # A mutation waits this long for its turns at most, all together: someone waits for its answer.
  @turn_wait_ms 5_000
  # With more changed rows than this among those it read, a mutation takes its turn for the table.
  @max_turn_rows 50
  # Convex's limit on what a function returns.
  @max_result_bytes 16 * 1024 * 1024
  @max_action_fetches 32
  # As many of an action's fetches run at once as in Convex's backend.
  @max_parallel_fetches 8
  @max_action_subcalls 64
  @max_action_files 16
  @default_action_wall_timeout_ms 60_000
  # Kept by the runners' pool (`Backend.Functions.Runners`), which lives as long as they do.
  @analyses :backend_function_analyses

  @doc """
  The functions a module exports, `{:ok, %{name => %{"kind" => "query" | "mutation"}}}`, or
  `{:error, message}` when it doesn't load. Remembered by the code's SHA-256 hex hash (only
  deterministic results are cached; transient runner/storage errors are never cached).
  """
  def analyze(source, opts \\ []) when is_binary(source) do
    hash = Apps.Blobs.sha256_hex(source)
    workspace_id = Keyword.get(opts, :workspace_id)
    analyze_bundle(workspace_id, hash, fn -> {:ok, source} end)
  end

  defp analyze_bundle(workspace_id, hash, fetch_source) when is_binary(hash) do
    case lookup_analysis(hash) do
      {:ok, analysis} ->
        analysis

      :miss ->
        frame =
          if is_binary(workspace_id),
            do: %{type: "analyze", hash: hash, tenantId: workspace_id},
            else: %{type: "analyze", hash: hash}

        analysis =
          case Runners.with_runner(workspace_id, hash, fn runner ->
                 case Runner.call(
                        runner,
                        frame,
                        &no_calls/2,
                        nil,
                        fetch_bundle: fn _h -> fetch_source.() end
                      ) do
                   {:ok, %{"functions" => functions}, nil} ->
                     {:ok, functions}

                   {:error, message, nil} ->
                     {:error, message}

                   {:disconnected, nil} ->
                     {:error, :transient, "The function runner disconnected"}
                 end
               end) do
            {:error, :transient, _message} = failure ->
              Monitoring.function_failure(:runner_disconnected, workspace_id: workspace_id)
              failure

            {:error, :checkout_timeout} ->
              Monitoring.function_failure(:checkout_timeout, workspace_id: workspace_id)
              {:error, :transient, "Timed out waiting for a function runner"}

            {:error, :no_alternate_runner} ->
              Monitoring.function_failure(:no_alternate_runner, workspace_id: workspace_id)
              {:error, :transient, "No alternate function runner available"}

            other ->
              other
          end

        case analysis do
          {:error, :transient, message} ->
            {:error, message}

          {:error, message} = err ->
            unless transient_analysis_error?(message) do
              store_analysis(hash, err)
            end

            err

          {:ok, _} = ok ->
            store_analysis(hash, ok)
            ok
        end
    end
  end

  defp lookup_analysis(hash) do
    if :ets.whereis(@analyses) != :undefined do
      case :ets.lookup(@analyses, hash) do
        [{^hash, analysis}] -> {:ok, analysis}
        [] -> :miss
      end
    else
      :miss
    end
  end

  defp store_analysis(hash, analysis) do
    if :ets.whereis(@analyses) != :undefined do
      :ets.insert(@analyses, {hash, analysis})
    end

    :ok
  end

  defp transient_analysis_error?(message) when is_binary(message) do
    String.starts_with?(message, "Bundle unavailable:") or
      String.starts_with?(message, "The function runner") or
      String.starts_with?(message, "Timed out") or
      message == "The backend went away"
  end

  defp transient_analysis_error?(_), do: true

  defp no_calls(_calls, state), do: {[], state}

  @doc """
  Runs the query `name` of the app `app_id` for `caller` with `args`, in the transaction at hand
  (if any): `{:ok, result, read}`, `:forbidden`, or `{:error, message}`. `read` has what it
  read (`parts`), whether its result depends on who calls (`caller?`: it read `ctx.auth`) and
  whether it may differ on every run (`volatile?`: it read the clock or random numbers).
  """
  def query(caller, app_id, name, args, opts \\ []) do
    scope = Keyword.get(opts, :visibility_scope, :app_ui)

    cached(caller.workspace_id, fn ->
      with {:ok, app} <- Apps.open(caller, app_id, opts) do
        run_query(app, caller, name, args, scope)
      end
    end)
  end

  @doc """
  Runs the query `name` of `app_id` authorized by an external `server` key (`Backend.Apps.Key`):
  full access to `public`, `app`, and `internal` functions, with `ctx.auth` set to `nil`.
  """
  def query_with_key(key, app_id, name, args) do
    cached(key.workspace_id, fn ->
      with {:ok, app, caller} <- Apps.open_for_key(key, app_id) do
        run_query(app, caller, name, args, :server)
      end
    end)
  end

  @doc """
  Runs the query `name` of `app_id` authorized by an external App OAuth token (`Backend.Apps.OAuth`):
  can call ONLY `public` functions, with `ctx.auth` set to the consenting `user`.
  """
  def query_with_oauth(user, app_id, name, args) do
    query(user, app_id, name, args, visibility_scope: :external_client)
  end

  defp run_query(app, caller, name, args, scope) do
    case run(app, caller, name, "query", args, scope) do
      {:ok, result, state} ->
        used = Map.get(state, :used) || %{}

        {:ok, result,
         %{
           parts: state.reads,
           caller?: used["auth"] == true,
           volatile?: used["clock"] == true or used["random"] == true
         }}

      :forbidden ->
        :forbidden

      {:error, message, _state} ->
        {:error, message}
    end
  end

  defp cached(workspace_id, fun) do
    {result, _version} = Cache.with_cache(workspace_id, fun)
    result
  end

  @doc """
  Runs the mutation `name` of the app `app_id` for `caller` with `args`, serializable:
  `{:ok, result}`, `:forbidden` or `{:error, message}`.

  `request_id`, a UUID its client sends it with every time it sends it, makes it once: sent
  again after it committed (its answer was lost), it answers what it returned then. Answers
  are kept 30 days: a device sends what was queued offline when it's back.
  """
  def mutate(caller, app_id, name, args, request_id \\ nil, opts \\ []) do
    scope = Keyword.get(opts, :visibility_scope, :app_ui)

    transact(caller, app_id, request_id, opts, fn app ->
      run(app, caller, name, "mutation", args, scope)
    end)
  end

  @doc """
  Runs the mutation `name` of `app_id` authorized by an external `server` key (`Backend.Apps.Key`):
  full access to `public`, `app`, and `internal` functions, with `ctx.auth` set to `nil`.
  """
  def mutate_with_key(key, app_id, name, args, request_id \\ nil) do
    request = scope_request_to_key(key.id, parse_request_id(request_id))

    run_until_committed(%{
      workspace_id: key.workspace_id,
      app_id: app_id,
      request: request,
      open: fn ->
        with {:ok, app, caller} <- Apps.open_for_key(key, app_id),
             nil <- answered(app.user, request),
             do: {:ok, app, caller, app.user}
      end,
      perform: fn app, caller -> run(app, caller, name, "mutation", args, :server) end
    })
  end

  @doc """
  Runs the mutation `name` of `app_id` authorized by an external App OAuth token (`Backend.Apps.OAuth`):
  can call ONLY `public` functions, with `ctx.auth` set to the consenting `user`.
  """
  def mutate_with_oauth(user, app_id, name, args, request_id \\ nil) do
    mutate(user, app_id, name, args, request_id, visibility_scope: :external_client)
  end

  @doc """
  Runs the action `name` of the app `app_id` for `caller` with `args`, outside any database
  transaction: `{:ok, result}`, `:forbidden`, or `{:error, message}`.

  Actions may make SSRF-checked outbound `fetch()` calls (subject to the app's network policy),
  store images via `ctx.files`, and call the app's own queries and mutations via `ctx.runQuery`
  and `ctx.runMutation` (each running in its own transaction).
  """
  def action(caller, app_id, name, args, opts \\ []) do
    scope = Keyword.get(opts, :visibility_scope, :app_ui)
    embed_block_id = Keyword.get(opts, :embed_block_id)

    open_result =
      cached(caller.workspace_id, fn ->
        Apps.open(caller, app_id, opts)
      end)

    case open_result do
      {:ok, app} ->
        run_action(app, caller, nil, name, args, scope, embed_block_id)

      other ->
        other
    end
  end

  @doc """
  Runs the action `name` of `app_id` authorized by an external `server` key (`Backend.Apps.Key`):
  full access to `public`, `app`, and `internal` actions, with `ctx.auth` set to `nil`.
  """
  def action_with_key(key, app_id, name, args) do
    open_result =
      cached(key.workspace_id, fn ->
        Apps.open_for_key(key, app_id)
      end)

    case open_result do
      {:ok, app, caller} ->
        run_action(app, caller, key, name, args, :server, nil)

      other ->
        other
    end
  end

  @doc """
  Runs the action `name` of `app_id` authorized by an external App OAuth token (`Backend.Apps.OAuth`):
  can call ONLY `public` actions, with `ctx.auth` set to the consenting `user`.
  """
  def action_with_oauth(user, app_id, name, args) do
    action(user, app_id, name, args, visibility_scope: :external_client)
  end

  defp scope_request_to_key(_key_id, nil), do: nil

  defp scope_request_to_key(key_id, request) do
    <<scoped::binary-size(16), _rest::binary>> =
      :crypto.hash(:sha256, <<"app_key_req:", Ecto.UUID.dump!(key_id)::binary, request::binary>>)

    scoped
  end

  defp parse_request_id(request_id) do
    with id when is_binary(id) <- request_id,
         {:ok, id} <- Ecto.UUID.dump(id),
         do: id,
         else: (_ -> nil)
  end

  defp transact(caller, app_id, request_id, opts, perform) do
    workspace_id = caller.workspace_id
    request = parse_request_id(request_id)

    run_until_committed(%{
      workspace_id: workspace_id,
      app_id: app_id,
      request: request,
      open: fn ->
        # As the person is now: one who left the workspace can't. Leaving changes the version.
        member =
          Cache.fetch({:member, caller.id}, fn ->
            Repo.get(Backend.Accounts.WorkspaceUser, caller.id)
          end)

        with %{status: "active", workspace_id: ^workspace_id} = caller <- member,
             nil <- answered(caller, request),
             {:ok, app} <- Apps.open(caller, app_id, opts) do
          {:ok, app, caller, caller}
        else
          {:ok, result} -> {:ok, result}
          {:error, _reason} = error -> error
          _gone -> :forbidden
        end
      end,
      perform: fn app, _caller -> perform.(app) end
    })
  end

  defp answered(_caller, nil), do: nil

  defp answered(caller, request) do
    case Repo.query!(
           "SELECT result FROM function_requests WHERE user_id = $1 AND request_id = $2",
           [Ecto.UUID.dump!(caller.id), request]
         ).rows do
      [[%{"value" => result}]] -> {:ok, result}
      [] -> nil
    end
  end

  # Kept with the writes, in their transaction: false if it was made already.
  defp answer!(_caller, nil, _result), do: true

  defp answer!(caller, request, result) do
    user_id = Ecto.UUID.dump!(caller.id)

    Repo.query!(
      "DELETE FROM function_requests WHERE user_id = $1 AND inserted_at < now() - interval '30 days'",
      [user_id]
    )

    %{num_rows: rows} =
      Repo.query!(
        """
        INSERT INTO function_requests (user_id, request_id, result) VALUES ($1, $2, $3)
        ON CONFLICT DO NOTHING
        """,
        [user_id, request, %{"value" => result}]
      )

    rows == 1
  end

  # Runs a mutation until it commits. `call`: `open` answers `{:ok, app, caller, user}`, `user`
  # whose requests are answered once, or what the mutation answers without running (it was made
  # already, it isn't allowed); `perform` runs it.
  defp run_until_committed(call) do
    attempt(call, 1, [], functions_config()[:turn_wait_ms] || @turn_wait_ms)
  after
    Turns.release()
  end

  # `turn` is what it has its turn for, `wait_ms` how long it may still wait for one.
  defp attempt(call, attempt, turn, wait_ms) do
    # Each attempt at the workspace's version then.
    case cached(call.workspace_id, fn -> attempt_once(call) end) do
      {:conflict, keys} -> retry(call, attempt, turn, keys, wait_ms)
      result -> result
    end
  end

  defp attempt_once(call) do
    # Everything committed after this, by anyone, is checked against what it read.
    start = Changes.position()

    with {:ok, app, caller, user} <- call.open.() do
      with {:ok, result, state} <- call.perform.(app, caller),
           :ok <- commit(state, app, user, start, {call.request, result}) do
        {:ok, result}
      else
        # The same request committed meanwhile, sent again before its answer came.
        :answered ->
          answered(user, call.request) || {:error, "The mutation was made already"}

        {:error, message, %{reads: reads}} ->
          if keys = conflict(reads, start), do: {:conflict, keys}, else: {:error, message}

        {:error, message, _state} ->
          {:error, message}

        other ->
          other
      end
    end
  rescue
    Conflict ->
      {:conflict, []}

    error in Invalid ->
      {:error, error.message}

    error in Postgrex.Error ->
      if deadlock?(error), do: {:conflict, []}, else: reraise(error, __STACKTRACE__)
  end

  defp retry(call, attempt, turn, keys, wait_ms) do
    :telemetry.execute([:backend, :functions, :retry], %{attempt: attempt}, %{app_id: call.app_id})

    cond do
      attempt >= @max_attempts ->
        {:error, "The data it read kept changing: try again"}

      # Nothing to wait for, or it was its turn: someone without one was faster.
      keys -- turn == [] ->
        Process.sleep(:rand.uniform(min(attempt * 5, 50)))
        attempt(call, attempt + 1, turn, wait_ms)

      true ->
        turn = Enum.uniq(turn ++ keys)
        started = System.monotonic_time(:millisecond)

        case Turns.take(turn, wait_ms) do
          :ok ->
            waited = System.monotonic_time(:millisecond) - started
            attempt(call, attempt + 1, turn, max(wait_ms - waited, 0))

          {:error, reason} ->
            Logger.warning("app mutation refused, too many change the same data: #{reason}",
              workspace_id: call.workspace_id,
              app_id: call.app_id
            )

            {:error, "Too many changes to the same data at once: try again shortly"}
        end
    end
  end

  defp functions_config, do: Application.get_env(:backend, Backend.Functions, [])

  defp deadlock?(%Postgrex.Error{postgres: %{code: code}}), do: code == :deadlock_detected
  defp deadlock?(_error), do: false

  # Convex's committer, per table: a mutation writes, then takes a lock on each table it read
  # or wrote, then checks that nothing it read changed since it started, its own writes aside.
  # Two mutations that could hit each other share a table (one's writes hit what the other
  # read: rollups and relations read the tables they come from), so one checks after the other
  # committed and sees its writes. Locks are taken in one order, so commits don't deadlock; only
  # the check and the commit hold them. Other writes in the app are single rows set as they are:
  # one committing after the check comes after this mutation; one to a row it writes waits for
  # its lock, taken with its write. Its block's code, views and access must be what they were
  # when it started: the workspace's version is (`Backend.Functions.Cache`), held to the commit.
  defp commit(state, %{block: block}, caller, start, {request, result}) do
    written = for {id, %{new?: false}} <- state.pending, do: {:row, Ecto.UUID.dump!(id)}

    result =
      case Turns.taken(written) do
        [] ->
          Monitoring.span("function commit", fn ->
            commit_in_transaction(state, block, caller, start, request, result)
          end)

        # Others wait to write these rows: it comes after them.
        taken ->
          {:error, {:conflict, taken}}
      end

    case result do
      {:ok, :ok} ->
        :ok

      # The writes failed: because what it read changed (a row it writes was deleted, say), or
      # they aren't allowed.
      {:error, :refused} ->
        if keys = conflict(state.reads, start),
          do: {:conflict, keys},
          else: {:error, "The writes are no longer allowed"}

      {:error, reason} ->
        reason
    end
  end

  defp commit_in_transaction(state, block, caller, start, request, result) do
    Events.transaction(fn ->
      if Cache.hold(block.workspace_id) != Cache.current_version(),
        do: Repo.rollback({:conflict, []})

      with [_ | _] = operations <- Database.operations(state),
           {:error, _reason} <-
             Database.with_creation_times(state, fn -> submit(state, block, operations) end),
           do: Repo.rollback(:refused)

      lock_tables!(state)
      if keys = conflict(state.reads, start), do: Repo.rollback({:conflict, keys})
      unless answer!(caller, request, result), do: Repo.rollback(:answered)
      :ok
    end)
  end

  # A write checked only once written fails the mutation (`Backend.Functions.Database`).
  defp submit(state, block, operations) do
    PageWrites.submit(state.user, block.workspace_id, operations, "functions",
      log: false,
      reuse_access: true
    )
  rescue
    error in [
      ArgumentError,
      Ecto.NoResultsError,
      Ecto.InvalidChangesetError,
      Backend.Usage.QuotaExceededError,
      Backend.Usage.WorkspaceStateError
    ] ->
      raise Invalid, message: Exception.message(error)
  end

  # The tables a mutation read (with those its reads come from) or wrote, locked in the order
  # of their keys: one statement, sorted before any is taken.
  defp lock_tables!(state) do
    tables =
      state.reads
      |> read_parts()
      |> read_tables()
      |> Enum.concat(for {_id, row} <- state.pending, do: row.table_id)
      |> Enum.uniq()

    if tables != [] do
      Repo.query!(
        """
        SELECT count(pg_advisory_xact_lock(key)) FROM (
          SELECT hashtextextended('functions:' || id, 0) AS key
          FROM unnest($1::text[]) AS id ORDER BY 1 OFFSET 0
        ) AS keys
        """,
        [tables]
      )
    end
  end

  defp read_parts(reads),
    do: reads |> Enum.with_index() |> Enum.flat_map(fn {read, at} -> Matching.parts(at, read) end)

  defp read_tables(parts),
    do: parts |> Enum.flat_map(fn {_key, read} -> [read.table_id | Map.keys(read.related)] end)

  # What to take a turn for (`Turns`) if what others committed since `start` hits what the
  # mutation read; `nil` if it doesn't.
  defp conflict(reads, start) do
    reads = read_parts(reads)
    tables = reads |> read_tables() |> Enum.uniq()

    changed =
      for table_id <- tables, into: %{} do
        {_cursor, _xmin, changes} = Changes.since(table_id, start, others_only: true)
        {table_id, Matching.summarize(changes)}
      end

    case Matching.hits(reads, changed) do
      [] -> nil
      hits -> hits |> Enum.flat_map(&turn_keys(&1, changed)) |> Enum.uniq()
    end
  end

  # The rows it read that changed. Rows may enter a range it read, and each time others: its
  # turn is for the table then, among those that also read a range of it.
  defp turn_keys({_key, read}, changed) do
    rows =
      for {table_id, read_rows} <- [{read.table_id, read.rows} | Map.to_list(read.related)],
          %{rows: changed_rows} <- [changed[table_id]],
          id <- MapSet.intersection(changed_rows, read_rows),
          do: {:row, id}

    rows = if length(rows) <= @max_turn_rows, do: rows, else: []
    if read.only && rows != [], do: rows, else: [{:table, read.table_id} | rows]
  end

  defp allowed_visibilities(:external_client), do: ["public"]
  defp allowed_visibilities(:app_ui), do: ["public", "app"]
  defp allowed_visibilities(:server), do: ["public", "app", "internal"]

  defp check_visibility(workspace_id, hash, name, allowed) do
    case analyze_bundle(workspace_id, hash, fn -> fetch_app_bundle(workspace_id, hash) end) do
      {:ok, %{^name => %{"visibility" => vis}}} ->
        if vis in allowed, do: :ok, else: :forbidden

      {:ok, _other} ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp fetch_app_bundle(workspace_id, hash) do
    fetched =
      case Apps.Blobs.fetch_blob(workspace_id, hash) do
        {:ok, src} when is_binary(src) and src != "" -> {:ok, src}
        {:ok, _} -> {:error, :not_found}
        {:error, reason} -> {:error, reason}
      end

    with {:error, reason} <- fetched do
      Monitoring.function_failure(:bundle_unavailable, [workspace_id: workspace_id], reason)
      fetched
    end
  end

  defp run(app, caller, name, kind, args, scope),
    do: measured(kind, fn -> do_run(app, caller, name, kind, args, scope) end)

  # `result` is "error" also for what the app's code throws; what failed because of the server is
  # counted apart (`Backend.Monitoring.function_failure/3`).
  defp measured(kind, fun) do
    started = System.monotonic_time()
    outcome = Monitoring.span("function #{kind}", fun)

    result =
      case outcome do
        :forbidden -> "forbidden"
        outcome when elem(outcome, 0) == :ok -> "ok"
        _error -> "error"
      end

    :telemetry.execute(
      [:backend, :functions, :run],
      %{duration: System.monotonic_time() - started},
      %{kind: kind, result: result}
    )

    outcome
  end

  defp server_failure(reason, app, name) do
    Monitoring.function_failure(reason,
      workspace_id: app.block.workspace_id,
      app_id: app.block.id,
      app_function: name
    )
  end

  defp do_run(app, caller, name, kind, args, scope) do
    workspace_id = app.block.workspace_id
    bundle_hash = Apps.functions_hash(app.block)
    allowed = allowed_visibilities(scope)

    if is_nil(bundle_hash) do
      {:error, "The app has no functions", nil}
    else
      case check_visibility(workspace_id, bundle_hash, name, allowed) do
        :forbidden ->
          :forbidden

        {:error, reason} ->
          {:error, reason, nil}

        :ok ->
          message = %{
            type: "run",
            hash: bundle_hash,
            tenantId: workspace_id,
            name: name,
            kind: kind,
            args: args || %{},
            allowedVisibilities: allowed,
            auth: build_auth_payload(app, caller),
            now: System.os_time(:millisecond),
            seed: :rand.uniform(4_294_967_295)
          }

          fetch_bundle = fn h -> fetch_app_bundle(workspace_id, h) end
          run_on_runner(app, caller, kind, message, fetch_bundle, [])
      end
    end
  end

  defp run_on_runner(app, caller, kind, message, fetch_bundle, exclude_ids) do
    state = Database.start(app, caller, kind)

    runner_result =
      Runners.with_runner(app.block.workspace_id, app.block.id, exclude_ids, fn runner ->
        node_id = Runners.current_node_id()

        case call(runner, message, state, fetch_bundle: fetch_bundle) do
          {:ok, %{"type" => "done", "result" => result} = done, state} ->
            state = Map.put(%{state | reads: Enum.reverse(state.reads)}, :used, done["used"])

            res =
              if :erlang.external_size(result) > @max_result_bytes,
                do: {:error, "Returned more than 16 MiB: return fewer rows", state},
                else: {:ok, result, state}

            {res, nil}

          {:disconnected, state} ->
            {{:disconnected, %{state | reads: Enum.reverse(state.reads)}}, node_id}

          {:error, error_msg, state} ->
            {{:error, error_msg, %{state | reads: Enum.reverse(state.reads)}}, nil}
        end
      end)

    case runner_result do
      {:error, :no_alternate_runner} ->
        server_failure(:no_alternate_runner, app, message.name)
        {:error, "The function runner stopped", state}

      {:error, :checkout_timeout} ->
        server_failure(:checkout_timeout, app, message.name)
        {:error, "Timed out waiting for a function runner", state}

      {{:disconnected, _state}, failed_node_id}
      when kind == "query" and exclude_ids == [] and is_binary(failed_node_id) ->
        if Runners.has_alternate_node?([failed_node_id]) do
          run_on_runner(app, caller, kind, message, fetch_bundle, [failed_node_id])
        else
          server_failure(:runner_disconnected, app, message.name)
          {:error, "The function runner stopped", state}
        end

      {{:disconnected, disconnected_state}, _node_id} ->
        server_failure(:runner_disconnected, app, message.name)
        {:error, "The function runner stopped", disconnected_state}

      {other, _node_id} ->
        other
    end
  end

  defp build_auth_payload(_app, nil), do: nil

  defp build_auth_payload(app, caller) do
    %{
      id: caller.id,
      name: caller.name,
      email: caller.email,
      avatar: caller.avatar,
      canEdit: Authz.can?(caller, :edit_content, app.block),
      canManage: Authz.can?(caller, :manage_resource, app.block),
      groups:
        Cache.kept({:user_groups, caller.workspace_id, caller.id}, fn ->
          Backend.Permissions.list_user_groups(caller)
        end)
    }
  end

  defp run_action(app, caller, server_key, name, args, scope, embed_block_id) do
    measured("action", fn ->
      do_run_action(app, caller, server_key, name, args, scope, embed_block_id)
    end)
  end

  defp do_run_action(app, caller, server_key, name, args, scope, embed_block_id) do
    workspace_id = app.block.workspace_id
    bundle_hash = Apps.functions_hash(app.block)
    allowed = allowed_visibilities(scope)

    if is_nil(bundle_hash) do
      {:error, "The app has no functions"}
    else
      case check_visibility(workspace_id, bundle_hash, name, allowed) do
        :forbidden ->
          :forbidden

        {:error, reason} ->
          {:error, reason}

        :ok ->
          auth_payload =
            cached(workspace_id, fn ->
              build_auth_payload(app, caller)
            end)

          message = %{
            type: "run",
            hash: bundle_hash,
            tenantId: workspace_id,
            name: name,
            kind: "action",
            args: args || %{},
            allowedVisibilities: allowed,
            auth: auth_payload,
            seed: :rand.uniform(4_294_967_295)
          }

          # Waiting for its turn counts too: who called gives up at about the same time.
          wall_timeout_ms =
            Application.get_env(:backend, Backend.Functions, [])[:action_wall_timeout_ms] ||
              @default_action_wall_timeout_ms

          action_state = %{
            app: app,
            caller: caller,
            server_key: server_key,
            embed_block_id: embed_block_id,
            deadline_ms: System.monotonic_time(:millisecond) + wall_timeout_ms,
            fetches: 0,
            subcalls: 0,
            files: 0
          }

          fetch_bundle = fn h -> fetch_app_bundle(workspace_id, h) end

          case Runners.with_action_runner(workspace_id, app.block.id, fn runner ->
                 message = Map.put(message, :now, System.os_time(:millisecond))
                 left_ms = action_state.deadline_ms - System.monotonic_time(:millisecond)

                 case Runner.call(runner, message, &answer_action_calls/2, action_state,
                        timeout_ms: max(left_ms, 1),
                        fetch_bundle: fetch_bundle
                      ) do
                   {:ok, %{"type" => "done", "result" => result}, _state} ->
                     if :erlang.external_size(result) > @max_result_bytes,
                       do: {:error, "Returned more than 16 MiB: return fewer rows"},
                       else: {:ok, result}

                   {:disconnected, _state} ->
                     server_failure(:runner_disconnected, app, name)
                     {:error, "The function runner stopped"}

                   {:error, message, _state} ->
                     {:error, message}
                 end
               end) do
            {:error, :checkout_timeout} ->
              server_failure(:checkout_timeout, app, name)
              {:error, "Timed out waiting for a function runner"}

            {:error, :no_alternate_runner} ->
              server_failure(:no_alternate_runner, app, name)
              {:error, "The function runner stopped"}

            other ->
              other
          end
      end
    end
  end

  # Calls made without awaiting one before the next: fetches next to each other run at the same
  # time, the rest in order.
  defp answer_action_calls(calls, state) do
    calls
    |> Enum.chunk_by(&(&1["op"] == "http_fetch"))
    |> Enum.flat_map_reduce(state, fn
      [%{"op" => "http_fetch"} | _] = fetches, state -> answer_fetches(fetches, state)
      calls, state -> Enum.map_reduce(calls, state, &answer_action_call/2)
    end)
  end

  defp answer_fetches(calls, state) do
    {allowed, refused} = Enum.split(calls, @max_action_fetches - state.fetches)

    answers =
      allowed
      |> Enum.map(fn call -> Monitoring.carry(fn -> fetch(call, state) end) end)
      |> Task.async_stream(& &1.(), max_concurrency: @max_parallel_fetches, timeout: :infinity)
      |> Enum.map(fn {:ok, answer} -> answer end)

    error = %{error: "Action exceeded limit of #{@max_action_fetches} fetch calls"}

    {answers ++ Enum.map(refused, fn _call -> error end),
     %{state | fetches: state.fetches + length(allowed)}}
  end

  defp fetch(call, state) do
    # Taken as it starts: it may have waited for others.
    remaining_ms = state.deadline_ms - System.monotonic_time(:millisecond)

    if remaining_ms <= 0 do
      %{error: "Action timed out"}
    else
      timeout_ms =
        case Map.get(call, "timeoutMs") do
          ms when is_integer(ms) and ms > 0 -> min(ms, remaining_ms)
          ms when is_float(ms) and ms > 0 -> min(trunc(ms), remaining_ms)
          _ -> remaining_ms
        end

      call = Map.put(call, "timeoutMs", timeout_ms)

      case Monitoring.span("function fetch", fn -> Http.fetch(state.app.app, call) end) do
        {:ok, response} -> %{ok: response}
        {:error, reason} -> %{error: reason}
      end
    end
  end

  defp answer_action_call(%{"op" => "run_query", "name" => fn_name} = call, state) do
    if state.subcalls >= @max_action_subcalls do
      {%{error: "Action exceeded limit of #{@max_action_subcalls} query/mutation calls"}, state}
    else
      state = %{state | subcalls: state.subcalls + 1}
      sub_args = Map.get(call, "args") || %{}

      res =
        run_in_subtask(fn ->
          if state.server_key do
            query_with_key(state.server_key, state.app.block.id, fn_name, sub_args)
          else
            query(state.caller, state.app.block.id, fn_name, sub_args,
              visibility_scope: :server,
              embed_block_id: state.embed_block_id
            )
          end
        end)

      case res do
        {:ok, value, _read} -> {%{ok: value}, state}
        :forbidden -> {%{error: "Access denied"}, state}
        {:error, reason} -> {%{error: reason}, state}
      end
    end
  end

  defp answer_action_call(%{"op" => "run_mutation", "name" => fn_name} = call, state) do
    if state.subcalls >= @max_action_subcalls do
      {%{error: "Action exceeded limit of #{@max_action_subcalls} query/mutation calls"}, state}
    else
      state = %{state | subcalls: state.subcalls + 1}
      sub_args = Map.get(call, "args") || %{}

      res =
        run_in_subtask(fn ->
          if state.server_key do
            mutate_with_key(state.server_key, state.app.block.id, fn_name, sub_args)
          else
            mutate(state.caller, state.app.block.id, fn_name, sub_args, nil,
              visibility_scope: :server,
              embed_block_id: state.embed_block_id
            )
          end
        end)

      case res do
        {:ok, value} -> {%{ok: value}, state}
        :forbidden -> {%{error: "Access denied"}, state}
        {:error, reason} -> {%{error: reason}, state}
      end
    end
  end

  defp answer_action_call(%{"op" => "files_store"} = call, state) do
    if state.files >= @max_action_files do
      {%{error: "Action exceeded limit of #{@max_action_files} stored files"}, state}
    else
      state = %{state | files: state.files + 1}
      b64 = Map.get(call, "base64", "")
      filename = Map.get(call, "filename") || "image"

      case Base.decode64(b64) do
        {:ok, bytes} ->
          store_action_image(state, bytes, filename)

        :error ->
          {%{error: "Invalid base64 image data"}, state}
      end
    end
  end

  defp answer_action_call(%{"op" => "files_store_url", "url" => url} = call, state) do
    cond do
      state.fetches >= @max_action_fetches ->
        {%{error: "Action exceeded limit of #{@max_action_fetches} fetch calls"}, state}

      state.files >= @max_action_files ->
        {%{error: "Action exceeded limit of #{@max_action_files} stored files"}, state}

      true ->
        state = %{state | fetches: state.fetches + 1, files: state.files + 1}

        case Monitoring.span("function fetch", fn ->
               Http.fetch(state.app.app, %{"url" => url, "method" => "GET"})
             end) do
          {:ok, %{ok: true, bodyBase64: b64, url: final_url}} ->
            filename =
              case Map.get(call, "filename") do
                name when is_binary(name) and name != "" -> name
                _ -> filename_from_url(final_url)
              end

            case Base.decode64(b64) do
              {:ok, bytes} -> store_action_image(state, bytes, filename)
              :error -> {%{error: "Failed to decode fetched image"}, state}
            end

          {:ok, %{status: status}} ->
            {%{error: "Image download failed with HTTP #{status}"}, state}

          {:error, reason} ->
            {%{error: reason}, state}
        end
    end
  end

  defp answer_action_call(%{"op" => "files_delete", "fileId" => file_id}, state) do
    case Files.delete_app_file(state.app.user, file_id) do
      :ok ->
        {%{ok: %{deleted: true}}, state}

      {:error, :file_in_use} ->
        {%{error: "File is still referenced by a live row or block"}, state}

      {:error, :not_found} ->
        {%{error: "File not found or not owned by this app"}, state}

      {:error, reason} ->
        {%{error: "Failed to delete file: #{inspect(reason)}"}, state}
    end
  end

  defp answer_action_call(%{"op" => "files_upload_url"}, state) do
    token_info =
      Backend.Apps.Uploads.issue_token(
        state.app.block.id,
        state.app.block.workspace_id,
        state.caller && state.caller.id
      )

    {%{ok: token_info}, state}
  end

  defp answer_action_call(%{"op" => op}, state) do
    {%{error: "Unsupported action operation #{inspect(op)}"}, state}
  end

  defp store_action_image(state, bytes, filename) do
    case Files.create_image_bytes(state.app.block.workspace_id, state.app.user, bytes, filename,
           space_id: state.app.block.space_id
         ) do
      {:ok, asset} ->
        {%{ok: Files.serialize(asset)}, state}

      {:error, :file_too_large} ->
        {%{error: "Image exceeds the workspace upload size limit"}, state}

      {:error, :workspace_quota_exceeded} ->
        {%{error: "Workspace file storage quota exceeded"}, state}

      {:error, :app_quota_exceeded} ->
        {%{error: "App file storage quota exceeded"}, state}

      {:error, :personal_space_quota_exceeded} ->
        {%{error: "Personal space file storage quota exceeded"}, state}

      {:error, :workspace_read_only} ->
        {%{error: "Workspace is currently read-only"}, state}

      {:error, :workspace_suspended} ->
        {%{error: "Workspace is currently suspended"}, state}

      {:error, :unsupported_media_type} ->
        {%{error: "Only PNG, JPEG, GIF, and WebP images are supported"}, state}

      {:error, :empty_file} ->
        {%{error: "Image is empty"}, state}

      {:error, reason} ->
        {%{error: "Failed to store image: #{inspect(reason)}"}, state}
    end
  end

  defp filename_from_url(url) when is_binary(url) do
    case URI.parse(url).path do
      path when is_binary(path) ->
        base = Path.basename(path)
        if base in ["", "/", "."], do: "image", else: base

      _ ->
        "image"
    end
  end

  defp run_in_subtask(fun) do
    task = Task.async(Monitoring.carry(fun))
    Task.await(task, :infinity)
  end

  # A read that ran past its time limit ends the call with its message.
  defp call(runner, message, state, opts) do
    Runner.call(runner, message, &Database.answer/2, state, opts)
  rescue
    error in Backend.Tables.TooSlow -> {:error, error.message, state}
  end
end
