defmodule Backend.Usage do
  @moduledoc """
  Size-based workspace storage tracking, per-space breakdown, exact hourly reconciliation,
  and quota / workspace-state enforcement.
  """

  import Ecto.Query

  alias Backend.Accounts.WorkspaceUser
  alias Backend.Files.{FileAsset, Storage}
  alias Backend.Permissions.Space
  alias Backend.Usage.{QuotaExceededError, Tracker, WorkspaceSpaceUsage, WorkspaceStateError, WorkspaceUsage}
  alias Backend.Workspaces.Workspace
  alias Backend.{Authz, Events, Limits, Repo}

  @top_shared_limit 30
  @top_shared_files_limit 20

  ## Read APIs (O(1) materialized snapshot + ETS delta overlay)

  @doc "Lightweight summary for `/api/bootstrap` and quota checks."
  def summary(workspace_id) when is_binary(workspace_id) do
    %{limits: limits, state: state} = Limits.fetch(workspace_id)
    usage = Repo.get(WorkspaceUsage, workspace_id)
    deltas = Tracker.workspace_deltas(workspace_id)

    db_bytes = max(((usage && usage.db_bytes) || 0) + deltas.db_bytes, 0)
    file_bytes = max(((usage && usage.file_bytes) || 0) + deltas.file_bytes, 0)

    %{
      state: state,
      dbBytes: db_bytes,
      fileBytes: file_bytes,
      maxDbBytes: limits.max_db_bytes,
      maxFileBytes: limits.max_file_bytes,
      maxPersonalSpaceDbBytes: limits.max_personal_space_db_bytes,
      maxPersonalSpaceFileBytes: limits.max_personal_space_file_bytes,
      reconciledAt: usage && usage.reconciled_at
    }
  end

  @doc """
  Full Storage & Limits breakdown for the workspace settings UI.

  - Workspace owners (`:manage_workspace`) receive category totals, shared spaces, aggregate
    per-user private space totals (never private page titles), and top shared resources.
  - Regular members receive workspace totals/limits and only their own personal space usage.
  """
  def breakdown(workspace_id, %WorkspaceUser{} = actor) when is_binary(workspace_id) do
    workspace = Repo.get!(Workspace, workspace_id)
    can_manage = Authz.can?(actor, :manage_workspace, workspace)
    usage = Repo.get(WorkspaceUsage, workspace_id) || reconcile_workspace!(workspace_id)
    build_breakdown(workspace_id, usage, can_manage: can_manage, actor_id: actor.id)
  end

  @doc "Full breakdown for the Cell Control API (`/internal/cell/v1/workspaces/:id/usage`)."
  def breakdown_for_control_plane(workspace_id, opts \\ []) when is_binary(workspace_id) do
    _workspace = Repo.get!(Workspace, workspace_id)

    usage =
      if Keyword.get(opts, :reconcile, false) do
        reconcile_workspace!(workspace_id)
      else
        Repo.get(WorkspaceUsage, workspace_id) || reconcile_workspace!(workspace_id)
      end

    build_breakdown(workspace_id, usage, can_manage: true, actor_id: nil)
  end

  ## Quota & Workspace State Enforcement

  @doc "Ensures the workspace is in `active` state (not `read_only` or `suspended`)."
  def check_workspace_writable!(workspace_id) when is_binary(workspace_id) do
    case Limits.workspace_state(workspace_id) do
      "active" ->
        :ok

      "read_only" ->
        raise WorkspaceStateError,
          state: "read_only",
          message: "Workspace is currently read-only"

      "suspended" ->
        raise WorkspaceStateError,
          state: "suspended",
          message: "Workspace is currently suspended"
    end
  end

  @doc """
  Checks database storage quotas for a write of `incoming_bytes`.

  - Always blocks writes when the workspace is `read_only` or `suspended`.
  - When `incoming_bytes <= 0` (deletes or shrinking edits), quota checks are bypassed so users
    can always free space to get back under quota.
  """
  def check_db_quota!(workspace_id, space_id, incoming_bytes)
      when is_binary(workspace_id) and is_integer(incoming_bytes) do
    check_workspace_writable!(workspace_id)

    if incoming_bytes <= 0 do
      :ok
    else
      %{limits: limits} = Limits.fetch(workspace_id)

      if is_integer(limits.max_db_bytes) do
        used = current_db_bytes(workspace_id)

        if used + incoming_bytes > limits.max_db_bytes do
          raise QuotaExceededError,
            code: "db_quota_exceeded",
            message: "Workspace database storage quota exceeded",
            used_bytes: used,
            limit_bytes: limits.max_db_bytes
        end
      end

      if is_binary(space_id) and is_integer(limits.max_personal_space_db_bytes) and
           personal_space?(workspace_id, space_id) do
        used = current_space_db_bytes(workspace_id, space_id)

        if used + incoming_bytes > limits.max_personal_space_db_bytes do
          raise QuotaExceededError,
            code: "personal_space_db_quota_exceeded",
            message: "Personal space database storage quota exceeded",
            used_bytes: used,
            limit_bytes: limits.max_personal_space_db_bytes
        end
      end

      :ok
    end
  end

  @doc """
  Checks upload size against workspace limit (or legacy `Backend.Files.Storage` test config).
  """
  def check_upload_size(_workspace_id, 0), do: {:error, :empty_file}

  def check_upload_size(workspace_id, byte_size)
      when is_binary(workspace_id) and is_integer(byte_size) and byte_size > 0 do
    %{limits: limits, overrides: overrides} = Limits.fetch(workspace_id)

    max_bytes =
      if Map.has_key?(overrides, :max_upload_bytes) do
        limits.max_upload_bytes
      else
        Storage.max_upload_bytes()
      end

    cond do
      is_nil(max_bytes) -> :ok
      byte_size <= max_bytes -> :ok
      true -> {:error, :file_too_large}
    end
  end

  @doc """
  Checks file storage quotas (workspace-wide, per-app, and per-personal-space) plus workspace
  operational state. Returns `:ok` or an error tuple.
  """
  def check_file_quota(workspace_id, space_id, user, incoming_bytes)
      when is_binary(workspace_id) and is_integer(incoming_bytes) do
    %{limits: limits, state: state} = Limits.fetch(workspace_id)
    storage_cfg = Application.get_env(:backend, Storage, [])

    workspace_limit =
      case Keyword.fetch(storage_cfg, :max_workspace_bytes) do
        {:ok, legacy} -> legacy
        :error -> limits.max_file_bytes
      end

    app_limit =
      case Keyword.fetch(storage_cfg, :max_app_bytes) do
        {:ok, legacy} -> legacy
        :error -> limits.max_app_file_bytes
      end

    personal_limit = limits.max_personal_space_file_bytes

    cond do
      state == "suspended" ->
        {:error, :workspace_suspended}

      state == "read_only" ->
        {:error, :workspace_read_only}

      is_integer(workspace_limit) and current_file_bytes_exact(workspace_id) + incoming_bytes > workspace_limit ->
        {:error, :workspace_quota_exceeded}

      Map.get(user, :account_type) == "app" and is_integer(app_limit) and
          current_app_file_bytes_exact(workspace_id, user.id) + incoming_bytes > app_limit ->
        {:error, :app_quota_exceeded}

      is_binary(space_id) and is_integer(personal_limit) and personal_space?(workspace_id, space_id) and
          current_space_file_bytes_exact(workspace_id, space_id) + incoming_bytes > personal_limit ->
        {:error, :personal_space_quota_exceeded}

      true ->
        :ok
    end
  end

  ## Reconciliation (Exact SQL single-pass per workspace)

  @doc """
  Reconciles all workspaces that have had events or file uploads since their last reconciliation.
  Idle workspaces are skipped cleanly.
  """
  def reconcile_dirty_workspaces(opts \\ []) do
    force? = Keyword.get(opts, :force, false)

    rows =
      Repo.query!("""
      SELECT
        w.id,
        COALESCE((SELECT MAX(e.sequence) FROM workspace_events e WHERE e.workspace_id = w.id), 0)::bigint AS latest_seq,
        u.reconciled_sequence,
        u.reconciled_at,
        (SELECT MAX(f.inserted_at) FROM file_assets f WHERE f.workspace_id = w.id) AS latest_file_at
      FROM workspaces w
      LEFT JOIN workspace_usage u ON u.workspace_id = w.id
      """).rows

    Enum.reduce(rows, %{reconciled: 0, skipped: 0}, fn [raw_id, latest_seq, rec_seq, rec_at, latest_file_at], acc ->
      workspace_id = Ecto.UUID.load!(raw_id)

      dirty? =
        force? or
          is_nil(rec_at) or
          latest_seq > (rec_seq || 0) or
          after_timestamp?(latest_file_at, rec_at)

      if dirty? do
        reconcile_workspace!(workspace_id)
        %{acc | reconciled: acc.reconciled + 1}
      else
        %{acc | skipped: acc.skipped + 1}
      end
    end)
  end

  @doc """
  Computes exact size-based usage for `workspace_id`, upserts `workspace_usage` and
  `workspace_space_usage`, and clears the ETS delta overlay for that workspace.
  """
  def reconcile_workspace!(workspace_id) when is_binary(workspace_id) do
    {:ok, ws_bin} = Ecto.UUID.dump(workspace_id)
    now = DateTime.utc_now()
    latest_seq = Events.latest_sequence(workspace_id)

    # 1. Blocks grouped by space_id & category (octet_length(text_state) reads TOAST header only).
    # Soft-deleted blocks (alive = false) are broken out into the 'deleted' category so admins
    # can see how much space deleted content occupies.
    block_rows =
      Repo.query!(
        """
        SELECT
          b.space_id,
          CASE
            WHEN b.alive = false THEN 'deleted'
            WHEN b.type IN ('table', 'table_view', 'database_view') THEN 'tables'
            WHEN b.type IN ('app', 'app_embed') THEN 'apps'
            WHEN b.type = 'conversation' THEN 'messages'
            ELSE 'pages'
          END AS category,
          COALESCE(SUM(
            COALESCE(octet_length(b.text), 0)
            + COALESCE(octet_length(b.text_state), 0)
            + COALESCE(octet_length(b.properties::text), 0)
            + COALESCE(octet_length(b.text_spans::text), 0)
            + COALESCE(octet_length(b.text_versions::text), 0)
            + 128
          ), 0)::bigint AS bytes
        FROM blocks b
        WHERE b.workspace_id = $1
        GROUP BY b.space_id, category
        """,
        [ws_bin]
      ).rows

    # 2. Table rows + fields grouped by table's space_id & alive state.
    table_row_sizes =
      Repo.query!(
        """
        SELECT
          t.space_id,
          (r.alive AND t.alive) AS is_live,
          COALESCE(SUM(
            COALESCE(octet_length(r.title), 0)
            + COALESCE(octet_length(r.cell_values::text), 0)
            + COALESCE(octet_length(r.cell_edits::text), 0)
            + COALESCE(octet_length(r.positions::text), 0)
            + 128
          ), 0)::bigint AS bytes
        FROM table_rows r
        JOIN blocks t ON t.id = r.table_id
        WHERE r.workspace_id = $1
        GROUP BY t.space_id, (r.alive AND t.alive)
        """,
        [ws_bin]
      ).rows

    table_field_sizes =
      Repo.query!(
        """
        SELECT
          t.space_id,
          (f.alive AND t.alive) AS is_live,
          COALESCE(SUM(
            COALESCE(octet_length(f.name), 0)
            + COALESCE(octet_length(f.config::text), 0)
            + 96
          ), 0)::bigint AS bytes
        FROM table_fields f
        JOIN blocks t ON t.id = f.table_id
        WHERE f.workspace_id = $1
        GROUP BY t.space_id, (f.alive AND t.alive)
        """,
        [ws_bin]
      ).rows

    # 3. App deployments grouped by app block's space_id & alive state.
    app_deployment_sizes =
      Repo.query!(
        """
        SELECT
          b.space_id,
          b.alive AS is_live,
          COALESCE(SUM(
            COALESCE(d.functions_bytes, 0)
            + COALESCE(d.ui_bytes, 0)
            + COALESCE(octet_length(d.tables::text), 0)
            + COALESCE(octet_length(d.exported_functions::text), 0)
            + 128
          ), 0)::bigint AS bytes
        FROM app_deployments d
        JOIN blocks b ON b.id = d.app_block_id
        WHERE d.workspace_id = $1
        GROUP BY b.space_id, b.alive
        """,
        [ws_bin]
      ).rows

    # 4. Messages grouped by conversation's space_id & deleted state.
    message_sizes =
      Repo.query!(
        """
        SELECT
          c.space_id,
          (m.deleted_at IS NULL) AS is_live,
          COALESCE(SUM(COALESCE(octet_length(m.body), 0) + COALESCE(octet_length(m.attachments::text), 0) + 96), 0)::bigint AS bytes
        FROM messages m
        JOIN conversations c ON c.id = m.conversation_id
        WHERE m.workspace_id = $1
        GROUP BY c.space_id, (m.deleted_at IS NULL)
        """,
        [ws_bin]
      ).rows

    # 5. History: page_edits (by page's space_id) + transaction operations (workspace-level).
    page_edit_sizes =
      Repo.query!(
        """
        SELECT
          b.space_id,
          COALESCE(SUM(
            COALESCE(octet_length(pe.value_before::text), 0)
            + COALESCE(octet_length(pe.value_after::text), 0)
            + 96
          ), 0)::bigint AS bytes
        FROM page_edits pe
        LEFT JOIN blocks b ON b.id = pe.page_id
        WHERE pe.workspace_id = $1
        GROUP BY b.space_id
        """,
        [ws_bin]
      ).rows

    [[op_log_bytes]] =
      Repo.query!(
        """
        SELECT COALESCE(SUM(
          COALESCE(octet_length(o.args::text), 0)
          + COALESCE(octet_length(o.pointer::text), 0)
          + 64
        ), 0)::bigint
        FROM operations o
        JOIN transactions t ON t.id = o.transaction_id
        WHERE t.workspace_id = $1
        """,
        [ws_bin]
      ).rows

    # 6. Agents: sessions + activities.
    [[agents_bytes]] =
      Repo.query!(
        """
        SELECT
          COALESCE((
            SELECT SUM(COALESCE(octet_length(s.title), 0) + COALESCE(octet_length(s.agent_data::text), 0) + 128)
            FROM agent_sessions s
            WHERE s.workspace_id = $1
          ), 0)::bigint
          +
          COALESCE((
            SELECT SUM(COALESCE(octet_length(a.data::text), 0) + 96)
            FROM agent_activities a
            JOIN agent_sessions s ON s.id = a.session_id
            WHERE s.workspace_id = $1
          ), 0)::bigint
        """,
        [ws_bin]
      ).rows

    # 7. Files: exact byte_size grouped by space_id.
    file_rows =
      Repo.query!(
        """
        SELECT
          a.space_id,
          COALESCE(SUM(a.byte_size), 0)::bigint AS bytes
        FROM file_assets a
        WHERE a.workspace_id = $1
        GROUP BY a.space_id
        """,
        [ws_bin]
      ).rows

    # Aggregate categories & per-space DB/file maps.
    cats = %{
      "pages" => 0,
      "tables" => 0,
      "apps" => 0,
      "messages" => 0,
      "history" => op_log_bytes || 0,
      "agents" => agents_bytes || 0,
      "deleted" => 0
    }

    space_db = %{}
    space_cats = %{}

    {cats, space_db, space_cats} =
      Enum.reduce(block_rows, {cats, space_db, space_cats}, fn [raw_space_id, cat, bytes], {c, s, sc} ->
        bytes = bytes || 0
        c = Map.update(c, cat, bytes, &(&1 + bytes))
        s = add_space_bytes(s, raw_space_id, bytes)
        sc = add_space_cat_bytes(sc, raw_space_id, cat, bytes)
        {c, s, sc}
      end)

    {cats, space_db, space_cats} =
      Enum.reduce(table_row_sizes ++ table_field_sizes, {cats, space_db, space_cats}, fn [raw_space_id, is_live, bytes],
                                                                                         {c, s, sc} ->
        bytes = bytes || 0
        cat = if is_live, do: "tables", else: "deleted"
        c = Map.update!(c, cat, &(&1 + bytes))
        s = add_space_bytes(s, raw_space_id, bytes)
        sc = add_space_cat_bytes(sc, raw_space_id, "tables", bytes)
        {c, s, sc}
      end)

    {cats, space_db, space_cats} =
      Enum.reduce(app_deployment_sizes, {cats, space_db, space_cats}, fn [raw_space_id, is_live, bytes],
                                                                         {c, s, sc} ->
        bytes = bytes || 0
        cat = if is_live, do: "apps", else: "deleted"
        c = Map.update!(c, cat, &(&1 + bytes))
        s = add_space_bytes(s, raw_space_id, bytes)
        sc = add_space_cat_bytes(sc, raw_space_id, "apps", bytes)
        {c, s, sc}
      end)

    {cats, space_db, space_cats} =
      Enum.reduce(message_sizes, {cats, space_db, space_cats}, fn [raw_space_id, is_live, bytes],
                                                                  {c, s, sc} ->
        bytes = bytes || 0
        cat = if is_live, do: "messages", else: "deleted"
        c = Map.update!(c, cat, &(&1 + bytes))
        s = add_space_bytes(s, raw_space_id, bytes)
        sc = add_space_cat_bytes(sc, raw_space_id, "messages", bytes)
        {c, s, sc}
      end)

    {cats, space_db} =
      Enum.reduce(page_edit_sizes, {cats, space_db}, fn [raw_space_id, bytes], {c, s} ->
        bytes = bytes || 0
        c = Map.update!(c, "history", &(&1 + bytes))
        s = add_space_bytes(s, raw_space_id, bytes)
        {c, s}
      end)

    {file_total, space_files} =
      Enum.reduce(file_rows, {0, %{}}, fn [raw_space_id, bytes], {total, s} ->
        bytes = bytes || 0
        {total + bytes, add_space_bytes(s, raw_space_id, bytes)}
      end)

    db_total =
      cats["pages"] + cats["tables"] + cats["apps"] + cats["messages"] + cats["history"] +
        cats["agents"] + cats["deleted"]

    top_shared = compute_top_shared_resources(ws_bin)

    # Upsert workspace_usage + workspace_space_usage inside a transaction.
    {:ok, usage} =
      Repo.transaction(fn ->
        attrs = %{
          workspace_id: workspace_id,
          db_bytes: db_total,
          pages_bytes: cats["pages"],
          tables_bytes: cats["tables"],
          apps_bytes: cats["apps"],
          messages_bytes: cats["messages"],
          history_bytes: cats["history"],
          agents_bytes: cats["agents"],
          deleted_bytes: cats["deleted"],
          file_bytes: file_total,
          top_shared_resources: top_shared,
          reconciled_sequence: latest_seq,
          reconciled_at: now,
          inserted_at: now,
          updated_at: now
        }

        Repo.insert_all(
          WorkspaceUsage,
          [attrs],
          on_conflict:
            {:replace,
             [
               :db_bytes,
               :pages_bytes,
               :tables_bytes,
               :apps_bytes,
               :messages_bytes,
               :history_bytes,
               :agents_bytes,
               :deleted_bytes,
               :file_bytes,
               :top_shared_resources,
               :reconciled_sequence,
               :reconciled_at,
               :updated_at
             ]},
          conflict_target: [:workspace_id]
        )

        # Sync workspace_space_usage for all existing spaces in this workspace.
        existing_space_ids =
          Repo.all(from s in Space, where: s.workspace_id == ^workspace_id, select: s.id)

        from(u in WorkspaceSpaceUsage,
          where: u.workspace_id == ^workspace_id and u.space_id not in ^existing_space_ids
        )
        |> Repo.delete_all()

        if existing_space_ids != [] do
          space_rows =
            Enum.map(existing_space_ids, fn sid ->
              sc = Map.get(space_cats, sid, %{})

              %{
                workspace_id: workspace_id,
                space_id: sid,
                db_bytes: Map.get(space_db, sid, 0),
                file_bytes: Map.get(space_files, sid, 0),
                pages_bytes: Map.get(sc, "pages", 0),
                tables_bytes: Map.get(sc, "tables", 0),
                apps_bytes: Map.get(sc, "apps", 0),
                messages_bytes: Map.get(sc, "messages", 0),
                updated_at: now
              }
            end)

          Repo.insert_all(
            WorkspaceSpaceUsage,
            space_rows,
            on_conflict:
              {:replace,
               [
                 :db_bytes,
                 :file_bytes,
                 :pages_bytes,
                 :tables_bytes,
                 :apps_bytes,
                 :messages_bytes,
                 :updated_at
               ]},
            conflict_target: [:workspace_id, :space_id]
          )
        end

        Repo.get!(WorkspaceUsage, workspace_id)
      end)

    Tracker.clear_workspace(workspace_id)
    usage
  end

  ## Helpers for Operations / Mutations

  @doc "Estimates byte delta of an operation list (positive for creates/edits, <= 0 for pure deletes)."
  def estimate_operations_delta(operations) when is_list(operations) do
    Enum.reduce(operations, {0, :pages}, fn op, {total, primary_cat} ->
      cmd = Map.get(op, "command") || ""
      args = Map.get(op, "args") || %{}

      {delta, cat} =
        cond do
          cmd in ~w(pageOpened) or String.starts_with?(cmd, "sidebar") ->
            {0, primary_cat}

          cmd in ~w(deleteTableRow listRemove removeTableRelation) ->
            {-128, :tables}

          cmd in ~w(set update) and args["alive"] == false ->
            {-256, :pages}

          cmd in ~w(createTableRow setTableCell addTableRelation) ->
            {payload_bytes(args) + 128, :tables}

          true ->
            {payload_bytes(args) + 64, :pages}
        end

      {total + delta, cat}
    end)
  end

  ## Internal helpers

  defp build_breakdown(workspace_id, usage, opts) do
    can_manage = Keyword.get(opts, :can_manage, false)
    actor_id = Keyword.get(opts, :actor_id)

    %{limits: limits, state: state} = Limits.fetch(workspace_id)
    deltas = Tracker.workspace_deltas(workspace_id)
    s_deltas = Tracker.space_deltas(workspace_id)

    pages_bytes = max(usage.pages_bytes + deltas.pages_bytes, 0)
    tables_bytes = max(usage.tables_bytes + deltas.tables_bytes, 0)
    apps_bytes = max(usage.apps_bytes + deltas.apps_bytes, 0)
    messages_bytes = max(usage.messages_bytes + deltas.messages_bytes, 0)
    history_bytes = max(usage.history_bytes + deltas.history_bytes, 0)
    agents_bytes = max(usage.agents_bytes + deltas.agents_bytes, 0)
    deleted_bytes = max(usage.deleted_bytes || 0, 0)

    db_bytes =
      pages_bytes + tables_bytes + apps_bytes + messages_bytes + history_bytes + agents_bytes +
        deleted_bytes

    file_bytes = max(usage.file_bytes + deltas.file_bytes, 0)

    space_rows =
      Repo.all(
        from s in Space,
          left_join: su in WorkspaceSpaceUsage,
          on: su.workspace_id == s.workspace_id and su.space_id == s.id,
          left_join: owner in WorkspaceUser,
          on: owner.id == s.owner_user_id,
          where: s.workspace_id == ^workspace_id,
          select: %{
            space_id: s.id,
            name: s.name,
            kind: s.kind,
            owner_user_id: s.owner_user_id,
            owner_name: owner.name,
            owner_email: owner.email,
            db_bytes: coalesce(su.db_bytes, 0),
            file_bytes: coalesce(su.file_bytes, 0)
          }
      )

    enriched_spaces =
      Enum.map(space_rows, fn row ->
        sd = Map.get(s_deltas, row.space_id, %{db_bytes: 0, file_bytes: 0})
        db = max(row.db_bytes + sd.db_bytes, 0)
        files = max(row.file_bytes + sd.file_bytes, 0)

        Map.merge(row, %{db_bytes: db, file_bytes: files, total_bytes: db + files})
      end)

    shared_spaces =
      if can_manage do
        enriched_spaces
        |> Enum.filter(&(&1.kind == "shared"))
        |> Enum.sort_by(&(-&1.total_bytes))
        |> Enum.map(fn s ->
          %{
            spaceId: s.space_id,
            name: s.name,
            dbBytes: s.db_bytes,
            fileBytes: s.file_bytes,
            totalBytes: s.total_bytes
          }
        end)
      else
        []
      end

    personal_spaces =
      enriched_spaces
      |> Enum.filter(fn s ->
        s.kind == "personal" and (can_manage or (is_binary(actor_id) and s.owner_user_id == actor_id))
      end)
      |> Enum.sort_by(&(-&1.total_bytes))
      |> Enum.map(fn s ->
        %{
          spaceId: s.space_id,
          ownerUserId: s.owner_user_id,
          ownerName: s.owner_name || s.name,
          ownerEmail: s.owner_email,
          dbBytes: s.db_bytes,
          fileBytes: s.file_bytes,
          totalBytes: s.total_bytes
        }
      end)

    {file_breakdown, top_shared_files, deleted_summary} =
      if can_manage do
        {:ok, ws_bin} = Ecto.UUID.dump(workspace_id)
        {fb, files} = compute_file_breakdown_and_top_files(ws_bin)
        del = compute_deleted_summary(ws_bin, deleted_bytes)
        {fb, files, del}
      else
        {nil, [], nil}
      end

    %{
      workspaceId: workspace_id,
      state: state,
      canManage: can_manage,
      reconciledAt: usage.reconciled_at,
      dbBytes: db_bytes,
      fileBytes: file_bytes,
      limits: Limits.serialize_map(limits),
      categories:
        if(can_manage,
          do: %{
            pagesBytes: pages_bytes,
            tablesBytes: tables_bytes,
            appsBytes: apps_bytes,
            messagesBytes: messages_bytes,
            historyBytes: history_bytes,
            agentsBytes: agents_bytes,
            deletedBytes: deleted_bytes,
            filesBytes: file_bytes
          },
          else: nil
        ),
      deletedSummary: deleted_summary,
      fileBreakdown: file_breakdown,
      sharedSpaces: shared_spaces,
      personalSpaces: personal_spaces,
      topSharedResources: if(can_manage, do: usage.top_shared_resources || [], else: []),
      topSharedFiles: top_shared_files
    }
  end

  defp compute_deleted_summary(ws_bin, deleted_bytes) do
    [[blocks_count, rows_count, messages_count]] =
      Repo.query!(
        """
        SELECT
          (SELECT COUNT(*) FROM blocks b WHERE b.workspace_id = $1 AND b.alive = false)::bigint,
          (SELECT COUNT(*) FROM table_rows r JOIN blocks t ON t.id = r.table_id
            WHERE r.workspace_id = $1 AND (r.alive = false OR t.alive = false))::bigint,
          (SELECT COUNT(*) FROM messages m WHERE m.workspace_id = $1 AND m.deleted_at IS NOT NULL)::bigint
        """,
        [ws_bin]
      ).rows

    %{
      bytes: deleted_bytes,
      blocksCount: blocks_count || 0,
      rowsCount: rows_count || 0,
      messagesCount: messages_count || 0
    }
  end

  defp compute_file_breakdown_and_top_files(ws_bin) do
    # Partition every file asset in this workspace into exactly one bucket:
    # - privateBytes: files belonging to a personal space (never itemized)
    # - unreferencedBytes: non-private files not referenced anywhere
    # - appsBytes: non-private referenced files created by an app service user
    # - sharedBytes: all other non-private referenced files
    sql = """
    WITH classified AS (
      SELECT
        a.id,
        a.filename,
        a.content_type,
        a.byte_size,
        a.inserted_at,
        a.space_id,
        a.created_by,
        s.kind AS space_kind,
        s.name AS space_name,
        (u.account_type = 'app') AS is_app_creator,
        (
          EXISTS (
            SELECT 1 FROM blocks b
            WHERE b.workspace_id = a.workspace_id AND b.alive = true
              AND (
                b.properties->>'fileAssetId' = a.id::text
                OR b.properties->>'icon' = ('file:' || a.id::text)
              )
          )
          OR EXISTS (
            SELECT 1
            FROM blocks t
            JOIN table_fields f
              ON f.table_id = t.id AND f.workspace_id = t.workspace_id
              AND f.type = 'file' AND f.alive = true
            JOIN table_rows r
              ON r.table_id = t.id AND r.workspace_id = t.workspace_id
              AND r.alive = true
            WHERE t.workspace_id = a.workspace_id AND t.type = 'table' AND t.alive = true
              AND r.cell_values ? f.id::text
              AND (r.cell_values -> f.id::text) ? a.id::text
          )
          OR EXISTS (
            SELECT 1 FROM page_edits pe
            WHERE pe.workspace_id = a.workspace_id
              AND (
                pe.value_before->'properties'->>'fileAssetId' = a.id::text
                OR pe.value_before->'properties'->>'icon' = ('file:' || a.id::text)
                OR pe.value_after->'properties'->>'fileAssetId' = a.id::text
                OR pe.value_after->'properties'->>'icon' = ('file:' || a.id::text)
              )
          )
          OR EXISTS (SELECT 1 FROM custom_emojis e WHERE e.file_asset_id = a.id)
          OR EXISTS (
            SELECT 1 FROM agent_activities act
            WHERE act.kind = 'html' AND act.data->>'fileId' = a.id::text
          )
          OR EXISTS (
            SELECT 1 FROM workspace_users wu
            WHERE wu.workspace_id = a.workspace_id
              AND wu.avatar IN (a.id::text, 'file:' || a.id::text, '/api/files/' || a.id::text)
          )
        ) AS is_referenced
      FROM file_assets a
      LEFT JOIN permission_spaces s ON s.id = a.space_id
      LEFT JOIN workspace_users u ON u.id = a.created_by
      WHERE a.workspace_id = $1
    )
    SELECT
      COALESCE(SUM(CASE WHEN space_kind = 'personal' THEN byte_size ELSE 0 END), 0)::bigint AS private_bytes,
      COALESCE(SUM(CASE WHEN COALESCE(space_kind, '') <> 'personal' AND NOT is_referenced THEN byte_size ELSE 0 END), 0)::bigint AS unreferenced_bytes,
      COALESCE(SUM(CASE WHEN COALESCE(space_kind, '') <> 'personal' AND NOT is_referenced THEN 1 ELSE 0 END), 0)::bigint AS unreferenced_count,
      COALESCE(SUM(CASE WHEN COALESCE(space_kind, '') <> 'personal' AND is_referenced AND COALESCE(is_app_creator, false) THEN byte_size ELSE 0 END), 0)::bigint AS apps_bytes,
      COALESCE(SUM(CASE WHEN COALESCE(space_kind, '') <> 'personal' AND is_referenced AND NOT COALESCE(is_app_creator, false) THEN byte_size ELSE 0 END), 0)::bigint AS shared_bytes
    FROM classified
    """

    [[private_bytes, unreferenced_bytes, unreferenced_count, apps_bytes, shared_bytes]] =
      Repo.query!(sql, [ws_bin]).rows

    breakdown = %{
      sharedBytes: shared_bytes || 0,
      appsBytes: apps_bytes || 0,
      privateBytes: private_bytes || 0,
      unreferencedBytes: unreferenced_bytes || 0,
      unreferencedCount: unreferenced_count || 0
    }

    # Top non-private files with clickable shared-space reference target.
    top_files_sql = """
    SELECT
      a.id,
      a.filename,
      a.content_type,
      a.byte_size,
      a.inserted_at,
      a.space_id,
      s.name AS space_name,
      -- 1) Live block reference in a shared space (resolve to parent page if child block)
      (
        SELECT COALESCE(p.id, b.id)
        FROM blocks b
        LEFT JOIN blocks p ON p.id = b.parent_id AND p.alive = true
        JOIN permission_spaces bs ON bs.id = b.space_id AND bs.kind = 'shared'
        WHERE b.workspace_id = a.workspace_id AND b.alive = true
          AND (b.properties->>'fileAssetId' = a.id::text OR b.properties->>'icon' = ('file:' || a.id::text))
        LIMIT 1
      ) AS ref_block_id,
      (
        SELECT COALESCE(NULLIF(COALESCE(p.text, b.text), ''), 'Untitled')
        FROM blocks b
        LEFT JOIN blocks p ON p.id = b.parent_id AND p.alive = true
        JOIN permission_spaces bs ON bs.id = b.space_id AND bs.kind = 'shared'
        WHERE b.workspace_id = a.workspace_id AND b.alive = true
          AND (b.properties->>'fileAssetId' = a.id::text OR b.properties->>'icon' = ('file:' || a.id::text))
        LIMIT 1
      ) AS ref_block_name,
      (
        SELECT COALESCE(p.type, b.type)
        FROM blocks b
        LEFT JOIN blocks p ON p.id = b.parent_id AND p.alive = true
        JOIN permission_spaces bs ON bs.id = b.space_id AND bs.kind = 'shared'
        WHERE b.workspace_id = a.workspace_id AND b.alive = true
          AND (b.properties->>'fileAssetId' = a.id::text OR b.properties->>'icon' = ('file:' || a.id::text))
        LIMIT 1
      ) AS ref_block_type,
      -- 2) Live table :file cell reference in a shared space
      (
        SELECT t.id
        FROM blocks t
        JOIN permission_spaces ts ON ts.id = t.space_id AND ts.kind = 'shared'
        JOIN table_fields f ON f.table_id = t.id AND f.workspace_id = t.workspace_id AND f.type = 'file' AND f.alive = true
        JOIN table_rows r ON r.table_id = t.id AND r.workspace_id = t.workspace_id AND r.alive = true
        WHERE t.workspace_id = a.workspace_id AND t.type = 'table' AND t.alive = true
          AND r.cell_values ? f.id::text AND (r.cell_values -> f.id::text) ? a.id::text
        LIMIT 1
      ) AS ref_table_id,
      (
        SELECT COALESCE(NULLIF(t.text, ''), 'Untitled table')
        FROM blocks t
        JOIN permission_spaces ts ON ts.id = t.space_id AND ts.kind = 'shared'
        JOIN table_fields f ON f.table_id = t.id AND f.workspace_id = t.workspace_id AND f.type = 'file' AND f.alive = true
        JOIN table_rows r ON r.table_id = t.id AND r.workspace_id = t.workspace_id AND r.alive = true
        WHERE t.workspace_id = a.workspace_id AND t.type = 'table' AND t.alive = true
          AND r.cell_values ? f.id::text AND (r.cell_values -> f.id::text) ? a.id::text
        LIMIT 1
      ) AS ref_table_name,
      -- 3) App service user owner in a shared space
      (
        SELECT ab.id
        FROM apps ap
        JOIN blocks ab ON ab.id = ap.block_id AND ab.alive = true
        JOIN permission_spaces aps ON aps.id = ab.space_id AND aps.kind = 'shared'
        WHERE ap.workspace_id = a.workspace_id AND ap.id = a.created_by
        LIMIT 1
      ) AS ref_app_id,
      (
        SELECT COALESCE(NULLIF(ab.text, ''), 'Untitled app')
        FROM apps ap
        JOIN blocks ab ON ab.id = ap.block_id AND ab.alive = true
        JOIN permission_spaces aps ON aps.id = ab.space_id AND aps.kind = 'shared'
        WHERE ap.workspace_id = a.workspace_id AND ap.id = a.created_by
        LIMIT 1
      ) AS ref_app_name,
      -- 4) Custom emoji
      (SELECT ':' || e.name || ':' FROM custom_emojis e WHERE e.file_asset_id = a.id LIMIT 1) AS ref_emoji,
      -- 5) Avatar
      (
        SELECT wu.name FROM workspace_users wu
        WHERE wu.workspace_id = a.workspace_id
          AND wu.avatar IN (a.id::text, 'file:' || a.id::text, '/api/files/' || a.id::text)
        LIMIT 1
      ) AS ref_avatar,
      -- 6) Page history reference only
      EXISTS (
        SELECT 1 FROM page_edits pe
        WHERE pe.workspace_id = a.workspace_id
          AND (
            pe.value_before->'properties'->>'fileAssetId' = a.id::text
            OR pe.value_before->'properties'->>'icon' = ('file:' || a.id::text)
            OR pe.value_after->'properties'->>'fileAssetId' = a.id::text
            OR pe.value_after->'properties'->>'icon' = ('file:' || a.id::text)
          )
      ) AS in_history
    FROM file_assets a
    LEFT JOIN permission_spaces s ON s.id = a.space_id
    WHERE a.workspace_id = $1
      AND COALESCE(s.kind, '') <> 'personal'
    ORDER BY a.byte_size DESC, a.inserted_at DESC
    LIMIT $2
    """

    top_files =
      Repo.query!(top_files_sql, [ws_bin, @top_shared_files_limit]).rows
      |> Enum.map(fn [
                       raw_id,
                       filename,
                       content_type,
                       byte_size,
                       inserted_at,
                       raw_space_id,
                       space_name,
                       ref_block_id,
                       ref_block_name,
                       ref_block_type,
                       ref_table_id,
                       ref_table_name,
                       ref_app_id,
                       ref_app_name,
                       ref_emoji,
                       ref_avatar,
                       in_history
                     ] ->
        {status, used_in} =
          cond do
            not is_nil(ref_block_id) ->
              {"used",
               %{
                 type: normalize_ref_type(ref_block_type),
                 id: Ecto.UUID.load!(ref_block_id),
                 name: ref_block_name
               }}

            not is_nil(ref_table_id) ->
              {"used",
               %{type: "table", id: Ecto.UUID.load!(ref_table_id), name: ref_table_name}}

            not is_nil(ref_emoji) ->
              {"used", %{type: "emoji", id: nil, name: ref_emoji}}

            not is_nil(ref_avatar) ->
              {"used", %{type: "avatar", id: nil, name: ref_avatar}}

            in_history ->
              {"used", %{type: "history", id: nil, name: "Page history"}}

            not is_nil(ref_app_id) ->
              {"unreferenced",
               %{type: "app", id: Ecto.UUID.load!(ref_app_id), name: ref_app_name}}

            true ->
              {"unreferenced", nil}
          end

        %{
          id: Ecto.UUID.load!(raw_id),
          filename: filename,
          contentType: content_type,
          byteSize: byte_size,
          createdAt: format_iso_timestamp(inserted_at),
          spaceId: if(raw_space_id, do: Ecto.UUID.load!(raw_space_id), else: nil),
          spaceName: space_name,
          status: status,
          usedIn: used_in
        }
      end)

    {breakdown, top_files}
  end

  defp normalize_ref_type("table"), do: "table"
  defp normalize_ref_type("app"), do: "app"
  defp normalize_ref_type("conversation"), do: "conversation"
  defp normalize_ref_type(_), do: "page"

  defp format_iso_timestamp(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp format_iso_timestamp(%NaiveDateTime{} = ndt), do: DateTime.from_naive!(ndt, "Etc/UTC") |> DateTime.to_iso8601()
  defp format_iso_timestamp(_), do: nil

  defp compute_top_shared_resources(ws_bin) do
    sql = """
    WITH shared_tables AS (
      SELECT
        b.id,
        'table'::text AS type,
        COALESCE(NULLIF(b.text, ''), 'Untitled table') AS name,
        b.space_id,
        s.name AS space_name,
        COALESCE((SELECT COUNT(*) FROM table_rows r WHERE r.table_id = b.id AND r.workspace_id = $1 AND r.alive = true), 0)::bigint AS item_count,
        COALESCE((SELECT COUNT(*) FROM table_rows r WHERE r.table_id = b.id AND r.workspace_id = $1 AND r.alive = false), 0)::bigint AS deleted_count,
        0::bigint AS code_bytes,
        (
          COALESCE(octet_length(b.text), 0)
          + COALESCE(octet_length(b.properties::text), 0)
          + COALESCE((
              SELECT SUM(
                COALESCE(octet_length(r.title), 0)
                + COALESCE(octet_length(r.cell_values::text), 0)
                + COALESCE(octet_length(r.cell_edits::text), 0)
                + 128
              )
              FROM table_rows r
              WHERE r.table_id = b.id AND r.workspace_id = $1
            ), 0)
          + COALESCE((
              SELECT SUM(COALESCE(octet_length(f.name), 0) + COALESCE(octet_length(f.config::text), 0) + 96)
              FROM table_fields f
              WHERE f.table_id = b.id AND f.workspace_id = $1
            ), 0)
        )::bigint AS db_bytes,
        COALESCE((
          SELECT SUM(a.byte_size)
          FROM file_assets a
          WHERE a.workspace_id = $1
            AND EXISTS (
              SELECT 1
              FROM table_fields f
              JOIN table_rows r
                ON r.table_id = f.table_id AND r.workspace_id = f.workspace_id AND r.alive = true
              WHERE f.table_id = b.id AND f.workspace_id = $1 AND f.type = 'file' AND f.alive = true
                AND r.cell_values ? f.id::text
                AND (r.cell_values -> f.id::text) ? a.id::text
            )
        ), 0)::bigint AS file_bytes
      FROM blocks b
      JOIN permission_spaces s ON s.id = b.space_id AND s.kind = 'shared'
      WHERE b.workspace_id = $1
        AND b.type = 'table'
        AND b.alive = true
        AND NOT EXISTS (
          SELECT 1 FROM blocks p
          WHERE p.id = b.parent_id AND p.workspace_id = $1 AND p.type = 'app' AND p.alive = true
        )
    ),
    shared_apps AS (
      SELECT
        b.id,
        'app'::text AS type,
        COALESCE(NULLIF(b.text, ''), 'Untitled app') AS name,
        b.space_id,
        s.name AS space_name,
        COALESCE((
          SELECT COUNT(*) FROM blocks t
          WHERE t.parent_id = b.id AND t.workspace_id = $1 AND t.type = 'table' AND t.alive = true
        ), 0)::bigint AS item_count,
        0::bigint AS deleted_count,
        (
          COALESCE(octet_length(b.text), 0)
          + COALESCE(octet_length(b.properties::text), 0)
          + COALESCE((
              SELECT SUM(
                COALESCE(d.functions_bytes, 0)
                + COALESCE(d.ui_bytes, 0)
                + COALESCE(octet_length(d.tables::text), 0)
                + 128
              )
              FROM app_deployments d
              WHERE d.app_block_id = b.id AND d.workspace_id = $1
            ), 0)
        )::bigint AS code_bytes,
        (
          COALESCE(octet_length(b.text), 0)
          + COALESCE(octet_length(b.properties::text), 0)
          + COALESCE((
              SELECT SUM(
                COALESCE(d.functions_bytes, 0)
                + COALESCE(d.ui_bytes, 0)
                + COALESCE(octet_length(d.tables::text), 0)
                + 128
              )
              FROM app_deployments d
              WHERE d.app_block_id = b.id AND d.workspace_id = $1
            ), 0)
          + COALESCE((
              SELECT SUM(
                COALESCE(octet_length(t.text), 0)
                + COALESCE(octet_length(t.properties::text), 0)
                + 128
              )
              FROM blocks t
              WHERE t.parent_id = b.id AND t.workspace_id = $1 AND t.type = 'table'
            ), 0)
          + COALESCE((
              SELECT SUM(
                COALESCE(octet_length(r.title), 0)
                + COALESCE(octet_length(r.cell_values::text), 0)
                + COALESCE(octet_length(r.cell_edits::text), 0)
                + 128
              )
              FROM table_rows r
              JOIN blocks t ON t.id = r.table_id
              WHERE t.parent_id = b.id AND t.workspace_id = $1 AND t.type = 'table' AND r.workspace_id = $1
            ), 0)
          + COALESCE((
              SELECT SUM(COALESCE(octet_length(f.name), 0) + COALESCE(octet_length(f.config::text), 0) + 96)
              FROM table_fields f
              JOIN blocks t ON t.id = f.table_id
              WHERE t.parent_id = b.id AND t.workspace_id = $1 AND t.type = 'table' AND f.workspace_id = $1
            ), 0)
        )::bigint AS db_bytes,
        COALESCE((
          SELECT SUM(a.byte_size)
          FROM file_assets a
          WHERE a.workspace_id = $1
            AND (
              (ap.id IS NOT NULL AND a.created_by = ap.id)
              OR EXISTS (
                SELECT 1
                FROM blocks t
                JOIN table_fields f
                  ON f.table_id = t.id AND f.workspace_id = t.workspace_id AND f.type = 'file' AND f.alive = true
                JOIN table_rows r
                  ON r.table_id = t.id AND r.workspace_id = t.workspace_id AND r.alive = true
                WHERE t.parent_id = b.id AND t.workspace_id = $1 AND t.type = 'table' AND t.alive = true
                  AND r.cell_values ? f.id::text
                  AND (r.cell_values -> f.id::text) ? a.id::text
              )
            )
        ), 0)::bigint AS file_bytes
      FROM blocks b
      JOIN permission_spaces s ON s.id = b.space_id AND s.kind = 'shared'
      LEFT JOIN apps ap ON ap.block_id = b.id AND ap.workspace_id = b.workspace_id
      WHERE b.workspace_id = $1 AND b.type = 'app' AND b.alive = true
    ),
    shared_pages AS (
      SELECT
        p.id,
        'page'::text AS type,
        COALESCE(NULLIF(p.text, ''), 'Untitled') AS name,
        p.space_id,
        s.name AS space_name,
        COALESCE((SELECT COUNT(*) FROM blocks c WHERE c.parent_id = p.id AND c.workspace_id = $1 AND c.alive = true AND c.type NOT IN ('page', 'table', 'app', 'conversation')), 0)::bigint AS item_count,
        COALESCE((SELECT COUNT(*) FROM blocks c WHERE c.parent_id = p.id AND c.workspace_id = $1 AND c.alive = false AND c.type NOT IN ('page', 'table', 'app', 'conversation')), 0)::bigint AS deleted_count,
        0::bigint AS code_bytes,
        (
          COALESCE(octet_length(p.text), 0)
          + COALESCE(octet_length(p.text_state), 0)
          + COALESCE(octet_length(p.properties::text), 0)
          + COALESCE((
              SELECT SUM(
                COALESCE(octet_length(c.text), 0)
                + COALESCE(octet_length(c.text_state), 0)
                + COALESCE(octet_length(c.properties::text), 0)
                + 128
              )
              FROM blocks c
              WHERE c.parent_id = p.id AND c.workspace_id = $1 AND c.type NOT IN ('page', 'table', 'app', 'conversation')
            ), 0)
        )::bigint AS db_bytes,
        COALESCE((
          SELECT SUM(a.byte_size)
          FROM file_assets a
          WHERE a.workspace_id = $1
            AND EXISTS (
              SELECT 1
              FROM blocks c
              WHERE c.workspace_id = $1 AND c.alive = true
                AND (
                  c.id = p.id
                  OR (c.parent_id = p.id AND c.type NOT IN ('page', 'table', 'app', 'conversation'))
                )
                AND (
                  c.properties->>'fileAssetId' = a.id::text
                  OR c.properties->>'icon' = ('file:' || a.id::text)
                )
            )
        ), 0)::bigint AS file_bytes
      FROM blocks p
      JOIN permission_spaces s ON s.id = p.space_id AND s.kind = 'shared'
      WHERE p.workspace_id = $1 AND p.type = 'page' AND p.alive = true AND p.table_row = false
    ),
    shared_conversations AS (
      SELECT
        b.id,
        'conversation'::text AS type,
        COALESCE(NULLIF(b.text, ''), 'Untitled channel') AS name,
        b.space_id,
        s.name AS space_name,
        COALESCE((
          SELECT COUNT(*)
          FROM messages m
          JOIN conversations c ON c.id = m.conversation_id
          WHERE m.workspace_id = $1 AND m.deleted_at IS NULL
            AND (c.id = b.id OR c.parent_conversation_id = b.id)
        ), 0)::bigint AS item_count,
        COALESCE((
          SELECT COUNT(*)
          FROM messages m
          JOIN conversations c ON c.id = m.conversation_id
          WHERE m.workspace_id = $1 AND m.deleted_at IS NOT NULL
            AND (c.id = b.id OR c.parent_conversation_id = b.id)
        ), 0)::bigint AS deleted_count,
        0::bigint AS code_bytes,
        (
          COALESCE(octet_length(b.text), 0)
          + COALESCE(octet_length(b.properties::text), 0)
          + COALESCE((
              SELECT SUM(COALESCE(octet_length(m.body), 0) + 96)
              FROM messages m
              JOIN conversations c ON c.id = m.conversation_id
              WHERE m.workspace_id = $1
                AND (c.id = b.id OR c.parent_conversation_id = b.id)
            ), 0)
        )::bigint AS db_bytes,
        COALESCE((
          SELECT SUM(a.byte_size)
          FROM file_assets a
          WHERE a.workspace_id = $1
            AND (
              b.properties->>'icon' = ('file:' || a.id::text)
              OR EXISTS (
                SELECT 1
                FROM messages m
                JOIN conversations c ON c.id = m.conversation_id
                WHERE m.workspace_id = $1
                  AND (c.id = b.id OR c.parent_conversation_id = b.id)
                  AND m.body LIKE '%' || a.id::text || '%'
              )
            )
        ), 0)::bigint AS file_bytes
      FROM blocks b
      JOIN permission_spaces s ON s.id = b.space_id AND s.kind = 'shared'
      WHERE b.workspace_id = $1 AND b.type = 'conversation' AND b.alive = true
    )
    SELECT id, type, name, space_id, space_name, item_count, deleted_count, code_bytes, db_bytes, file_bytes
    FROM (
      SELECT * FROM shared_tables
      UNION ALL
      SELECT * FROM shared_apps
      UNION ALL
      SELECT * FROM shared_pages
      UNION ALL
      SELECT * FROM shared_conversations
    ) AS combined
    WHERE (db_bytes + file_bytes) > 0
    ORDER BY (db_bytes + file_bytes) DESC
    LIMIT $2
    """

    Repo.query!(sql, [ws_bin, @top_shared_limit]).rows
    |> Enum.map(fn [
                     raw_id,
                     type,
                     name,
                     raw_space_id,
                     space_name,
                     item_count,
                     deleted_count,
                     code_bytes,
                     db_bytes,
                     file_bytes
                   ] ->
      db_bytes = db_bytes || 0
      file_bytes = file_bytes || 0

      %{
        "id" => Ecto.UUID.load!(raw_id),
        "type" => type,
        "name" => name,
        "spaceId" => Ecto.UUID.load!(raw_space_id),
        "spaceName" => space_name,
        "itemCount" => item_count || 0,
        "deletedCount" => deleted_count || 0,
        "codeBytes" => code_bytes || 0,
        "dbBytes" => db_bytes,
        "fileBytes" => file_bytes,
        "bytes" => db_bytes + file_bytes
      }
    end)
  end

  defp current_db_bytes(workspace_id) do
    usage = Repo.get(WorkspaceUsage, workspace_id)
    deltas = Tracker.workspace_deltas(workspace_id)
    max(((usage && usage.db_bytes) || 0) + deltas.db_bytes, 0)
  end

  defp current_space_db_bytes(workspace_id, space_id) do
    row =
      Repo.one(
        from u in WorkspaceSpaceUsage,
          where: u.workspace_id == ^workspace_id and u.space_id == ^space_id,
          select: u.db_bytes
      ) || 0

    delta =
      workspace_id
      |> Tracker.space_deltas()
      |> Map.get(space_id, %{db_bytes: 0})
      |> Map.get(:db_bytes, 0)

    max(row + delta, 0)
  end

  defp current_file_bytes_exact(workspace_id) do
    Repo.one(
      from a in FileAsset,
        where: a.workspace_id == ^workspace_id,
        select: coalesce(sum(a.byte_size), 0)
    )
    |> sum_to_integer()
  end

  defp current_app_file_bytes_exact(workspace_id, app_user_id) do
    Repo.one(
      from a in FileAsset,
        where: a.workspace_id == ^workspace_id and a.created_by == ^app_user_id,
        select: coalesce(sum(a.byte_size), 0)
    )
    |> sum_to_integer()
  end

  defp current_space_file_bytes_exact(workspace_id, space_id) do
    Repo.one(
      from a in FileAsset,
        where: a.workspace_id == ^workspace_id and a.space_id == ^space_id,
        select: coalesce(sum(a.byte_size), 0)
    )
    |> sum_to_integer()
  end

  defp personal_space?(workspace_id, space_id) do
    Repo.exists?(
      from s in Space,
        where: s.id == ^space_id and s.workspace_id == ^workspace_id and s.kind == "personal"
    )
  end

  defp add_space_bytes(map, nil, _bytes), do: map

  defp add_space_bytes(map, raw_space_id, bytes) do
    sid = Ecto.UUID.load!(raw_space_id)
    Map.update(map, sid, bytes, &(&1 + bytes))
  end

  defp add_space_cat_bytes(map, nil, _cat, _bytes), do: map

  defp add_space_cat_bytes(map, raw_space_id, cat, bytes) do
    sid = Ecto.UUID.load!(raw_space_id)

    Map.update(map, sid, %{cat => bytes}, fn inner ->
      Map.update(inner, cat, bytes, &(&1 + bytes))
    end)
  end

  defp after_timestamp?(nil, _), do: false
  defp after_timestamp?(%DateTime{} = a, %DateTime{} = b), do: DateTime.compare(a, b) == :gt

  defp after_timestamp?(%NaiveDateTime{} = a, %NaiveDateTime{} = b),
    do: NaiveDateTime.compare(a, b) == :gt

  defp after_timestamp?(%DateTime{} = a, %NaiveDateTime{} = b),
    do: NaiveDateTime.compare(DateTime.to_naive(a), b) == :gt

  defp after_timestamp?(%NaiveDateTime{} = a, %DateTime{} = b),
    do: NaiveDateTime.compare(a, DateTime.to_naive(b)) == :gt

  defp sum_to_integer(nil), do: 0
  defp sum_to_integer(%Decimal{} = value), do: Decimal.to_integer(value)
  defp sum_to_integer(value) when is_integer(value), do: value

  defp payload_bytes(map) when is_map(map) do
    case Jason.encode(map) do
      {:ok, json} -> byte_size(json)
      _ -> 0
    end
  end

  defp payload_bytes(_), do: 0
end
