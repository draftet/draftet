defmodule Backend.Trash do
  @moduledoc """
  Workspace trash recovery, permanent deletion, and retention settings.

  Soft-deleted structural blocks (`page`, `table`, `conversation`, `agent`, `app`), table rows,
  table fields, and messages stay recoverable until permanently deleted manually or automatically
  purged once older than the workspace's `trash_retention_days` (`Backend.Trash.Cleanup`).
  """

  import Ecto.Query

  alias Backend.{
    Accounts.WorkspaceUser,
    Apps,
    Authz,
    Blocks,
    Branches,
    Events,
    LiveQueries,
    PageSync,
    Permissions.Space,
    Repo,
    Search,
    Sidebar,
    Tables,
    Usage
  }

  alias Backend.Blocks.Block
  alias Backend.Tables.Row
  alias Backend.Workspaces.Workspace

  @structural_types [:page, :table, :conversation, :agent, :app]
  @default_retention_days 30
  @min_retention_days 1
  @max_retention_days 3650

  def default_retention_days, do: @default_retention_days
  def min_retention_days, do: @min_retention_days
  def max_retention_days, do: @max_retention_days

  @doc "Serializes the workspace's trash retention settings."
  def serialize_settings(%Workspace{} = workspace) do
    %{
      retentionDays: workspace.trash_retention_days,
      defaultRetentionDays: @default_retention_days,
      minRetentionDays: @min_retention_days,
      maxRetentionDays: @max_retention_days
    }
  end

  @doc """
  Updates the workspace's `trash_retention_days`.
  `nil` disables automatic purging; positive integers `1..3650` set the retention window in days.
  """
  def update_settings(%Workspace{} = workspace, params) when is_map(params) do
    raw = Map.get(params, "retentionDays", Map.get(params, :retentionDays, :missing))

    case raw do
      :missing ->
        {:ok, workspace}

      nil ->
        workspace
        |> Ecto.Changeset.change(trash_retention_days: nil)
        |> Repo.update()

      days
      when is_integer(days) and days >= @min_retention_days and days <= @max_retention_days ->
        workspace
        |> Ecto.Changeset.change(trash_retention_days: days)
        |> Repo.update()

      days when is_integer(days) ->
        {:error,
         %{
           "retentionDays" => [
             "must be between #{@min_retention_days} and #{@max_retention_days} days"
           ]
         }}

      _other ->
        {:error, %{"retentionDays" => ["must be a whole number of days or null"]}}
    end
  end

  @doc """
  Lists trashed top-level resources and table rows visible to `user` in `workspace`, newest first.
  Options:
    * `:q` - case-insensitive search substring on title / table title
    * `:kind` - `"all"` (default), `"pages"`, or `"rows"`
    * `:limit` - max items returned (default 100, max 200)
  """
  def list(%WorkspaceUser{} = user, %Workspace{} = workspace, opts \\ []) do
    q = opts |> Keyword.get(:q, "") |> to_string() |> String.trim() |> String.downcase()
    kind = Keyword.get(opts, :kind, "all")
    limit = opts |> Keyword.get(:limit, 100) |> max(1) |> min(200)
    retention_days = workspace.trash_retention_days

    Authz.with_cache(fn ->
      block_items =
        if kind in ["all", "pages"] do
          list_trashed_blocks(user, workspace, q, retention_days, limit)
        else
          []
        end

      row_items =
        if kind in ["all", "rows"] do
          list_trashed_rows(user, workspace, q, retention_days)
        else
          []
        end

      items =
        (block_items ++ row_items)
        |> Enum.sort_by(&sort_timestamp(&1.deletedAt), {:desc, DateTime})
        |> Enum.take(limit)

      %{
        items: items,
        settings: serialize_settings(workspace),
        canManageWorkspace: Authz.can?(user, :manage_workspace, workspace)
      }
    end)
  end

  @doc "Restores a trashed structural block (page, table, conversation, agent, app)."
  def restore_block(%WorkspaceUser{} = user, %Workspace{} = workspace, block_id) do
    with {:ok, id} <- cast_uuid(block_id),
         %Block{workspace_id: ws_id, alive: false, table_row: false} = block
         when ws_id == workspace.id <- Repo.get(Block, id),
         true <- block.type in @structural_types,
         nil <- Branches.for_branch_page(block.id),
         true <- can_restore_block?(user, workspace, block) do
      do_restore_block(user, workspace, block)
    else
      :error -> {:error, :not_found}
      nil -> {:error, :not_found}
      false -> {:error, :forbidden}
      %{} -> {:error, :not_found}
    end
  end

  @doc "Restores a trashed table row (whose parent table is still alive)."
  def restore_row(%WorkspaceUser{} = user, %Workspace{} = workspace, row_id) do
    with {:ok, id} <- cast_uuid(row_id),
         %Row{workspace_id: ws_id, alive: false} = row when ws_id == workspace.id <-
           Repo.get(Row, id),
         %Block{workspace_id: ^ws_id, type: :table, alive: true} = table <-
           Repo.get(Block, row.table_id),
         true <- can_restore_row?(user, workspace, row, table) do
      Tables.restore_row!(workspace.id, user.id, row.id, %{"tableId" => table.id})
      Tables.Changes.notify_changed(table.id)
      LiveQueries.changed(workspace.id)
      Search.sync_rows(workspace.id, [row.id])
      broadcast_table_changed(workspace.id, table.id, user.id, [row.id])
      {:ok, %{kind: "row", id: row.id, tableId: table.id}}
    else
      :error -> {:error, :not_found}
      nil -> {:error, :not_found}
      false -> {:error, :forbidden}
      _other -> {:error, :not_found}
    end
  end

  @doc "Permanently deletes a trashed block and its entire subtree."
  def permanently_delete_block(%WorkspaceUser{} = user, %Workspace{} = workspace, block_id) do
    with {:ok, id} <- cast_uuid(block_id),
         %Block{workspace_id: ws_id, alive: false, table_row: false} = block
         when ws_id == workspace.id <- Repo.get(Block, id),
         true <- can_permanently_delete_block?(user, workspace, block) do
      {:ok, count} = purge_block_subtree!(workspace.id, block.id)
      Usage.reconcile_workspace!(workspace.id)
      {:ok, %{kind: "block", id: block.id, purgedBlocks: count}}
    else
      :error -> {:error, :not_found}
      nil -> {:error, :not_found}
      false -> {:error, :forbidden}
      _other -> {:error, :not_found}
    end
  end

  @doc "Permanently deletes a trashed table row."
  def permanently_delete_row(%WorkspaceUser{} = user, %Workspace{} = workspace, row_id) do
    with {:ok, id} <- cast_uuid(row_id),
         %Row{workspace_id: ws_id, alive: false} = row when ws_id == workspace.id <-
           Repo.get(Row, id),
         %Block{workspace_id: ^ws_id, type: :table} = table <- Repo.get(Block, row.table_id),
         true <- can_permanently_delete_row?(user, row, table) do
      Tables.permanently_delete_row!(workspace.id, user.id, row.id, %{"tableId" => table.id})
      Tables.Changes.notify_changed(table.id)
      LiveQueries.changed(workspace.id)
      Search.sync_rows(workspace.id, [row.id])
      Usage.reconcile_workspace!(workspace.id)
      {:ok, %{kind: "row", id: row.id, tableId: table.id}}
    else
      :error -> {:error, :not_found}
      nil -> {:error, :not_found}
      false -> {:error, :forbidden}
      _other -> {:error, :not_found}
    end
  end

  @doc """
  Hard-deletes a soft-deleted block and every descendant block, branch page, table row page,
  conversation, role binding, history record, and search document in its subtree.
  Also deletes any unreferenced app blobs after commit.
  """
  def purge_block_subtree!(workspace_id, root_block_id) do
    {:ok, {purged_ids, blob_hashes}} =
      Events.transaction(fn ->
        case Repo.get_by(Block, workspace_id: workspace_id, id: root_block_id, alive: false) do
          nil ->
            {[], []}

          %Block{} ->
            ids = collect_subtree_ids(workspace_id, root_block_id)
            blob_hashes = collect_app_blob_hashes(workspace_id, ids)
            delete_subtree_records!(workspace_id, ids)
            {ids, blob_hashes}
        end
      end)

    if blob_hashes != [] do
      Apps.Blobs.delete_unreferenced_blobs!(workspace_id, blob_hashes)
    end

    if purged_ids != [] do
      LiveQueries.changed(workspace_id)
    end

    {:ok, length(purged_ids)}
  end

  ## Private helpers

  defp list_trashed_blocks(user, workspace, q, retention_days, limit) do
    branch_ids = Branches.branch_page_ids(workspace.id)

    blocks =
      Repo.all(
        from b in Block,
          where:
            b.workspace_id == ^workspace.id and b.alive == false and b.table_row == false and
              b.type in ^@structural_types and b.id not in subquery(branch_ids),
          order_by: [desc: fragment("COALESCE(?, ?)", b.deleted_at, b.updated_at)]
      )

    dead_ids = MapSet.new(blocks, & &1.id)
    blocks_by_id = Authz.preload_blocks_map(blocks)

    # Keep only root-trashed items (skip blocks whose ancestor is also trashed).
    root_blocks =
      Enum.filter(blocks, fn block ->
        not has_dead_ancestor?(block, dead_ids, blocks_by_id)
      end)

    visible = Enum.filter(root_blocks, &Authz.can?(user, :view, &1))

    # Filter by search query and cap to `limit` BEFORE computing subtree app checks.
    matched =
      visible
      |> Enum.filter(fn block ->
        q == "" or String.contains?(String.downcase(block_title(block)), q)
      end)
      |> Enum.take(limit)

    spaces_by_id =
      matched
      |> Enum.map(& &1.space_id)
      |> Enum.uniq()
      |> then(fn ids ->
        if ids == [],
          do: %{},
          else: Repo.all(from s in Space, where: s.id in ^ids) |> Map.new(&{&1.id, &1})
      end)

    deleters_by_id = load_users_by_id(Enum.map(matched, &(&1.deleted_by || &1.updated_by)))
    subtree_apps_map = subtree_apps_by_root(workspace.id, Enum.map(matched, & &1.id))
    can_manage_apps? = Authz.can?(user, :manage_apps, workspace)

    Enum.map(matched, fn block ->
      title = block_title(block)
      deleted_at = block.deleted_at || block.updated_at || block.inserted_at
      deleter = Map.get(deleters_by_id, block.deleted_by || block.updated_by)
      space = Map.get(spaces_by_id, block.space_id)
      parent = block.parent_id && Map.get(blocks_by_id, block.parent_id)

      parent_title =
        if parent && parent.alive && Authz.can?(user, :view, parent),
          do: block_title(parent),
          else: nil

      space_name = if space && Authz.can?(user, :view, space), do: space.name, else: nil

      apps_in_subtree = Map.get(subtree_apps_map, block.id, [])

      can_restore =
        (apps_in_subtree == [] or
           (can_manage_apps? and
              Enum.all?(apps_in_subtree, &can_edit_bound_app_tables?(user, workspace.id, &1)))) and
          (Authz.can?(user, :edit_content, block) or Authz.can?(user, :recover_content, block))

      can_delete =
        (apps_in_subtree == [] or can_manage_apps?) and Authz.can?(user, :delete_content, block)

      %{
        kind: "block",
        id: block.id,
        blockType: Atom.to_string(block.type),
        title: title,
        icon: get_in(block.properties || %{}, ["icon"]),
        spaceName: space_name,
        isPersonal: space != nil and space.kind == "personal",
        parentId: block.parent_id,
        parentTitle: parent_title,
        tableId: nil,
        tableTitle: nil,
        deletedAt: deleted_at,
        deletedBy: serialize_actor(deleter),
        expiresAt: compute_expires_at(deleted_at, retention_days),
        canRestore: can_restore,
        canDelete: can_delete
      }
    end)
  end

  defp list_trashed_rows(user, workspace, q, retention_days) do
    rows_with_tables =
      Repo.all(
        from r in Row,
          join: t in Block,
          on: t.id == r.table_id and t.workspace_id == r.workspace_id,
          where: r.workspace_id == ^workspace.id and r.alive == false and t.alive == true,
          order_by: [desc: fragment("COALESCE(?, ?)", r.deleted_at, r.updated_at)],
          limit: 200,
          select: {r, t}
      )

    # Filter to tables the user can view (and for restricted rows, check row page view permission).
    restricted_ids =
      for {r, _t} <- rows_with_tables, r.restricted, do: r.id

    row_pages_by_id =
      if restricted_ids == [] do
        %{}
      else
        Repo.all(
          from b in Block, where: b.workspace_id == ^workspace.id and b.id in ^restricted_ids
        )
        |> Map.new(&{&1.id, &1})
      end

    Authz.preload_blocks(Enum.map(rows_with_tables, &elem(&1, 1)) ++ Map.values(row_pages_by_id))

    visible =
      Enum.filter(rows_with_tables, fn {row, table} ->
        if row.restricted do
          case Map.get(row_pages_by_id, row.id) do
            %Block{} = page -> Authz.can?(user, :view, page)
            nil -> false
          end
        else
          Authz.can?(user, :view, table)
        end
      end)

    spaces_by_id =
      visible
      |> Enum.map(fn {_r, t} -> t.space_id end)
      |> Enum.uniq()
      |> then(fn ids ->
        if ids == [],
          do: %{},
          else: Repo.all(from s in Space, where: s.id in ^ids) |> Map.new(&{&1.id, &1})
      end)

    deleters_by_id =
      load_users_by_id(Enum.map(visible, fn {r, _t} -> r.deleted_by || r.updated_by end))

    visible
    |> Enum.map(fn {row, table} ->
      deleted_at = row.deleted_at || row.updated_at || row.created_at || DateTime.utc_now()
      deleter = Map.get(deleters_by_id, row.deleted_by || row.updated_by)
      space = Map.get(spaces_by_id, table.space_id)
      space_name = if space && Authz.can?(user, :view, space), do: space.name, else: nil
      title = row.title |> to_string() |> String.trim()
      title = if title == "", do: "Untitled row", else: title
      table_title = block_title(table)

      %{
        kind: "row",
        id: row.id,
        blockType: "table_row",
        title: title,
        icon: nil,
        spaceName: space_name,
        isPersonal: space != nil and space.kind == "personal",
        parentId: table.id,
        parentTitle: table_title,
        tableId: table.id,
        tableTitle: table_title,
        deletedAt: deleted_at,
        deletedBy: serialize_actor(deleter),
        expiresAt: compute_expires_at(deleted_at, retention_days),
        canRestore: can_restore_row?(user, workspace, row, table, row_pages_by_id),
        canDelete: can_permanently_delete_row?(user, row, table, row_pages_by_id)
      }
    end)
    |> filter_by_query(q)
  end

  defp can_restore_block?(user, workspace, %Block{} = block) do
    subtree_apps = subtree_app_blocks(workspace.id, block)

    has_app_perm? =
      if subtree_apps != [] do
        Authz.can?(user, :manage_apps, workspace) and
          Enum.all?(subtree_apps, &can_edit_bound_app_tables?(user, workspace.id, &1))
      else
        true
      end

    has_app_perm? and
      (Authz.can?(user, :edit_content, block) or Authz.can?(user, :recover_content, block))
  end

  defp can_permanently_delete_block?(user, workspace, %Block{} = block) do
    involves_app? = block.type == :app or subtree_contains_app?(workspace.id, block.id)
    has_app_perm? = if involves_app?, do: Authz.can?(user, :manage_apps, workspace), else: true
    has_app_perm? and Authz.can?(user, :delete_content, block)
  end

  defp subtree_apps_by_root(_workspace_id, []), do: %{}

  defp subtree_apps_by_root(workspace_id, root_ids) do
    ws_bin = Ecto.UUID.dump!(workspace_id)
    root_bins = Enum.map(root_ids, &Ecto.UUID.dump!/1)

    sql = """
    WITH RECURSIVE tree(root_id, id, type, depth) AS (
      SELECT id, id, type::text, 0 FROM blocks WHERE workspace_id = $1 AND id = ANY($2::uuid[])
      UNION ALL
      SELECT t.root_id, b.id, b.type::text, t.depth + 1
      FROM blocks b
      JOIN tree t ON b.parent_id = t.id
      WHERE b.workspace_id = $1 AND t.depth < 64
    )
    SELECT DISTINCT root_id, id FROM tree WHERE type = 'app'
    """

    pairs =
      Repo.query!(sql, [ws_bin, root_bins]).rows
      |> Enum.map(fn [root_id, app_id] -> {Ecto.UUID.load!(root_id), Ecto.UUID.load!(app_id)} end)

    if pairs == [] do
      %{}
    else
      app_ids = pairs |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

      apps_by_id =
        Repo.all(from b in Block, where: b.workspace_id == ^workspace_id and b.id in ^app_ids)
        |> Map.new(&{&1.id, &1})

      Enum.reduce(pairs, %{}, fn {root_id, app_id}, acc ->
        case Map.get(apps_by_id, app_id) do
          nil -> acc
          app -> Map.update(acc, root_id, [app], &[app | &1])
        end
      end)
    end
  end

  defp subtree_app_blocks(workspace_id, %Block{} = block) do
    subtree_apps_by_root(workspace_id, [block.id]) |> Map.get(block.id, [])
  end

  defp subtree_contains_app?(workspace_id, root_block_id) do
    ws_bin = Ecto.UUID.dump!(workspace_id)
    root_bin = Ecto.UUID.dump!(root_block_id)

    sql = """
    WITH RECURSIVE tree(id, type, depth) AS (
      SELECT id, type::text, 0 FROM blocks WHERE workspace_id = $1 AND id = $2
      UNION ALL
      SELECT b.id, b.type::text, t.depth + 1
      FROM blocks b
      JOIN tree t ON b.parent_id = t.id
      WHERE b.workspace_id = $1 AND t.depth < 64
    )
    SELECT EXISTS (SELECT 1 FROM tree WHERE type = 'app')
    """

    match?(%{rows: [[true]]}, Repo.query!(sql, [ws_bin, root_bin]))
  end

  defp can_edit_bound_app_tables?(user, workspace_id, %Block{properties: %{"tables" => tables}})
       when is_list(tables) do
    Enum.all?(tables, fn
      %{"tableId" => table_id} when is_binary(table_id) ->
        case Repo.get_by(Block, id: table_id, workspace_id: workspace_id) do
          %Block{} = table -> Authz.can?(user, :edit_content, table)
          nil -> true
        end

      _ ->
        true
    end)
  end

  defp can_edit_bound_app_tables?(_user, _workspace_id, _block), do: true

  defp can_restore_row?(user, _workspace, row, table, row_pages_by_id \\ nil) do
    case row_auth_target(row, table, row_pages_by_id) do
      nil ->
        false

      target ->
        Authz.can?(user, :edit_content, target) or Authz.can?(user, :recover_content, target)
    end
  end

  defp can_permanently_delete_row?(user, row, table, row_pages_by_id \\ nil) do
    case row_auth_target(row, table, row_pages_by_id) do
      nil -> false
      target -> Authz.can?(user, :delete_content, target)
    end
  end

  defp row_auth_target(%Row{restricted: true} = row, _table, row_pages_by_id) do
    if is_map(row_pages_by_id),
      do: Map.get(row_pages_by_id, row.id),
      else: Repo.get_by(Block, workspace_id: row.workspace_id, id: row.id)
  end

  defp row_auth_target(_row, table, _row_pages_by_id), do: table

  defp do_restore_block(user, workspace, block) do
    reattach_parent =
      case block.parent_id do
        nil ->
          nil

        parent_id ->
          case Repo.get_by(Block, workspace_id: workspace.id, id: parent_id) do
            %Block{alive: true} = parent ->
              if all_ancestors_alive?(workspace.id, parent),
                do: parent,
                else: nil

            _ ->
              nil
          end
      end

    # Refuse detaching a child out of a deleted restricted/app boundary: detaching as `inherit`
    # would leak restricted content to the Space, while detaching as `restricted` would drop
    # inherited grants and lock out the person restoring it.
    if is_nil(reattach_parent) and not is_nil(block.parent_id) and
         block.permission_mode != "restricted" and
         had_restricted_or_app_ancestor?(workspace.id, block) do
      {:error, :restore_parent_first}
    else
      do_restore_block_committed(user, workspace, block, reattach_parent)
    end
  end

  defp do_restore_block_committed(user, workspace, block, reattach_parent) do
    {:ok, restored} =
      Events.transaction(fn ->
        new_parent_id = if reattach_parent, do: reattach_parent.id, else: nil

        restored =
          PageSync.changing_access(workspace.id, [{:resource, block.id}], fn ->
            restored =
              block
              |> Block.system_changeset(%{
                alive: true,
                deleted_at: nil,
                deleted_by: nil,
                parent_id: new_parent_id,
                updated_by: user.id
              })
              |> Repo.update!()

            if reattach_parent do
              children =
                if restored.id in (reattach_parent.children || []) do
                  reattach_parent.children
                else
                  (reattach_parent.children || []) ++ [restored.id]
                end

              reattach_parent
              |> Block.system_changeset(%{children: children, updated_by: user.id})
              |> Repo.update!()
            end

            if restored.type == :table do
              from(v in Block,
                where:
                  v.workspace_id == ^workspace.id and v.parent_id == ^restored.id and
                    v.type == :table_view and v.alive == false
              )
              |> Repo.update_all(
                set: [
                  alive: true,
                  deleted_at: nil,
                  deleted_by: nil,
                  updated_by: user.id,
                  updated_at: DateTime.utc_now()
                ]
              )
            end

            if is_nil(new_parent_id) do
              space = Repo.get(Space, restored.space_id)

              if (space && space.kind == "personal") and space.owner_user_id == user.id do
                Sidebar.add_page_to_private!(workspace, user, restored.id)
              end
            end

            restored
          end)

        restored
      end)

    Search.sync_resource_subtree(workspace.id, restored.id)
    LiveQueries.changed(workspace.id)

    if restored.type == :table do
      Tables.Changes.notify_changed(restored.id)
      broadcast_table_changed(workspace.id, restored.id, user.id, [])
    end

    {:ok,
     %{
       kind: "block",
       id: restored.id,
       blockType: Atom.to_string(restored.type),
       parentId: restored.parent_id
     }}
  end

  defp collect_subtree_ids(workspace_id, root_block_id) do
    ws_bin = Ecto.UUID.dump!(workspace_id)
    root_bin = Ecto.UUID.dump!(root_block_id)

    sql = """
    WITH RECURSIVE edges(parent_id, child_id) AS (
      SELECT parent_id, id FROM blocks WHERE workspace_id = $1 AND parent_id IS NOT NULL
      UNION ALL
      SELECT page_id, branch_page_id FROM branches WHERE workspace_id = $1
      UNION ALL
      SELECT table_id, id FROM table_rows WHERE workspace_id = $1
    ),
    tree(id) AS (
      SELECT id FROM blocks WHERE workspace_id = $1 AND id = $2
      UNION
      SELECT e.child_id
      FROM edges AS e
      JOIN tree ON e.parent_id = tree.id
    )
    SELECT id FROM tree
    """

    Repo.query!(sql, [ws_bin, root_bin]).rows
    |> Enum.map(fn [raw_id] -> Ecto.UUID.load!(raw_id) end)
    |> Enum.uniq()
  end

  defp collect_app_blob_hashes(workspace_id, block_ids) do
    if block_ids == [] do
      []
    else
      ws_bin = Ecto.UUID.dump!(workspace_id)
      id_bins = Enum.map(block_ids, &Ecto.UUID.dump!/1)

      sql = """
      SELECT d.functions_blob_hash, d.ui_blob_hashes
      FROM app_deployments AS d
      WHERE d.workspace_id = $1 AND d.app_block_id = ANY($2)
      """

      Repo.query!(sql, [ws_bin, id_bins]).rows
      |> Enum.flat_map(fn [fn_hash, ui_hashes] ->
        ui_vals = if is_map(ui_hashes), do: Map.values(ui_hashes), else: []
        [fn_hash | ui_vals]
      end)
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()
    end
  end

  defp delete_subtree_records!(_workspace_id, []), do: :ok

  defp delete_subtree_records!(workspace_id, ids) do
    ws_bin = Ecto.UUID.dump!(workspace_id)
    id_bins = Enum.map(ids, &Ecto.UUID.dump!/1)

    # Remove references from any surviving parent's children array.
    Repo.query!(
      """
      UPDATE blocks
      SET children = ARRAY(
        SELECT c FROM unnest(children) AS c WHERE NOT (c = ANY($2))
      )
      WHERE workspace_id = $1
        AND id <> ALL($2)
        AND children && $2
      """,
      [ws_bin, id_bins]
    )

    # Delete conversations (and cascaded messages/reads/threads) owned by these blocks.
    Repo.query!(
      """
      DELETE FROM conversations
      WHERE workspace_id = $1
        AND (id = ANY($2) OR parent_conversation_id = ANY($2))
      """,
      [ws_bin, id_bins]
    )

    # Delete resource-scoped role bindings, search docs, page versions, access losses, and history.
    Repo.query!(
      """
      DELETE FROM permission_role_bindings
      WHERE workspace_id = $1 AND scope_type = 'resource' AND scope_id = ANY($2)
      """,
      [ws_bin, id_bins]
    )

    Repo.query!(
      """
      DELETE FROM search_documents
      WHERE workspace_id = $1 AND (resource_id = ANY($2) OR entity_id = ANY($2))
      """,
      [ws_bin, id_bins]
    )

    Repo.query!(
      "DELETE FROM page_edits WHERE workspace_id = $1 AND (page_id = ANY($2) OR block_id = ANY($2))",
      [ws_bin, id_bins]
    )

    Repo.query!(
      "DELETE FROM block_versions WHERE workspace_id = $1 AND block_id = ANY($2)",
      [ws_bin, id_bins]
    )

    Repo.query!(
      "DELETE FROM page_versions WHERE workspace_id = $1 AND page_id = ANY($2)",
      [ws_bin, id_bins]
    )

    Repo.query!(
      "DELETE FROM page_access_losses WHERE workspace_id = $1 AND page_id = ANY($2)",
      [ws_bin, id_bins]
    )

    # Delete the blocks themselves (FK ON DELETE CASCADE removes table_rows, table_fields,
    # table_field_options, branches, agents, apps, app_deployments, sidebar_items, etc.).
    Repo.query!(
      "DELETE FROM blocks WHERE workspace_id = $1 AND id = ANY($2)",
      [ws_bin, id_bins]
    )

    :ok
  end

  defp has_dead_ancestor?(block, dead_ids, blocks_by_id),
    do: has_dead_ancestor?(block.parent_id, dead_ids, blocks_by_id, MapSet.new([block.id]), 0)

  defp has_dead_ancestor?(nil, _dead_ids, _blocks_by_id, _seen, _depth), do: false
  defp has_dead_ancestor?(_parent_id, _dead_ids, _blocks_by_id, _seen, 64), do: false

  defp has_dead_ancestor?(parent_id, dead_ids, blocks_by_id, seen, depth) do
    cond do
      MapSet.member?(dead_ids, parent_id) ->
        true

      MapSet.member?(seen, parent_id) ->
        false

      true ->
        case Map.get(blocks_by_id, parent_id) do
          %Block{alive: false} ->
            true

          %Block{alive: true, parent_id: next_parent_id} ->
            has_dead_ancestor?(
              next_parent_id,
              dead_ids,
              blocks_by_id,
              MapSet.put(seen, parent_id),
              depth + 1
            )

          nil ->
            false
        end
    end
  end

  defp all_ancestors_alive?(workspace_id, block),
    do: all_ancestors_alive?(workspace_id, block.parent_id, MapSet.new([block.id]), 0)

  defp had_restricted_or_app_ancestor?(workspace_id, block),
    do:
      had_restricted_or_app_ancestor?(
        workspace_id,
        block.parent_id,
        MapSet.new([block.id]),
        0
      )

  defp had_restricted_or_app_ancestor?(_workspace_id, nil, _seen, _depth), do: false
  defp had_restricted_or_app_ancestor?(_workspace_id, _parent_id, _seen, 64), do: true

  defp had_restricted_or_app_ancestor?(workspace_id, parent_id, seen, depth) do
    if MapSet.member?(seen, parent_id) do
      false
    else
      case Repo.one(
             from b in Block,
               where: b.workspace_id == ^workspace_id and b.id == ^parent_id,
               select: {b.permission_mode, b.type, b.parent_id}
           ) do
        {"restricted", _, _} ->
          true

        {_, :app, _} ->
          true

        {_, _, next_parent_id} ->
          had_restricted_or_app_ancestor?(
            workspace_id,
            next_parent_id,
            MapSet.put(seen, parent_id),
            depth + 1
          )

        nil ->
          false
      end
    end
  end

  defp all_ancestors_alive?(_workspace_id, nil, _seen, _depth), do: true
  defp all_ancestors_alive?(_workspace_id, _parent_id, _seen, 64), do: false

  defp all_ancestors_alive?(workspace_id, parent_id, seen, depth) do
    if MapSet.member?(seen, parent_id) do
      false
    else
      case Repo.one(
             from b in Block,
               where: b.workspace_id == ^workspace_id and b.id == ^parent_id,
               select: {b.alive, b.parent_id}
           ) do
        {true, next_parent_id} ->
          all_ancestors_alive?(
            workspace_id,
            next_parent_id,
            MapSet.put(seen, parent_id),
            depth + 1
          )

        _ ->
          false
      end
    end
  end

  defp load_users_by_id(ids) do
    ids = ids |> Enum.filter(&is_binary/1) |> Enum.uniq()

    if ids == [] do
      %{}
    else
      Repo.all(from u in WorkspaceUser, where: u.id in ^ids)
      |> Map.new(&{&1.id, &1})
    end
  end

  defp serialize_actor(nil), do: nil

  defp serialize_actor(%WorkspaceUser{} = u),
    do: %{id: u.id, name: u.name, email: u.email}

  defp compute_expires_at(_deleted_at, nil), do: nil
  defp compute_expires_at(nil, _days), do: nil

  defp compute_expires_at(%DateTime{} = deleted_at, days) when is_integer(days),
    do: DateTime.add(deleted_at, days, :day)

  defp sort_timestamp(%DateTime{} = dt), do: dt
  defp sort_timestamp(_), do: ~U[1970-01-01 00:00:00Z]

  defp block_title(%Block{text: text, type: type}) do
    trimmed = text |> to_string() |> String.trim()

    if trimmed != "" do
      trimmed
    else
      case type do
        :table -> "Untitled table"
        :conversation -> "Untitled channel"
        :agent -> "Untitled agent"
        :app -> "Untitled app"
        _ -> "Untitled"
      end
    end
  end

  defp filter_by_query(items, ""), do: items

  defp filter_by_query(items, q) do
    Enum.filter(items, fn item ->
      haystack =
        [item.title, item.tableTitle, item.parentTitle, item.spaceName]
        |> Enum.reject(&is_nil/1)
        |> Enum.join(" ")
        |> String.downcase()

      String.contains?(haystack, q)
    end)
  end

  defp broadcast_table_changed(workspace_id, table_id, actor_id, row_ids) do
    payload = %{
      type: "table_changed",
      workspaceId: workspace_id,
      tableId: table_id,
      changedAt: DateTime.utc_now(),
      actorId: actor_id,
      clientTransactionId: nil,
      rowIds: row_ids
    }

    for page_id <- Blocks.containing_page_ids(workspace_id, [table_id]) do
      BackendWeb.Endpoint.broadcast(
        "page:#{page_id}",
        "table_changed",
        Map.put(payload, :pageId, page_id)
      )
    end
  end

  defp cast_uuid(id) when is_binary(id), do: Ecto.UUID.cast(id)
  defp cast_uuid(_), do: :error
end
