defmodule Backend.LiveQueries.Server do
  @moduledoc """
  The live queries of one workspace (`Backend.LiveQueries`), and the cache of their results:
  one server per workspace in the cluster, on the node `Backend.LiveQueries.Placement` picks.
  It holds the workspace's lease (`Backend.LiveQueries.Owners`), so two can't both serve it,
  and is found through `:syn`. Subscribers on any node call it; results come as messages.

  It works in transitions, as Convex's sync worker does. A transition takes one database
  snapshot and, in it:

    1. reads each watched table's change log since the last transition (`Changes.since/2`) and
       what its queries' access depends on (`dependencies/2`);
    2. runs the queries those changes hit, the new ones and the failed ones whose table
       changed, all in that snapshot (`pg_export_snapshot`), at most half the database pool's
       connections at once;
    3. sends each owner one `{:live_transition, %{queries:, syncs:, from:}}` with every result of
       its queries that changed, so what an owner shows is always of one moment.

  A query's result is an entry, shared by everyone subscribed to the same query, as Convex's
  query cache is: an app's query by its function and arguments (or view and options), and by
  who calls only once a run shows its result depends on them (it read `ctx.auth`, or through a
  view filtered on its reader); a table's query by its user, whose access its rows are. A
  change re-runs an entry once for all its subscribers. Whether each person may use the app is
  checked on its own, when what that depends on changes.

  An entry stays after its last subscriber leaves, with its result: one who subscribes again
  while nothing it read changed gets it without a run. A change it reads drops the result. A
  result that read the clock or random numbers isn't given again. Results take at most
  `:workspace_bytes` of memory (`:live_query_cache`): past it, the least recently used are
  dropped, kept entries first; a subscribed entry whose result was dropped runs again when
  someone subscribes. `Backend.LiveQueries.Placement` keeps the node's total within its limit
  the same way (`{:trim, bytes}`), and moves a workspace to another node (`{:hand_off, node}`):
  the server there takes over its subscriptions. An owner hears which server has its queries
  (`{:live_queries_owner, workspace_id, pid}`) when it first subscribes and after a move; if
  that server stops otherwise (its node went down), the owner subscribes them again.

  A result is sent only when it differs from the one sent before. A query that fails stays: it
  sends its error, and runs again when its table or its access changes. `sync/3` asks for a
  transition that starts after it: its token comes back in `syncs` with that transition, which
  reflects every write committed before the call (`Backend.LiveQueries.sync/3`).

  One transition runs at a time; what comes meanwhile (commits, subscriptions, syncs) goes into
  the next. Commits announce themselves (`:changed`); every few seconds a transition looks
  besides. A transition that fails is tried again a second later.
  """

  use GenServer, restart: :temporary

  require Logger

  alias Backend.Accounts.WorkspaceUser
  alias Backend.LiveQueries
  alias Backend.LiveQueries.{Matching, Owners, Placement, Slots}
  alias Backend.Monitoring
  alias Backend.Repo
  alias Backend.Tables.Changes

  @scope :live_query_owners
  @tick_interval 5_000
  # A server without subscriptions stops after this long, its cache with it.
  @idle_stop 300_000
  # Entries without subscribers are dropped after this long unused.
  @kept_for 600_000

  ## Finding and starting

  @doc """
  The workspace's server, started on the node `Placement.choose_node/0` picks if there is
  none. Raises if none can be started (another's lease hasn't run out yet).
  """
  def ensure_started(workspace_id), do: ensure_started(workspace_id, 20)

  defp ensure_started(workspace_id, tries) do
    case whereis(workspace_id) do
      nil ->
        case start(Placement.choose_node(), workspace_id, []) do
          {:ok, pid} ->
            pid

          {:error, {:already_started, pid}} ->
            pid

          {:error, _taken} when tries > 0 ->
            Process.sleep(100)
            ensure_started(workspace_id, tries - 1)
        end

      pid ->
        pid
    end
  end

  @doc "Starts the workspace's server on `node`."
  def start(node, workspace_id, opts) when node == node(), do: start_local(workspace_id, opts)

  def start(node, workspace_id, opts) do
    :erpc.call(node, __MODULE__, :start_local, [workspace_id, opts], 10_000)
  catch
    kind, reason when kind in [:error, :exit] -> {:error, {:unreachable, reason}}
  end

  @doc false
  def start_local(workspace_id, opts) do
    DynamicSupervisor.start_child(
      Backend.LiveQueries.Supervisor,
      {__MODULE__, {workspace_id, opts}}
    )
  end

  @doc "The workspace's server, on whichever node it runs, or nil."
  def whereis(workspace_id) do
    case :syn.lookup(@scope, workspace_id) do
      {pid, _meta} -> pid
      :undefined -> nil
    end
  end

  def child_spec({workspace_id, opts}) do
    %{
      id: {__MODULE__, workspace_id},
      start: {__MODULE__, :start_link, [workspace_id, opts]},
      restart: :temporary
    }
  end

  def start_link(workspace_id, opts \\ []),
    do: GenServer.start_link(__MODULE__, {workspace_id, opts})

  @impl true
  def init({workspace_id, opts}) do
    Process.flag(:trap_exit, true)
    owner_id = Ecto.UUID.generate()

    with {:ok, epoch} <- Owners.claim(workspace_id, owner_id),
         :ok <- register(workspace_id, epoch, owner_id) do
      Owners.hold(self(), workspace_id, owner_id, epoch)
      Process.send_after(self(), :tick, @tick_interval)
      moved_at = if Keyword.get(opts, :moved, false), do: now()
      Placement.report(self(), workspace_id, 0, moved_at)

      {:ok,
       %{
         workspace_id: workspace_id,
         owner_id: owner_id,
         epoch: epoch,
         # When it was moved here from another node: not moved again for a while.
         moved_at: moved_at,
         # Results by query (`entry_key/2`): %{user (who it runs as), query, generation,
         # status: :new | :ok | :failed, read, dependencies, tables, result (nil once
         # dropped), message (what subscribers get), hash, bytes, used_at, subs, stale?,
         # volatile?}. `read` is the read set of its last run (nil when it failed; a
         # function's, `%{parts: [read set]}`), `tables` those it watches.
         entries: %{},
         # `{owner, id}` => %{key (its entry), user, query, generation, sent (the hash of
         # what the owner last got), access (what its access was checked with), allowed?}.
         subs: %{},
         # App queries whose result depends on who calls: each caller has their own entry.
         per_caller: MapSet.new(),
         generation: 0,
         owners: %{},
         # Owner => sync tokens waiting for the next transition.
         syncs: %{},
         cursors: %{},
         transition: nil,
         again: false,
         bytes: 0,
         idle_since: nil
       }}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  defp register(workspace_id, epoch, owner_id) do
    case :syn.register(@scope, workspace_id, self(), %{epoch: epoch, node: node()}) do
      :ok ->
        :ok

      {:error, :taken} ->
        Owners.release(workspace_id, owner_id, epoch)
        {:error, :taken}
    end
  end

  @impl true
  def terminate(_reason, state) do
    Owners.drop(self())
    Owners.release(state.workspace_id, state.owner_id, state.epoch)
  end

  ## Subscriptions

  @impl true
  # Queries subscribed together run in the same transition.
  def handle_call({:subscribe, owner, user, queries}, _from, state) do
    state = watch_owner(state, owner)

    state =
      Enum.reduce(queries, state, fn {id, query}, state ->
        subscribe(state, owner, id, user, query, nil)
      end)

    {:reply, :ok, start_transition(state)}
  end

  # Subscriptions taken over from the server this workspace had on another node: their first
  # results are sent only if they differ from what their owners got from it.
  def handle_call({:adopt, subs, syncs}, _from, state) do
    state =
      Enum.reduce(subs, state, fn {owner, id, user, query, sent}, state ->
        state |> watch_owner(owner) |> subscribe(owner, id, user, query, sent)
      end)

    state =
      Enum.reduce(syncs, state, fn {owner, tokens}, state ->
        state = watch_owner(state, owner)
        update_in(state, [:syncs, Access.key(owner, [])], &(tokens ++ &1))
      end)

    {:reply, :ok, start_transition(state)}
  end

  defp subscribe(state, owner, id, user, query, sent) do
    key = {owner, id}
    state = drop(state, [key])
    generation = state.generation + 1
    entry_key = entry_key(state, user, query)

    entry =
      Map.get_lazy(state.entries, entry_key, fn ->
        %{
          user: user,
          query: query,
          generation: generation,
          status: :new,
          read: nil,
          dependencies: nil,
          tables: tables_of(query),
          result: nil,
          message: nil,
          hash: nil,
          bytes: 0,
          used_at: now(),
          subs: MapSet.new(),
          stale?: false,
          volatile?: false
        }
      end)

    # A result that may differ on every run isn't given again, nor one dropped: a new
    # subscriber runs it.
    entry =
      if entry.status != :new and (entry.volatile? or entry.message == nil),
        do: %{entry | stale?: true},
        else: entry

    entry = %{entry | subs: MapSet.put(entry.subs, key), used_at: now()}

    sub = %{
      key: entry_key,
      user: user,
      query: query,
      generation: generation,
      sent: sent,
      # A table's query runs as its user: their access is its own.
      access: if(app?(query), do: nil, else: :own),
      allowed?: not app?(query)
    }

    %{
      state
      | generation: generation,
        entries: Map.put(state.entries, entry_key, entry),
        subs: Map.put(state.subs, key, sub),
        idle_since: nil
    }
  end

  defp entry_key(state, user, %{app: app}) do
    if MapSet.member?(state.per_caller, app), do: {:app, app, user_id(user)}, else: {:app, app}
  end

  defp entry_key(_state, user, %{table_id: table_id, kind: :groups, params: params}),
    do: {:table_groups, user_id(user), table_id, params}

  defp entry_key(_state, user, %{table_id: table_id, params: params}),
    do: {:table, user_id(user), table_id, params}

  defp user_id(nil), do: nil
  defp user_id(user), do: user.id

  defp app?(%{app: _}), do: true
  defp app?(_query), do: false

  @impl true
  def handle_cast({:unsubscribe, owner, id}, state),
    do: {:noreply, drop(state, [{owner, id}])}

  def handle_cast({:sync, owner, token}, state) do
    state = watch_owner(state, owner)
    state = update_in(state, [:syncs, Access.key(owner, [])], &[token | &1])
    {:noreply, start_transition(state)}
  end

  def handle_cast(:changed, state), do: {:noreply, start_transition(state)}

  @impl true
  def handle_info(:tick, state) do
    Process.send_after(self(), :tick, @tick_interval)
    state = state |> forget_kept() |> start_transition()

    if map_size(state.subs) == 0 and state.transition == nil and
         now() - (state.idle_since || now()) >= @idle_stop do
      {:stop, :normal, state}
    else
      {:noreply, state}
    end
  end

  def handle_info(:retry, state), do: {:noreply, start_transition(state)}

  def handle_info(:renewed, state), do: {:noreply, state}

  # Another may own the workspace now: this one stops serving it.
  def handle_info(:lost_lease, state), do: {:stop, :normal, state}

  # The node's results take more than its limit: this workspace's take at most `bytes`.
  def handle_info({:trim, bytes}, state), do: {:noreply, state |> trim(bytes) |> report()}

  def handle_info({:hand_off, node}, state), do: hand_off(state, node)

  def handle_info({:DOWN, _ref, :process, owner, _reason}, state)
      when is_map_key(state.owners, owner) do
    keys = for {{^owner, _} = key, _} <- state.subs, do: key

    state = %{
      state
      | owners: Map.delete(state.owners, owner),
        syncs: Map.delete(state.syncs, owner)
    }

    {:noreply, drop(state, keys)}
  end

  def handle_info({ref, {:transitioned, outcome}}, %{transition: {ref, syncs}} = state) do
    Process.demonitor(ref, [:flush])
    state = finish_transition(%{state | transition: nil}, outcome, syncs)
    {:noreply, if(state.again, do: start_transition(state), else: state)}
  end

  # A transition failed (the database was busy, say): it's tried again a second later, with the
  # syncs it took.
  def handle_info({:DOWN, ref, :process, _pid, reason}, %{transition: {ref, syncs}} = state) do
    Logger.error("live query transition failed: #{inspect(reason)}")
    Process.send_after(self(), :retry, 1_000)

    syncs = Map.merge(syncs, state.syncs, fn _owner, taken, new -> new ++ taken end)
    {:noreply, %{state | transition: nil, again: false, syncs: syncs}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  ## Moving to another node

  # Gives up the lease, starts the workspace's server on `node` and hands it the
  # subscriptions; without it, this one goes on.
  defp hand_off(state, node) do
    subs =
      for {{owner, id}, sub} <- state.subs,
          do: {owner, id, sub.user, sub.query, sub.sent}

    Owners.drop(self())
    Owners.release(state.workspace_id, state.owner_id, state.epoch)
    :syn.unregister(@scope, state.workspace_id)

    with {:ok, pid} <- start(node, state.workspace_id, moved: true),
         :ok <- GenServer.call(pid, {:adopt, subs, Map.to_list(state.syncs)}, 30_000) do
      Logger.info("live queries of #{state.workspace_id} moved to #{node}")
      {:stop, :normal, %{state | syncs: %{}}}
    else
      failure ->
        Logger.warning("live queries of #{state.workspace_id} stay: #{inspect(failure)}")

        case Owners.claim(state.workspace_id, state.owner_id) do
          {:ok, epoch} ->
            :ok = register(state.workspace_id, epoch, state.owner_id)
            Owners.hold(self(), state.workspace_id, state.owner_id, epoch)
            {:noreply, %{state | epoch: epoch}}

          {:error, _owned} ->
            {:stop, :normal, state}
        end
    end
  catch
    :exit, reason ->
      Logger.warning("live queries of #{state.workspace_id} lost in a move: #{inspect(reason)}")
      {:stop, :normal, state}
  end

  ## Transitions

  defp start_transition(%{transition: nil} = state) do
    pending_access = for {key, %{access: nil}} <- state.subs, do: key

    if map_size(state.subs) == 0 and map_size(state.syncs) == 0 and pending_access == [] and
         not watching?(state) do
      state
    else
      entries = Map.to_list(state.entries)
      subs = for {key, sub} <- state.subs, app?(sub.query), do: {key, sub}
      cursors = state.cursors
      workspace_id = state.workspace_id
      # Who each entry runs as: someone subscribed to it who may.
      runners = runners(state)

      task =
        Task.Supervisor.async_nolink(Backend.LiveQueries.Tasks, fn ->
          {:transitioned,
           Slots.with_slot(fn -> transition(workspace_id, entries, subs, runners, cursors) end)}
        end)

      %{state | transition: {task.ref, state.syncs}, syncs: %{}, again: false}
    end
  end

  defp start_transition(state), do: %{state | again: true}

  # Kept results are watched too: a change they read drops them.
  defp watching?(state), do: Enum.any?(state.entries, fn {_key, entry} -> entry.result != nil end)

  # Who each entry runs as: someone subscribed who may use the app (a table's query, its
  # user); before anyone's access is checked, who subscribed first. None: it doesn't run.
  defp runners(state) do
    Map.new(state.entries, fn {key, entry} ->
      allowed =
        Enum.find_value(entry.subs, fn sub_key ->
          case state.subs[sub_key] do
            %{allowed?: true, user: user} -> user
            _ -> nil
          end
        end)

      unchecked? =
        entry.status == :new and
          Enum.any?(entry.subs, &match?(%{access: nil}, state.subs[&1]))

      {key, allowed || if(unchecked?, do: entry.user)}
    end)
  end

  # In one snapshot: `%{cursors:, runs: [{key, generation, outcome, dependencies, tables}],
  # stale: [key], access: [{sub key, allowed?, dependencies}]}`.
  defp transition(workspace_id, entries, subs, runners, cursors) do
    in_snapshot(fn snapshot ->
      changes =
        Map.new(cursors, fn {table_id, cursor} ->
          {cursor, _xmin, changes} = Changes.since(table_id, cursor)
          {table_id, {cursor, changes}}
        end)

      changed =
        Map.new(changes, fn {table_id, {_cursor, changes}} ->
          {table_id, Matching.summarize(changes)}
        end)

      # An entry's access is that of who it runs as only for a table's query; an app's is
      # checked for each subscriber.
      entry_deps =
        for {key, entry} <- entries, do: {{:entry, key}, dependent(entry, runners[key])}

      sub_deps = for {key, sub} <- subs, do: {{:sub, key}, %{user: sub.user, query: sub.query}}
      {dependencies, function_tables} = dependencies(workspace_id, entry_deps ++ sub_deps)

      # Whether someone may use an app depends on the app's page (who it's shared with), on any
      # `embed_block_id` granting access (and its ancestor chain), on them and on the workspace's
      # grants: not on its tables or people, which rows change.
      dependencies =
        Map.new(dependencies, fn
          {{:sub, _} = key,
           {[app_page | _tables], user, [access_changes, _people], _code, embed_hash}} ->
            {key, {app_page, embed_hash, user, access_changes}}

          other ->
            other
        end)

      reads =
        for {key, %{read: read}} <- entries, read, part <- parts({:entry, key}, read), do: part

      prepared = Matching.prepare(changed, reads)

      hit =
        for {key, entry} <- entries,
            hit?({:entry, key}, entry, changed, prepared, dependencies[{:entry, key}]),
            into: MapSet.new(),
            do: key

      # Run: what's hit, new or without its result, that someone is subscribed to; what isn't
      # subscribed to only loses its result.
      {due, stale} =
        entries
        |> Enum.filter(fn {key, entry} ->
          MapSet.member?(hit, key) or entry.status == :new or entry.stale?
        end)
        |> Enum.split_with(fn {key, entry} -> MapSet.size(entry.subs) > 0 and runners[key] end)

      # Each person's access to the app, when what it depends on changed.
      access =
        for {key, sub} <- subs,
            sub.access != dependencies[{:sub, key}] do
          {key, allowed?(sub.user, sub.query), dependencies[{:sub, key}]}
        end

      tables = fn key, entry -> Map.get(function_tables, {:entry, key}, entry.tables) end

      run = fn {key, entry} ->
        {key, entry.generation, run_here(%{entry | user: runners[key]}),
         dependencies[{:entry, key}], tables.(key, entry)}
      end

      # Runs on connections of their own, as many as are free (`Slots`); none free, one after
      # the other on the snapshot's own.
      extra = if snapshot, do: Slots.take(length(due) - 1), else: 0

      runs =
        if extra > 0 do
          due
          |> Task.async_stream(
            fn {key, entry} ->
              {key, entry.generation, run_in(snapshot, %{entry | user: runners[key]}),
               dependencies[{:entry, key}], tables.(key, entry)}
            end,
            max_concurrency: extra,
            timeout: :infinity,
            ordered: false
          )
          |> Enum.map(fn {:ok, run} -> run end)
        else
          Enum.map(due, run)
        end

      cursors = Map.new(changes, fn {table_id, {cursor, _}} -> {table_id, cursor} end)

      # Tables first read now (or, by a query that failed, its own) are watched from this
      # snapshot on.
      cursors =
        for {_key, _generation, outcome, _deps, tables} <- runs,
            table_id <- run_tables(outcome, tables),
            not Map.has_key?(cursors, table_id),
            uniq: true,
            into: cursors,
            do: {table_id, Changes.position(table_id)}

      %{
        cursors: cursors,
        runs: runs,
        stale: for({key, entry} <- stale, MapSet.member?(hit, key) or entry.stale?, do: key),
        access: access
      }
    end)
  end

  # What an entry's run depends on: an app's shared entry not on who it runs as.
  defp dependent(%{query: %{app: _}} = entry, _runner), do: %{entry | user: nil}
  defp dependent(entry, runner), do: %{entry | user: runner}

  defp hit?(_key, %{status: :new}, _changed, _prepared, _dependencies), do: false

  defp hit?(_key, %{dependencies: before}, _changed, _prepared, now) when before != now,
    do: true

  defp hit?(_key, %{status: :failed, tables: tables}, changed, _prepared, _dependencies),
    do: Enum.any?(tables, &(Map.has_key?(changed, &1) and changed?(changed[&1])))

  defp hit?(key, %{read: read}, changed, prepared, _dependencies),
    do:
      Enum.any?(parts(key, read), fn {key, read} ->
        Matching.hit?(key, read, changed, prepared)
      end)

  # May `user` use the app: as a run checks it (`Backend.Apps.open/3`), and as a member now.
  defp allowed?(user, %{app: %{app_id: app_id} = app} = query) do
    :telemetry.execute([:backend, :live_queries, :access], %{count: 1}, %{query: query})

    with %WorkspaceUser{status: "active", workspace_id: workspace_id} = member <-
           Repo.get(WorkspaceUser, user.id),
         true <- workspace_id == user.workspace_id,
         {:ok, _app} <-
           Backend.Apps.open(member, app_id, embed_block_id: Map.get(app, :embed_block_id)) do
      true
    else
      _ -> false
    end
  rescue
    error ->
      Logger.error(
        "live query access check failed: " <> Exception.format(:error, error, __STACKTRACE__)
      )

      false
  end

  defp run_tables({:ok, _result, read}, _tables), do: read_tables(read)
  defp run_tables(_failure, tables), do: tables

  defp read_tables(%{parts: parts}), do: Enum.flat_map(parts, &read_tables/1) |> Enum.uniq()
  defp read_tables(read), do: [read.table_id | Map.keys(read.related)]

  # A read set's parts, each by its own key: a function's reads are several.
  defp parts(key, read), do: Matching.parts(key, read)

  # The tables a query watches before its first run.
  defp tables_of(%{app: _}), do: []
  defp tables_of(query), do: [query.table_id]

  defp changed?(change),
    do: change.schema? or MapSet.size(change.rows) > 0 or change.views != []

  # The transaction's snapshot, which every run of the transition reads too: exported, as
  # each run has its own connection. Under the test sandbox's shared connection there's one
  # transaction for all: runs go one after the other, in it.
  # How long it held its connection: a `[:backend, :live_queries, :transition]` event.
  defp in_snapshot(fun) do
    started = System.monotonic_time()

    {:ok, result} =
      Repo.transaction(
        fn ->
          snapshot =
            if snapshots?() do
              Repo.query!("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY")
              [[id]] = Repo.query!("SELECT pg_export_snapshot()").rows
              id
            end

          fun.(snapshot)
        end,
        timeout: :infinity
      )

    :telemetry.execute(
      [:backend, :live_queries, :transition],
      %{duration: System.monotonic_time() - started, runs: length(result.runs)},
      %{}
    )

    result
  end

  defp snapshots?, do: Application.get_env(:backend, :live_query_snapshots, true)

  defp run_in(nil, entry), do: run(entry)

  # A function's run takes its JS runner first, then its connection: it doesn't hold the
  # connection while it waits for a runner.
  defp run_in(
         snapshot,
         %{query: %{app: %{app_id: app_id, function: _}}, user: %{workspace_id: workspace}} = entry
       ) do
    case Backend.Functions.Runners.with_runner(workspace, app_id, fn _runner ->
           transact_in(snapshot, entry)
         end) do
      {:error, reason} when reason in [:checkout_timeout, :no_alternate_runner] ->
        Monitoring.function_failure(reason, workspace_id: workspace, app_id: app_id)
        {:error, "Query failed"}

      other -> other
    end
  end

  defp run_in(snapshot, entry), do: transact_in(snapshot, entry)

  # A run whose connection broke (a stopped statement can close it) failed.
  defp transact_in(snapshot, entry) do
    Repo.transaction(
      fn ->
        Repo.query!("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY")
        Repo.query!("SET TRANSACTION SNAPSHOT '#{snapshot}'")
        run(entry)
      end,
      timeout: :infinity
    )
    |> case do
      {:ok, outcome} -> outcome
      {:error, reason} -> query_failed(entry, reason)
    end
  rescue
    error in DBConnection.ConnectionError -> query_failed(entry, Exception.message(error))
  end

  defp query_failed(entry, reason) do
    Logger.error("live query failed: #{inspect(reason)}",
      workspace_id: entry.user && entry.user.workspace_id
    )

    {:error, "Query failed"}
  end

  # In the transaction at hand, in a savepoint: a query that fails doesn't fail the next.
  defp run_here(entry) do
    Repo.query!("SAVEPOINT live_query_run")
    outcome = run(entry)

    if match?({:ok, _result, _read}, outcome),
      do: Repo.query!("RELEASE SAVEPOINT live_query_run"),
      else: Repo.query!("ROLLBACK TO SAVEPOINT live_query_run")

    outcome
  end

  defp run(%{user: nil} = entry), do: LiveQueries.run(nil, entry.query)

  # Each run is a `[:backend, :live_queries, :run]` event, with how long it took and whether it
  # succeeded.
  defp run(entry) do
    started = System.monotonic_time()
    Monitoring.begin()
    Monitoring.identify(entry.user)
    outcome = Monitoring.span("live query", fn -> run_as(entry) end)

    :telemetry.execute(
      [:backend, :live_queries, :run],
      %{count: 1, duration: System.monotonic_time() - started},
      %{query: entry.query, ok?: match?({:ok, _, _}, outcome)}
    )

    outcome
  end

  defp run_as(entry) do
    case Repo.get(WorkspaceUser, entry.user.id) do
      %WorkspaceUser{status: "active", workspace_id: workspace_id} = user
      when workspace_id == entry.user.workspace_id ->
        LiveQueries.run(user, entry.query)

      _gone ->
        :forbidden
    end
  rescue
    error ->
      Logger.error(Exception.format(:error, error, __STACKTRACE__))
      {:error, "Query failed"}
  end

  @doc false
  # What a query's access and definition depend on besides its rows, as of the snapshot: the
  # page versions (`Backend.PageSync`) of its table, the table's database and the table's views
  # (stamped when they change and when who they're shared with changes: a query without a view
  # reads what the views shared with its user show), its user's page reset, account type and
  # status, and the workspace's grant changes (groups, bindings) and people (the names and
  # avatars results carry). An app's (`Backend.Functions`) depend on its page, whose code it
  # runs, and the tables of the app's views: `{dependencies, app tables}`.
  def dependencies(_workspace_id, []), do: {%{}, %{}}

  def dependencies(workspace_id, queries) do
    block_ids = for {_key, %{query: %{app: %{app_id: id}}}} <- queries, uniq: true, do: id

    embed_ids =
      for {_key, %{query: %{app: %{embed_block_id: id}}}} <- queries,
          is_binary(id),
          uniq: true,
          do: id

    table_ids = for {_key, %{query: %{table_id: id}}} <- queries, uniq: true, do: id
    user_ids = for {_key, %{user: %{id: id}}} <- queries, uniq: true, do: id

    # One statement: the apps' pages, any embed blocks & their ancestors, and the tables of
    # their views, then everything else of those tables and of the queries' own.
    [[apps, embeds, parents, views, versions, users, access_changes, people]] =
      Repo.query!(
        """
        WITH RECURSIVE embed_roots AS (
          SELECT id AS root_id, id, parent_id, alive, permission_mode, space_id,
                 properties::text AS props_text, type::text AS type
          FROM blocks
          WHERE id = ANY($5::uuid[]) AND workspace_id = $4
          UNION ALL
          SELECT m.id AS root_id, b.id, b.parent_id,
                 (m.deleted_at IS NULL AND b.alive) AS alive,
                 b.permission_mode, b.space_id,
                 coalesce(array_to_string(m.attachments::text[], ','), '') AS props_text,
                 'message_embed'::text AS type
          FROM messages m
          JOIN conversations c ON c.id = m.conversation_id
          JOIN blocks b ON b.id = COALESCE(c.parent_conversation_id, c.id) AND b.workspace_id = $4
          WHERE m.id = ANY($5::uuid[]) AND m.workspace_id = $4
        ),
        embed_chain(root_id, id, parent_id, alive, permission_mode, space_id, props_text, type, depth) AS (
          SELECT root_id, id, parent_id, alive, permission_mode, space_id, props_text, type, 0
          FROM embed_roots
          UNION ALL
          SELECT c.root_id, b.id, b.parent_id, b.alive, b.permission_mode, b.space_id, ''::text, b.type::text, c.depth + 1
          FROM embed_chain c
          JOIN blocks b ON b.id = c.parent_id AND b.workspace_id = $4
          WHERE c.parent_id IS NOT NULL AND c.depth < 64
        ),
        embeds AS (
          SELECT root_id::text AS id,
                 md5(string_agg(
                   id::text || ':' || type || ':' || alive::text || ':' ||
                   coalesce(parent_id::text, '') || ':' || coalesce(permission_mode, '') || ':' ||
                   coalesce(space_id::text, '') || ':' ||
                   CASE WHEN depth = 0 THEN props_text ELSE '' END,
                   '|' ORDER BY depth
                 )) AS hash
          FROM embed_chain
          GROUP BY root_id
        ),
        app AS (
          SELECT block.id::text AS id, md5(block.properties::text || block.alive::text) AS hash,
                 coalesce(array_agg(DISTINCT tbl.id::text)
                          FILTER (WHERE tbl.id IS NOT NULL), '{}') AS tables
          FROM blocks AS block
          LEFT JOIN LATERAL (
            SELECT (entry->>'tableId')::uuid AS id FROM jsonb_array_elements(
              CASE jsonb_typeof(block.properties->'tables')
                WHEN 'array' THEN block.properties->'tables' ELSE '[]'::jsonb END) AS entry
            WHERE entry->>'tableId' ~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
          ) AS listed ON TRUE
          LEFT JOIN blocks AS tbl
            ON tbl.id = listed.id AND tbl.workspace_id = $4
            AND tbl.type = 'table' AND tbl.alive
          WHERE block.id = ANY($1::uuid[]) AND block.workspace_id = $4
          GROUP BY block.id
        ),
        tables AS (
          SELECT DISTINCT id FROM (
            SELECT unnest($2::text[]) AS id UNION ALL SELECT unnest(tables) FROM app
          ) AS named
          WHERE id ~ '^[0-9a-fA-F-]{36}$'
        ),
        parents AS (
          SELECT id::text AS id, parent_id::text AS parent_id FROM blocks
          WHERE id = ANY(ARRAY(SELECT id::uuid FROM tables))
        ),
        views AS (
          SELECT properties->>'tableBlockId' AS table_id, id::text AS id FROM blocks
          WHERE workspace_id = $4 AND type = 'table_view'
            AND properties->>'tableBlockId' IN (SELECT id FROM tables)
        ),
        pages AS (
          SELECT id FROM tables UNION SELECT parent_id FROM parents WHERE parent_id IS NOT NULL
          UNION SELECT id FROM views UNION SELECT id FROM app
        )
        SELECT
          (SELECT coalesce(json_agg(json_build_array(id, hash, tables)), '[]') FROM app),
          (SELECT coalesce(json_agg(json_build_array(id, hash)), '[]') FROM embeds),
          (SELECT coalesce(json_agg(json_build_array(id, parent_id)), '[]') FROM parents),
          (SELECT coalesce(json_agg(json_build_array(table_id, id) ORDER BY id), '[]') FROM views),
          (SELECT coalesce(json_agg(json_build_array(page_id::text, sequence)), '[]')
           FROM page_versions WHERE page_id = ANY(ARRAY(SELECT id::uuid FROM pages))),
          (SELECT coalesce(json_agg(json_build_array(id::text, page_reset_sequence, account_type, status)), '[]')
           FROM workspace_users WHERE id = ANY($3::uuid[])),
          (SELECT access_changes FROM workspace_page_sequences WHERE workspace_id = $4),
          (SELECT array[count(*)::text, max(updated_at)::text] FROM workspace_users
           WHERE workspace_id = $4)
        """,
        [
          Enum.map(block_ids, &Ecto.UUID.dump!/1),
          table_ids,
          Enum.map(user_ids, &Ecto.UUID.dump!/1),
          Ecto.UUID.dump!(workspace_id),
          Enum.map(embed_ids, &Ecto.UUID.dump!/1)
        ]
      ).rows

    blocks = Map.new(apps, fn [id, hash, _tables] -> {id, hash} end)
    embed_hashes = Map.new(embeds, fn [id, hash] -> {id, hash} end)

    app_tables =
      Map.new(apps, fn [id, _hash, tables] -> {id, Enum.filter(tables, &is_binary/1)} end)

    function_tables =
      for {key, %{query: %{app: %{app_id: id}}}} <- queries,
          into: %{},
          do: {key, Map.get(app_tables, id, [])}

    tables_of = fn
      key, %{query: %{app: _}} -> Map.get(function_tables, key, [])
      _key, entry -> [entry.query.table_id]
    end

    parents = Map.new(parents, fn [id, parent] -> {id, parent} end)
    views = Enum.group_by(views, fn [table_id, _id] -> table_id end, fn [_table_id, id] -> id end)
    versions = Map.new(versions, fn [id, sequence] -> {id, sequence} end)
    users = Map.new(users, fn [id | rest] -> {id, rest} end)
    workspace = [access_changes, people]

    dependencies =
      Map.new(queries, fn {key, entry} ->
        # An app's page too: stamped when who may use it changes (moved, shared).
        own =
          case entry.query do
            %{app: %{app_id: id}} -> [id]
            _table -> []
          end

        pages =
          own ++
            Enum.flat_map(tables_of.(key, entry), fn table_id ->
              [table_id, parents[table_id] | Map.get(views, table_id, [])]
            end)

        user = entry.user && Map.get(entry.user, :id)

        block =
          case entry.query do
            %{app: %{app_id: id}} -> blocks[id]
            _table -> nil
          end

        embed_hash =
          case entry.query do
            %{app: %{embed_block_id: id}} when is_binary(id) -> embed_hashes[id]
            _ -> nil
          end

        {key,
         {Enum.map(pages, &Map.get(versions, &1)), users[user], workspace, block, embed_hash}}
      end)

    {dependencies, function_tables}
  end

  defp finish_transition(state, outcome, syncs) do
    %{cursors: cursors, runs: runs, stale: stale, access: access} = outcome
    state = %{state | cursors: Map.merge(state.cursors, cursors)}

    # Each subscriber's access, as now checked.
    {state, touched} =
      Enum.reduce(access, {state, MapSet.new()}, fn {key, allowed?, dependencies},
                                                    {state, touched} ->
        case state.subs[key] do
          nil ->
            {state, touched}

          sub ->
            sub = %{sub | allowed?: allowed?, access: dependencies}
            {put_in(state, [:subs, key], sub), MapSet.put(touched, key)}
        end
      end)

    # Results not subscribed to that a change read are dropped.
    state =
      Enum.reduce(stale, state, fn key, state ->
        case state.entries[key] do
          nil -> state
          entry -> put_in(state, [:entries, key], drop_result(entry))
        end
      end)

    {state, touched} =
      Enum.reduce(runs, {state, touched}, fn {key, generation, outcome, dependencies, tables},
                                             {state, touched} ->
        case state.entries[key] do
          # Dropped meanwhile, or made again: that's another query.
          %{generation: ^generation} = entry ->
            entry = finish_run(key, %{entry | tables: tables}, outcome, dependencies)
            state = put_in(state, [:entries, key], entry)
            state = split(state, key, entry, outcome)
            {state, MapSet.union(touched, entry.subs)}

          _ ->
            {state, touched}
        end
      end)

    # New subscribers of results kept, and those whose access changed.
    touched =
      Enum.reduce(state.subs, touched, fn {key, sub}, touched ->
        if sub.sent == nil, do: MapSet.put(touched, key), else: touched
      end)

    {state, sends} = deliver(state, touched)

    for owner <- Enum.uniq(Map.keys(sends) ++ Map.keys(syncs)),
        Map.has_key?(state.owners, owner) do
      send(
        owner,
        {:live_transition,
         %{
           queries: Enum.reverse(Map.get(sends, owner, [])),
           syncs: Map.get(syncs, owner, []),
           from: self()
         }}
      )
    end

    state
    |> unkept()
    |> trim(limit(:workspace_bytes))
    |> report()
    |> idle()
    |> again_if_due()
  end

  # A result too large to keep was sent: what's left is its hash.
  defp unkept(state) do
    entries =
      Map.new(state.entries, fn
        {key, %{status: :ok, result: nil} = entry} -> {key, %{entry | message: nil}}
        other -> other
      end)

    %{state | entries: entries}
  end

  # An entry waiting for its run that now has someone to run as: another transition.
  defp again_if_due(state) do
    runners = runners(state)

    due? =
      Enum.any?(state.entries, fn {key, entry} ->
        MapSet.size(entry.subs) > 0 and (entry.status == :new or entry.stale?) and
          runners[key] != nil
      end)

    if due?, do: %{state | again: true}, else: state
  end

  # What each touched subscriber gets, if it isn't what they have: nothing yet for one whose
  # access isn't checked or whose entry hasn't run.
  defp deliver(state, keys) do
    Enum.reduce(keys, {state, %{}}, fn {owner, id} = key, {state, sends} ->
      with %{} = sub <- state.subs[key],
           {:ok, hash, message} <- message_for(state, sub),
           true <- hash != sub.sent do
        state = put_in(state, [:subs, key, :sent], hash)
        {state, Map.update(sends, owner, [{id, message}], &[{id, message} | &1])}
      else
        _ -> {state, sends}
      end
    end)
  end

  defp message_for(_state, %{access: nil}), do: :wait
  defp message_for(_state, %{allowed?: false}), do: {:ok, forbidden_hash(), {:error, "forbidden"}}

  defp message_for(state, sub) do
    case state.entries[sub.key] do
      %{status: status, hash: hash, message: message}
      when status != :new and hash != nil and message != nil ->
        {:ok, hash, message}

      _ ->
        :wait
    end
  end

  defp forbidden_hash, do: digest({:error, "forbidden"})

  # A shared app entry whose run depended on who calls: it stays its runner's, and everyone
  # else subscribed gets their own, run next.
  defp split(state, {:app, app} = key, entry, {:ok, _result, %{caller?: true}}) do
    runner = runners(state)[key] || entry.user
    own_key = {:app, app, runner.id}
    state = %{state | per_caller: MapSet.put(state.per_caller, app)}
    entries = Map.delete(state.entries, key)
    entry = %{entry | user: runner}

    {mine, others} =
      Enum.split_with(entry.subs, fn sub_key -> state.subs[sub_key].user.id == runner.id end)

    state = %{
      state
      | entries: Map.put(entries, own_key, %{entry | subs: MapSet.new(mine)}),
        subs: Enum.reduce(mine, state.subs, &put_in(&2, [&1, :key], own_key))
    }

    state =
      Enum.reduce(others, state, fn {owner, id} = sub_key, state ->
        sub = state.subs[sub_key]
        state |> drop([sub_key]) |> subscribe(owner, id, sub.user, sub.query, sub.sent)
      end)

    if others == [], do: state, else: %{state | again: true}
  end

  defp split(state, _key, _entry, _outcome), do: state

  # The entry after a run, with the message its subscribers get. A shared app entry its runner
  # may not use runs again, as someone else.
  defp finish_run({:app, _app}, entry, :forbidden, _dependencies),
    do: %{entry | status: :new, message: nil, hash: nil, stale?: false}

  defp finish_run(_key, entry, {:ok, result, read}, dependencies) do
    {result, query} = pin(entry.query, result)
    hash = digest(if(is_map(result), do: Map.delete(result, :syncedAt), else: result))
    bytes = :erlang.external_size(result)
    keep? = bytes <= div(limit(:workspace_bytes), 4)

    %{
      entry
      | query: query,
        status: :ok,
        read: read,
        dependencies: dependencies,
        tables: read_tables(read),
        result: if(keep?, do: result),
        hash: hash,
        bytes: if(keep?, do: bytes, else: 0),
        used_at: now(),
        stale?: false,
        volatile?: Map.get(read, :volatile?, false)
    }
    # A result too large to keep is still sent, once (`unkept/1`).
    |> Map.put(:message, {:ok, result})
  end

  defp finish_run(_key, entry, failure, dependencies) do
    reason =
      case failure do
        :forbidden -> "forbidden"
        {:error, message} -> message
      end

    %{
      entry
      | status: :failed,
        read: nil,
        dependencies: dependencies,
        result: nil,
        message: {:error, reason},
        hash: digest({:error, reason}),
        bytes: 0,
        stale?: false
    }
  end

  defp drop_result(entry),
    do: %{entry | result: nil, message: nil, hash: nil, bytes: 0, stale?: true}

  defp digest(term), do: :crypto.hash(:sha256, :erlang.term_to_binary(term, [:deterministic]))

  # A pinned page's first run with rows after it fixes its end there (`Backend.LiveQueries`).
  # Without rows after it, the last page: it gets no end (`openEnd`) and takes what comes after.
  # A view of an app has its page's options in `options`.
  defp pin(%{app: %{options: options} = app} = query, result) do
    {result, %{params: options}} = pin(%{params: options}, result)
    {result, %{query | app: %{app | options: options}}}
  end

  defp pin(%{params: %{"pin" => true} = params} = query, %{page: page} = result)
       when not is_map_key(params, "endCursor") and not is_map_key(params, "openEnd") do
    case page do
      %{hasMore: true, nextCursor: cursor} when is_binary(cursor) ->
        {%{result | page: Map.put(page, :endCursor, cursor)},
         %{query | params: Map.put(params, "endCursor", cursor)}}

      %{hasMore: false} ->
        {%{result | page: Map.put(page, :openEnd, true)},
         %{query | params: Map.put(params, "openEnd", true)}}

      _ ->
        {result, query}
    end
  end

  defp pin(%{params: %{"openEnd" => true}} = query, %{page: page} = result),
    do: {%{result | page: Map.put(page, :openEnd, true)}, query}

  defp pin(query, result), do: {result, query}

  ## Memory

  # At most `bytes` of results: the least recently used dropped first, kept ones before those
  # subscribed to.
  defp trim(state, bytes) do
    total = Enum.reduce(state.entries, 0, fn {_key, entry}, total -> total + entry.bytes end)

    if total <= bytes do
      %{state | bytes: total}
    else
      {entries, total} =
        state.entries
        |> Enum.filter(fn {_key, entry} -> entry.bytes > 0 end)
        |> Enum.sort_by(fn {_key, entry} -> {MapSet.size(entry.subs) > 0, entry.used_at} end)
        |> Enum.reduce_while({state.entries, total}, fn {key, entry}, {entries, total} ->
          if total <= bytes do
            {:halt, {entries, total}}
          else
            # Its hash stays: who has it is told only of what differs.
            dropped = %{entry | result: nil, message: nil, bytes: 0}
            {:cont, {Map.put(entries, key, dropped), total - entry.bytes}}
          end
        end)

      %{state | entries: entries, bytes: total}
    end
  end

  # Entries without subscribers unused for long are forgotten.
  defp forget_kept(state) do
    cutoff = now() - @kept_for

    entries =
      Map.filter(state.entries, fn {_key, entry} ->
        MapSet.size(entry.subs) > 0 or entry.used_at > cutoff
      end)

    %{state | entries: entries} |> trim(limit(:workspace_bytes)) |> unwatch()
  end

  defp report(state) do
    Placement.report(self(), state.workspace_id, state.bytes, state.moved_at)
    state
  end

  @doc false
  def limit(key), do: Placement.limit(key)

  defp now, do: System.monotonic_time(:millisecond)

  ## Owners

  # An owner is told which server has its queries, so it subscribes them again if it stops.
  defp watch_owner(state, owner) do
    if Map.has_key?(state.owners, owner) do
      state
    else
      send(owner, {:live_queries_owner, state.workspace_id, self()})
      put_in(state, [:owners, owner], Process.monitor(owner))
    end
  end

  defp drop(state, keys) do
    state =
      Enum.reduce(keys, state, fn key, state ->
        case Map.pop(state.subs, key) do
          {nil, _subs} ->
            state

          {sub, subs} ->
            entries =
              case state.entries[sub.key] do
                nil ->
                  state.entries

                entry ->
                  entry = %{entry | subs: MapSet.delete(entry.subs, key), used_at: now()}

                  # Without a result to keep, it's gone with its last subscriber.
                  if MapSet.size(entry.subs) == 0 and entry.result == nil,
                    do: Map.delete(state.entries, sub.key),
                    else: Map.put(state.entries, sub.key, entry)
              end

            %{state | subs: subs, entries: entries}
        end
      end)

    state |> unwatch() |> idle()
  end

  # Only the tables of its entries are watched.
  defp unwatch(state) do
    tables =
      for {_key, entry} <- state.entries,
          table <- entry.tables,
          into: MapSet.new(),
          do: table

    %{
      state
      | cursors: Map.filter(state.cursors, fn {table, _} -> MapSet.member?(tables, table) end)
    }
  end

  defp idle(state) do
    if map_size(state.subs) == 0 and map_size(state.syncs) == 0,
      do: %{state | idle_since: state.idle_since || now()},
      else: %{state | idle_since: nil}
  end
end
