defmodule Backend.Operations do
  import Ecto.Query
  require Logger

  alias Backend.{Activities, Events, Limits, PageSync, Realtime, Repo, Usage}
  alias Backend.Blocks.{Block, Store}
  alias Backend.Operations.{Operation, Transaction}
  alias Backend.Usage.{Tracker, WorkspaceStateError}

  @touched_table_ids_key {__MODULE__, :touched_table_ids}

  def track_table_change(table_id) when is_binary(table_id) do
    case Process.get(@touched_table_ids_key) do
      %MapSet{} = ids -> Process.put(@touched_table_ids_key, MapSet.put(ids, table_id))
      nil -> :ok
    end

    :ok
  end

  def record_transaction!(workspace_id, user_id, operations) do
    transaction =
      Repo.insert!(
        Transaction.changeset(%Transaction{}, %{
          workspace_id: workspace_id,
          actor_id: user_id,
          request_id: Ecto.UUID.generate(),
          client_commit_time_ms: System.system_time(:millisecond)
        })
      )

    operations
    |> Enum.with_index()
    |> Enum.each(fn {operation, index} ->
      operation
      |> Map.put(:transaction_id, transaction.id)
      |> Map.put(:index, index)
      |> then(&Operation.changeset(%Operation{}, &1))
      |> Repo.insert!()
    end)

    transaction
  end

  @doc """
  Canonicalizes every UUID string in a transaction payload (`pointer`, `args`, `properties`,
  and nested ID lists) once so authorization and application always compare identical lowercase
  UUIDs. Non-UUID strings are left intact for downstream validation.
  """
  def normalize_payload(payload) when is_map(payload) do
    case Map.get(payload, "transactions") do
      transactions when is_list(transactions) ->
        Map.put(payload, "transactions", Enum.map(transactions, &normalize_transaction/1))

      _ ->
        payload
    end
  end

  def normalize_payload(payload), do: payload

  @doc false
  def normalize_transaction(%{"operations" => ops} = tx) when is_list(ops) do
    Map.put(tx, "operations", Enum.map(ops, &normalize_operation/1))
  end

  def normalize_transaction(tx), do: tx

  @doc false
  def normalize_operation(operation) when is_map(operation) do
    operation
    |> update_if_map("pointer", &normalize_uuid_keys(&1, ~w(id workspaceId)))
    |> update_if_map("args", &normalize_operation_args/1)
  end

  def normalize_operation(operation), do: operation

  @arg_uuid_keys ~w(
    id parent_id parentId space_id tableId rowId sourceRowId targetRowId beforeRowId viewId
    sourceTableId targetTableId fieldId pageBlockId taskSourceId afterId beforeId
  )
  @property_uuid_keys ~w(appId tableBlockId fileAssetId)

  defp normalize_operation_args(args) do
    args
    |> normalize_uuid_keys(@arg_uuid_keys)
    |> update_if_list("ids", &normalize_uuid_value/1)
    |> update_if_list("children", &normalize_uuid_value/1)
    |> update_if_list("value", &normalize_uuid_value/1)
    |> update_if_map("properties", &normalize_properties_uuids/1)
  end

  defp normalize_properties_uuids(props) do
    props
    |> normalize_uuid_keys(@property_uuid_keys)
    |> update_if_list("tables", fn
      %{"tableId" => id} = entry -> Map.put(entry, "tableId", normalize_uuid_value(id))
      other -> other
    end)
  end

  defp normalize_uuid_keys(map, keys) do
    Enum.reduce(keys, map, fn key, acc ->
      case Map.fetch(acc, key) do
        {:ok, value} when is_binary(value) -> Map.put(acc, key, normalize_uuid_value(value))
        _ -> acc
      end
    end)
  end

  defp update_if_map(map, key, fun) do
    case Map.fetch(map, key) do
      {:ok, value} when is_map(value) -> Map.put(map, key, fun.(value))
      _ -> map
    end
  end

  defp update_if_list(map, key, fun) do
    case Map.fetch(map, key) do
      {:ok, value} when is_list(value) -> Map.put(map, key, Enum.map(value, fun))
      _ -> map
    end
  end

  defp normalize_uuid_value(value) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> uuid
      :error -> value
    end
  end

  defp normalize_uuid_value(value), do: value

  @doc """
  Applies the payload's transactions by `actor`, each once per client transaction id, returning
  `{:ok, transactions}` or `{:error, {:forbidden, requirement}}`.

  When `:authorize` is given a list of users, every transaction that is actually applied is
  authorized inside the same database transaction (after `lock_client_transaction!` and the
  `existing_transaction` check) against the live database state, and verified post-apply before
  committing. Any refusal rolls back the entire batch.

  `log: false`, for an app function's writes: no `transactions` or `operations` records. They
  let a client resend what it queued offline without it being applied twice, and keep text
  updates for other open pages; a function runs once, on the server, and writes only rows.
  The event that delivers the change (`transaction.committed`) and the history stay.
  """
  def submit(payload, actor, opts \\ []) do
    payload = normalize_payload(payload)
    log? = Keyword.get(opts, :log, true)
    trigger_depth = Keyword.get(opts, :trigger_depth, 0)
    authorizers = Keyword.get(opts, :authorize, [])
    authz_opts = Keyword.take(opts, [:reuse_access])
    workspace_id = fetch!(payload, "workspaceId")

    workspace =
      if authorizers != [] do
        Keyword.get(opts, :workspace) || Backend.Workspaces.get_workspace!(workspace_id)
      end

    case authorize_workspace_access(authorizers, workspace) do
      {:error, _} = error ->
        error

      :ok ->
        do_submit(
          payload,
          actor,
          workspace_id,
          workspace,
          {authorizers, authz_opts},
          log?,
          trigger_depth
        )
    end
  end

  @doc """
  Same as `submit/3`, returning the applied transactions directly or raising on error.
  """
  def submit!(payload, actor, opts \\ []) do
    case submit(payload, actor, opts) do
      {:ok, transactions} -> transactions
      {:error, reason} -> raise(inspect(reason))
    end
  end

  defp authorize_workspace_access([], _workspace), do: :ok

  defp authorize_workspace_access(authorizers, workspace) do
    Enum.reduce_while(authorizers, :ok, fn authorizer, :ok ->
      if Backend.Authz.can?(authorizer, :view, workspace) do
        {:cont, :ok}
      else
        {:halt,
         {:error,
          {:forbidden, %{scopeType: "workspace", scopeId: workspace.id, capability: "view"}}}}
      end
    end)
  end

  defp do_submit(
         payload,
         actor,
         workspace_id,
         workspace,
         {authorizers, authz_opts},
         log?,
         trigger_depth
       ) do
    actor_id = actor.id
    actor_account_type = Map.get(actor, :account_type)
    request_id = fetch!(payload, "requestId")
    device_id = fetch!(payload, "deviceId")
    transactions = fetch!(payload, "transactions")

    all_ops = Enum.flat_map(transactions, &(Map.get(&1, "operations") || []))
    write_batch? = required_action(payload) == :write

    {delta_bytes, delta_category, target_space_id} =
      if write_batch? do
        {delta, cat} = Usage.estimate_operations_delta(all_ops)
        space_id = resolve_operations_space_id(workspace_id, all_ops)
        Usage.check_db_quota!(workspace_id, space_id, delta)
        {delta, cat, space_id}
      else
        if Limits.workspace_state(workspace_id) == "suspended" do
          raise WorkspaceStateError,
            state: "suspended",
            message: "Workspace is currently suspended"
        end

        {0, :pages, nil}
      end

    Events.transaction(fn ->
      cell_snapshot = snapshot_trigger_cell_targets(workspace_id, transactions)

      notification_snapshot =
        Backend.Notifications.Triggers.snapshot_operations(workspace_id, transactions)

      transaction_results =
        transactions
        |> Enum.map_reduce(MapSet.new(), fn transaction_payload, previously_touched_table_ids ->
          client_transaction_id = fetch!(transaction_payload, "clientTransactionId")
          client_created_at = transaction_payload |> fetch!("clientCreatedAt") |> parse_datetime()

          if log?,
            do: lock_client_transaction!(workspace_id, actor_id, device_id, client_transaction_id)

          if existing =
               log? &&
                 existing_transaction(workspace_id, actor_id, device_id, client_transaction_id) do
            {{Repo.preload(existing, :operations), false}, previously_touched_table_ids}
          else
            authorize_transaction_in_tx!(authorizers, workspace, transaction_payload, authz_opts)

            before_state =
              if authorizers != [],
                do: Backend.Authz.snapshot_for_transaction(workspace_id, transaction_payload),
                else: nil

            transaction =
              insert_transaction!(
                workspace_id,
                actor_id,
                request_id,
                device_id,
                client_transaction_id,
                client_created_at,
                transaction_payload,
                log?
              )

            if authorizers != [] do
              verify_post_apply_in_tx!(authorizers, workspace, before_state, transaction_payload)
            end

            touched_table_ids = MapSet.new(transaction.affected_table_ids)

            transaction = %{
              transaction
              | affected_table_ids:
                  MapSet.difference(touched_table_ids, previously_touched_table_ids)
                  |> MapSet.to_list()
            }

            {{transaction, true}, MapSet.union(previously_touched_table_ids, touched_table_ids)}
          end
        end)
        |> elem(0)

      changed_cell_keys = diff_trigger_cell_targets(cell_snapshot)

      notification_diff =
        Backend.Notifications.Triggers.diff_operations(workspace_id, notification_snapshot)

      {transaction_results, changed_cell_keys, notification_diff}
    end)
    |> case do
      {:ok, {transaction_results, changed_cell_keys, notification_diff}} ->
        # Inside a larger transaction (a function's mutation), once that commits.
        new = transaction_results |> Enum.filter(&elem(&1, 1)) |> Enum.map(&elem(&1, 0))

        Events.after_commit(fn ->
          if write_batch? and new != [] and delta_bytes != 0 do
            Tracker.record_db(workspace_id, target_space_id, delta_category, delta_bytes)
          end

          Realtime.broadcast_transactions(new)
          Backend.Search.sync_transactions(new)

          if new != [] do
            Backend.Notifications.Triggers.on_operations_committed(
              workspace_id,
              actor_id,
              notification_diff
            )
          end

          fire_table_triggers(workspace_id, actor_id, new,
            actor_account_type: actor_account_type,
            trigger_depth: trigger_depth,
            changed_cell_keys: changed_cell_keys
          )
        end)

        {:ok, Enum.map(transaction_results, &elem(&1, 0))}

      {:error, {:forbidden, _requirement} = forbidden} ->
        {:error, forbidden}

      {:error, reason} ->
        raise(inspect(reason))
    end
  end

  defp authorize_transaction_in_tx!([], _workspace, _transaction_payload, _opts), do: :ok

  defp authorize_transaction_in_tx!(authorizers, workspace, transaction_payload, opts) do
    Enum.each(authorizers, fn authorizer ->
      case Backend.Authz.authorize_transaction(authorizer, workspace, transaction_payload, opts) do
        :ok -> :ok
        {:error, {:forbidden, _} = forbidden} -> Repo.rollback(forbidden)
      end
    end)
  end

  defp verify_post_apply_in_tx!(authorizers, workspace, before_state, transaction_payload) do
    Enum.each(authorizers, fn authorizer ->
      case Backend.Authz.verify_post_apply(
             authorizer,
             workspace,
             before_state,
             transaction_payload
           ) do
        :ok -> :ok
        {:error, {:forbidden, _} = forbidden} -> Repo.rollback(forbidden)
      end
    end)
  end

  @doc """
  Applies `operations` by `actor` in the current transaction as `submit!/2` does, for what
  follows in it to read them, without what only a committed transaction needs: no transaction,
  operations or event recorded, no history, no access changes noted for clients. For writes
  rolled back once read (`Backend.Functions.Database`); `submit!/2` makes them for real.
  """
  def apply_speculatively!(workspace_id, actor, operations) do
    operations = Enum.map(operations, &normalize_operation/1)

    future_parents =
      operations
      |> Enum.filter(&(Map.get(&1, "command") == "setParent"))
      |> Map.new(fn operation ->
        {get_in(operation, ["pointer", "id"]), get_in(operation, ["args", "parentId"])}
      end)

    PageSync.speculatively(fn ->
      Backend.Tables.tracking_writes(fn ->
        apply_operations!(workspace_id, actor.id, operations, future_parents)
      end)
    end)

    ensure_database_structure!(workspace_id, operations)
    :ok
  end

  @row_commands ~w(createTableRow setTableCell deleteTableRow addTableRelation removeTableRelation)

  # Rows and their cells can't put a block in a database or move a view: what the check looks
  # at (`Backend.Tables.ensure_database_structure!/2`) stays as it was.
  defp ensure_database_structure!(workspace_id, operations) do
    unless Enum.all?(operations, &(&1["command"] in @row_commands)),
      do: Backend.Tables.ensure_database_structure!(workspace_id, operation_block_ids(operations))
  end

  # Each run of rows and cells together (`Backend.Tables.apply_row_batch!/3`), the rest one by
  # one. A run ends before a write to a row it deleted.
  defp apply_operations!(workspace_id, actor_id, operations, future_parents) do
    operations
    |> runs()
    |> Enum.each(fn
      {:batch, run} ->
        Backend.Tables.apply_row_batch!(workspace_id, actor_id, run)

      {:single, operation} ->
        apply_operation!(workspace_id, actor_id, add_future_parent(operation, future_parents))
        touch_block_ancestors!(workspace_id, actor_id, operation)
    end)
  end

  defp runs(operations) do
    {runs, run, _deleted} =
      Enum.reduce(operations, {[], [], MapSet.new()}, fn operation, {runs, run, deleted} ->
        cond do
          not batched?(operation) ->
            {[{:single, operation} | close(run, runs)], [], MapSet.new()}

          MapSet.member?(deleted, operation_row_id(operation)) ->
            {close(run, runs), [operation], deleted_by(operation, MapSet.new())}

          true ->
            {runs, [operation | run], deleted_by(operation, deleted)}
        end
      end)

    Enum.reverse(close(run, runs))
  end

  defp close([], runs), do: runs
  defp close(run, runs), do: [{:batch, Enum.reverse(run)} | runs]

  @batched_commands ~w(createTableRow setTableCell deleteTableRow)

  defp batched?(%{"command" => command, "args" => %{"tableId" => table_id}})
       when command in @batched_commands and is_binary(table_id),
       do: true

  defp batched?(_operation), do: false

  defp operation_row_id(%{"command" => "setTableCell", "args" => args}), do: args["rowId"]
  defp operation_row_id(%{"pointer" => %{"id" => id}}), do: id

  defp deleted_by(%{"command" => "deleteTableRow"} = operation, deleted),
    do: MapSet.put(deleted, operation_row_id(operation))

  defp deleted_by(_operation, deleted), do: deleted

  # Rows and cells don't change a table's fields or views: what they look up of them is looked
  # up once (`Backend.Tables.remembered/2`). Anything else may change them.
  defp apply_operation!(workspace_id, actor_id, %{"command" => command} = operation)
       when command in @row_commands,
       do: Backend.Operations.Apply.apply!(workspace_id, actor_id, operation)

  defp apply_operation!(workspace_id, actor_id, operation) do
    Backend.Tables.forget_definitions()
    result = Backend.Operations.Apply.apply!(workspace_id, actor_id, operation)
    Backend.Tables.forget_definitions()
    result
  end

  def required_action(payload) do
    payload
    |> fetch!("transactions")
    |> Enum.flat_map(&fetch!(&1, "operations"))
    |> Enum.all?(&(fetch!(&1, "command") == "pageOpened"))
    |> case do
      true -> :read
      false -> :write
    end
  end

  defp insert_transaction!(
         workspace_id,
         actor_id,
         request_id,
         device_id,
         client_transaction_id,
         client_created_at,
         transaction_payload,
         log?
       ) do
    with_table_change_tracking(fn ->
      changeset =
        Transaction.changeset(%Transaction{}, %{
          workspace_id: workspace_id,
          actor_id: actor_id,
          request_id: request_id,
          device_id: device_id,
          client_transaction_id: client_transaction_id,
          client_commit_time_ms: Map.get(transaction_payload, "clientCommitTimeMs"),
          client_created_at: client_created_at
        })

      transaction =
        if log?,
          do: Repo.insert!(changeset),
          else:
            changeset
            |> Ecto.Changeset.apply_action!(:insert)
            |> Map.merge(%{id: Ecto.UUID.generate(), inserted_at: DateTime.utc_now()})

      operations = fetch!(transaction_payload, "operations")

      future_parents =
        operations
        |> Enum.filter(&(Map.get(&1, "command") == "setParent"))
        |> Map.new(fn operation ->
          {get_in(operation, ["pointer", "id"]), get_in(operation, ["args", "parentId"])}
        end)

      {records, writes} =
        PageSync.changing_access(workspace_id, moved_blocks(workspace_id, operations), fn ->
          Store.recording(fn ->
            Backend.Tables.tracking_writes(fn ->
              apply_operations!(workspace_id, actor_id, operations, future_parents)

              operations
              |> Enum.with_index()
              |> Enum.map(fn {operation_payload, index} ->
                %{
                  transaction_id: transaction.id,
                  index: index,
                  command: fetch!(operation_payload, "command"),
                  pointer: fetch!(operation_payload, "pointer"),
                  path: Map.get(operation_payload, "path", []),
                  args: Map.get(operation_payload, "args", %{})
                }
              end)
            end)
          end)
        end)

      # In few statements, each under PostgreSQL's limit of bound values (six per record).
      recorded =
        if log?,
          do:
            records
            |> Enum.chunk_every(5_000)
            |> Enum.flat_map(&elem(Repo.insert_all(Operation, &1, returning: true), 1)),
          else: Enum.map(records, &struct(Operation, &1))

      ensure_database_structure!(workspace_id, operations)

      # Rows and cells don't write their table's block: the tables they wrote are tracked.
      changed_tables =
        if Enum.all?(operations, &(&1["command"] in @row_commands)),
          do: [],
          else: Backend.Tables.changed_table_ids_in_current_transaction(workspace_id)

      affected_table_ids =
        changed_tables
        |> Enum.concat(Process.get(@touched_table_ids_key, MapSet.new()))
        |> Enum.uniq()

      transaction =
        transaction
        |> Map.put(:operations, Enum.sort_by(recorded, & &1.index))
        |> Map.put(:affected_table_ids, affected_table_ids)

      Events.append!(workspace_id, "transaction.committed",
        actor_id: actor_id,
        subject_type: "transaction",
        subject_id: transaction.id,
        data: %{
          "transactionId" => transaction.id,
          "clientTransactionId" => transaction.client_transaction_id,
          "blockIds" => transaction_event_block_ids(transaction.operations),
          "contentChanged" => Enum.any?(transaction.operations, &content_operation?/1),
          "textOnly" => Enum.all?(transaction.operations, &(&1.command == "textUpdate")),
          "sectionsChanged" => Enum.any?(transaction.operations, &sections_operation?/1)
        }
      )

      Activities.record!(workspace_id, actor_id, writes)
      # The log is for saving and delivering changes (history is in `Backend.Activities`), so
      # each commit removes a bounded number of transactions older than a few days.
      retention_days = Application.get_env(:backend, :transaction_log_retention_days, 7)
      Activities.trim!(workspace_id, DateTime.add(DateTime.utc_now(), -retention_days, :day))
      transaction
    end)
  end

  # Blocks the operations may move: a page moved under another (or detached to space root)
  # changes who can see it and the pages below it.
  defp moved_blocks(workspace_id, operations) do
    created_ids =
      for %{"command" => "set", "args" => %{"id" => id}} <- operations,
          is_binary(id),
          into: MapSet.new(),
          do: id

    deleted_ids =
      for %{"command" => "update", "pointer" => %{"id" => id}, "args" => %{"alive" => false}} <-
            operations,
          is_binary(id),
          into: MapSet.new(),
          do: id

    direct_ids =
      operations
      |> Enum.flat_map(fn operation ->
        args = Map.get(operation, "args") || %{}

        cond do
          operation["command"] == "setParent" ->
            [get_in(operation, ["pointer", "id"])]

          Map.has_key?(args, "parent_id") or Map.has_key?(args, "parentId") ->
            [args["id"] || get_in(operation, ["pointer", "id"])]

          true ->
            []
        end
      end)
      |> Enum.filter(&(is_binary(&1) and match?({:ok, _}, Ecto.UUID.cast(&1))))

    # List commands can also reparent or detach existing blocks. Only include blocks whose
    # parent is actually changing so ordinary creates, deletes, and same-parent reorders
    # never take the workspace access lock.
    list_candidates =
      operations
      |> Enum.flat_map(fn
        %{"command" => cmd, "pointer" => %{"id" => parent_id}, "args" => %{"id" => child_id}}
        when cmd in ["listAfter", "listBefore"] ->
          if is_binary(child_id) and not MapSet.member?(created_ids, child_id),
            do: [{child_id, parent_id, :reparent}],
            else: []

        %{"command" => "insertChildrenAfter", "pointer" => %{"id" => parent_id}, "args" => args} ->
          for child_id <- List.wrap(args["ids"]),
              is_binary(child_id) and not MapSet.member?(created_ids, child_id),
              do: {child_id, parent_id, :reparent}

        %{
          "command" => "listRemove",
          "pointer" => %{"id" => parent_id},
          "args" => %{"id" => child_id}
        } ->
          if is_binary(child_id) and not MapSet.member?(deleted_ids, child_id),
            do: [{child_id, parent_id, :detach}],
            else: []

        _ ->
          []
      end)
      |> Enum.filter(fn {id, _p, _kind} -> match?({:ok, _}, Ecto.UUID.cast(id)) end)

    list_moved_ids =
      if list_candidates == [] do
        []
      else
        candidate_ids = list_candidates |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

        existing_parents =
          from(b in Block,
            where: b.workspace_id == ^workspace_id and b.id in ^candidate_ids and b.alive == true,
            select: {b.id, b.parent_id}
          )
          |> Repo.all()
          |> Map.new()

        for {child_id, op_parent_id, kind} <- list_candidates,
            {:ok, current_parent} <- [Map.fetch(existing_parents, child_id)],
            (kind == :reparent and current_parent != op_parent_id) or
              (kind == :detach and current_parent == op_parent_id),
            do: child_id
      end

    (direct_ids ++ list_moved_ids)
    |> Enum.uniq()
    |> Enum.map(&{:resource, &1})
  end

  defp operation_block_ids(operations) do
    operations
    |> Enum.flat_map(
      &[
        get_in(&1, ["pointer", "id"]),
        get_in(&1, ["args", "id"]) | List.wrap(get_in(&1, ["args", "ids"]))
      ]
    )
    |> Enum.filter(&(is_binary(&1) and match?({:ok, _}, Ecto.UUID.cast(&1))))
    |> Enum.uniq()
  end

  defp add_future_parent(%{"command" => "set"} = operation, future_parents) do
    block_id = get_in(operation, ["args", "id"])

    case Map.get(future_parents, block_id) do
      nil -> operation
      parent_id -> put_in(operation, ["args", "parent_id"], parent_id)
    end
  end

  defp add_future_parent(operation, _future_parents), do: operation

  defp with_table_change_tracking(fun) do
    previous = Process.get(@touched_table_ids_key)
    Process.put(@touched_table_ids_key, MapSet.new())

    try do
      fun.()
    after
      if previous,
        do: Process.put(@touched_table_ids_key, previous),
        else: Process.delete(@touched_table_ids_key)
    end
  end

  defp existing_transaction(_workspace_id, _actor_id, _device_id, nil), do: nil
  defp existing_transaction(_workspace_id, _actor_id, nil, _client_transaction_id), do: nil

  defp existing_transaction(workspace_id, actor_id, device_id, client_transaction_id) do
    Repo.one(
      from t in Transaction,
        where:
          t.workspace_id == ^workspace_id and t.actor_id == ^actor_id and
            t.device_id == ^device_id and t.client_transaction_id == ^client_transaction_id,
        limit: 1
    )
  end

  defp lock_client_transaction!(_workspace_id, _actor_id, _device_id, nil), do: :ok
  defp lock_client_transaction!(_workspace_id, _actor_id, nil, _client_transaction_id), do: :ok

  defp lock_client_transaction!(workspace_id, actor_id, device_id, client_transaction_id) do
    key = Enum.join([workspace_id, actor_id, device_id, client_transaction_id], ":")
    Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [key])
    :ok
  end

  defp touch_block_ancestors!(workspace_id, actor_id, operation) do
    if operation["command"] in [
         "set",
         "update",
         "setParent",
         "listAfter",
         "listBefore",
         "listRemove",
         "insertChildrenAfter",
         "textUpdate"
       ] do
      pointer = Map.get(operation, "pointer", %{})
      args = Map.get(operation, "args", %{})

      argument_ids =
        case operation["command"] do
          "set" -> [args["id"]]
          command when command in ["listAfter", "listBefore", "listRemove"] -> [args["id"]]
          "insertChildrenAfter" -> args["ids"] || []
          _ -> []
        end

      block_ids =
        [pointer["id"], argument_ids]
        |> List.flatten()
        |> Enum.filter(fn id -> is_binary(id) and match?({:ok, _}, Ecto.UUID.cast(id)) end)
        |> Enum.uniq()

      Backend.Tables.touch_for_block_changes!(workspace_id, actor_id, block_ids)
    end

    :ok
  end

  defp transaction_event_block_ids(operations) do
    operations
    |> Enum.flat_map(fn operation ->
      pointer = operation.pointer || %{}
      args = operation.args || %{}

      pointer_ids = if pointer["table"] == "block", do: [pointer["id"]], else: []

      command_ids =
        case operation.command do
          "set" -> [args["id"]]
          command when command in ["listAfter", "listBefore", "listRemove"] -> [args["id"]]
          "insertChildrenAfter" -> args["ids"] || []
          "setParent" -> [args["parentId"], args["parent_id"]]
          _ -> []
        end

      pointer_ids ++
        command_ids ++
        List.wrap(args["tableId"]) ++
        List.wrap(args["rowId"])
    end)
    |> Enum.filter(&(is_binary(&1) and match?({:ok, _}, Ecto.UUID.cast(&1))))
    |> Enum.uniq()
  end

  # Changes the user's own sidebar sections (their items, last opened); the pages in them come
  # with the structure (`Backend.PageSync`).
  defp sections_operation?(operation) do
    command = operation.command || ""
    command == "pageOpened" or String.starts_with?(command, "sidebar")
  end

  defp content_operation?(operation) do
    operation.command != "pageOpened" and
      not String.starts_with?(operation.command || "", "sidebar")
  end

  defp parse_datetime(nil), do: nil

  defp parse_datetime(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> datetime
      {:error, _reason} -> raise ArgumentError, "invalid clientCreatedAt #{inspect(value)}"
    end
  end

  defp fetch!(map, key) do
    Map.fetch!(map, key)
  rescue
    KeyError -> raise ArgumentError, "missing required field #{key}"
  end

  defp resolve_operations_space_id(workspace_id, ops) do
    explicit_space =
      Enum.find_value(ops, fn op ->
        args = Map.get(op, "args") || %{}
        sid = args["spaceId"] || args["space_id"]
        if is_binary(sid) and match?({:ok, _}, Ecto.UUID.cast(sid)), do: sid, else: nil
      end)

    if explicit_space do
      explicit_space
    else
      candidate_ids =
        ops
        |> Enum.flat_map(fn op ->
          args = Map.get(op, "args") || %{}
          pointer = Map.get(op, "pointer") || %{}
          [args["tableId"], args["parentId"], args["parent_id"], pointer["id"], args["id"]]
        end)
        |> Enum.filter(&(is_binary(&1) and match?({:ok, _}, Ecto.UUID.cast(&1))))
        |> Enum.uniq()
        |> Enum.take(5)

      if candidate_ids == [] do
        nil
      else
        Repo.one(
          from b in Block,
            where:
              b.workspace_id == ^workspace_id and b.id in ^candidate_ids and
                not is_nil(b.space_id),
            select: b.space_id,
            limit: 1
        )
      end
    end
  end

  defp snapshot_trigger_cell_targets(workspace_id, transactions) do
    ops = Enum.flat_map(transactions, &(Map.get(&1, "operations") || []))

    created_row_ids =
      ops
      |> Enum.filter(&(Map.get(&1, "command") == "createTableRow"))
      |> Enum.map(&get_in(&1, ["pointer", "id"]))
      |> Enum.filter(&is_binary/1)
      |> MapSet.new()

    targets =
      ops
      |> Enum.filter(&(Map.get(&1, "command") == "setTableCell"))
      |> Enum.flat_map(fn op ->
        args = Map.get(op, "args") || %{}
        table_id = args["tableId"]
        row_id = args["rowId"]
        field_id = args["fieldId"]

        if is_binary(table_id) and is_binary(row_id) and is_binary(field_id) and
             not MapSet.member?(created_row_ids, row_id) do
          [{table_id, row_id, field_id}]
        else
          []
        end
      end)
      |> Enum.uniq()

    table_ids = targets |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

    if targets != [] and Backend.Agents.Triggers.has_update_triggers?(workspace_id, table_ids) do
      row_ids = targets |> Enum.map(&elem(&1, 1)) |> Enum.uniq()
      field_ids = targets |> Enum.map(&elem(&1, 2)) |> Enum.uniq()

      before_rows = load_row_snapshots(row_ids)

      title_field_ids =
        Repo.all(
          from f in Backend.Tables.Field,
            where: f.id in ^field_ids and f.type == :title,
            select: f.id
        )
        |> MapSet.new()

      %{
        targets: targets,
        row_ids: row_ids,
        before_rows: before_rows,
        title_field_ids: title_field_ids
      }
    else
      :none
    end
  end

  defp diff_trigger_cell_targets(:none), do: :none

  defp diff_trigger_cell_targets(%{
         targets: targets,
         row_ids: row_ids,
         before_rows: before_rows,
         title_field_ids: title_field_ids
       }) do
    after_rows = load_row_snapshots(row_ids)

    Enum.reduce(targets, MapSet.new(), fn {_table_id, row_id, field_id}, acc ->
      {before_title, before_cells} = Map.get(before_rows, row_id, {nil, %{}})
      {after_title, after_cells} = Map.get(after_rows, row_id, {nil, %{}})

      changed? =
        if MapSet.member?(title_field_ids, field_id) do
          before_title != after_title
        else
          Map.get(before_cells || %{}, field_id) != Map.get(after_cells || %{}, field_id)
        end

      if changed?, do: MapSet.put(acc, {row_id, field_id}), else: acc
    end)
  end

  defp load_row_snapshots(row_ids) do
    Repo.all(
      from r in Backend.Tables.Row,
        where: r.id in ^row_ids,
        select: {r.id, {r.title, r.cell_values}}
    )
    |> Map.new()
  end

  defp fire_table_triggers(_workspace_id, _actor_id, [], _opts), do: :ok

  defp fire_table_triggers(workspace_id, actor_id, transactions, opts) do
    ops = Enum.flat_map(transactions, &(&1.operations || []))
    changed_cell_keys = Keyword.get(opts, :changed_cell_keys, :none)

    trigger_opts =
      opts
      |> Keyword.take([:actor_account_type, :trigger_depth])

    created =
      ops
      |> Enum.filter(&(&1.command == "createTableRow"))
      |> Enum.map(fn op -> {op.args["tableId"], op.pointer["id"]} end)
      |> Enum.filter(fn {table_id, row_id} -> is_binary(table_id) and is_binary(row_id) end)
      |> Enum.uniq()

    created_row_ids = MapSet.new(created, &elem(&1, 1))

    updated =
      if changed_cell_keys == :none do
        %{}
      else
        ops
        |> Enum.filter(&(&1.command == "setTableCell"))
        |> Enum.reduce(%{}, fn op, acc ->
          table_id = op.args["tableId"]
          row_id = op.args["rowId"]
          field_id = op.args["fieldId"]

          if is_binary(table_id) and is_binary(row_id) and is_binary(field_id) and
               not MapSet.member?(created_row_ids, row_id) and
               MapSet.member?(changed_cell_keys, {row_id, field_id}) do
            Map.put(acc, {table_id, row_id, field_id}, op.args["value"])
          else
            acc
          end
        end)
      end

    # An import creates thousands of rows, mostly in tables without a trigger.
    triggered_tables =
      Backend.Agents.Triggers.tables_with_row_created_triggers(
        workspace_id,
        created |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
      )

    for {table_id, row_id} <- created, MapSet.member?(triggered_tables, table_id) do
      try do
        Backend.Agents.Triggers.fire_table_row_created(
          workspace_id,
          actor_id,
          table_id,
          row_id,
          nil,
          trigger_opts
        )
      rescue
        error ->
          Logger.warning(
            "Agent trigger fire_table_row_created failed: #{Exception.message(error)}"
          )
      end
    end

    for {{table_id, row_id, field_id}, value} <- updated do
      try do
        Backend.Agents.Triggers.fire_table_row_updated(
          workspace_id,
          actor_id,
          table_id,
          row_id,
          field_id,
          value,
          trigger_opts
        )
      rescue
        error ->
          Logger.warning(
            "Agent trigger fire_table_row_updated failed: #{Exception.message(error)}"
          )
      end
    end

    :ok
  end
end
