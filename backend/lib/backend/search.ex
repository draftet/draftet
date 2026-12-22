defmodule Backend.Search do
  @moduledoc """
  Workspace global search facade.

  Dispatches indexing (via the deduplicating per-workspace `Backend.Search.Queue`) and queries to
  the configured `Backend.Search.Backend` (`Backend.Search.Postgres` by default, or
  `Backend.Search.Meilisearch`), while enforcing exact `Backend.Authz` permissions in two stages:
  structural pre-filtering in the search engine followed by authoritative Elixir verification.
  """

  alias Backend.Accounts.WorkspaceUser
  alias Backend.Messages.Message
  alias Backend.Operations.Transaction
  alias Backend.Search.{Document, Indexer, Permissions, Postgres, Queue}

  @default_limit 20
  @max_limit 50
  @max_query_chars 200
  @max_filter_batches 10
  @max_filter_budget_ms 1_500

  @row_commands ~w(
    createTableRow deleteTableRow restoreTableRow duplicateTableRow
    reorderTableRow moveTableRow permanentlyDeleteTableRow
    setTableCell addTableRelation removeTableRelation
  )

  @table_schema_row_commands ~w(
    deleteTableField restoreTableField permanentlyDeleteTableField convertTableField
    updateTableFieldOption deleteTableFieldOption restoreTableFieldOption
  )

  @ignored_commands ~w(
    pageOpened sidebarAddPrivatePage sidebarAddFavorite
    sidebarSetLayout sidebarMoveItem sidebarRemoveItem
  )

  def backend do
    Application.get_env(:backend, __MODULE__, [])
    |> Keyword.get(:backend, Postgres)
  end

  def ensure_ready, do: backend().ensure_ready()

  def flush(workspace_id, timeout \\ 15_000), do: Queue.flush(workspace_id, timeout)

  def reindex_workspace(workspace_id, backend_mod \\ backend()) do
    Indexer.reindex_workspace(workspace_id, backend_mod)
  end

  def reindex_all(backend_mod \\ backend()) do
    import Ecto.Query

    Backend.Repo.all(from w in Backend.Workspaces.Workspace, select: w.id)
    |> Enum.each(&reindex_workspace(&1, backend_mod))

    :ok
  end

  @doc """
  Searches a workspace as `user`, returning up to `limit` permission-verified results.
  """
  def search(%WorkspaceUser{} = user, workspace_id, query, opts \\ []) do
    backend_mod = Keyword.get(opts, :backend, backend())
    trimmed = (query || "") |> String.trim() |> String.slice(0, @max_query_chars)
    limit = opts |> Keyword.get(:limit, @default_limit) |> max(1) |> min(@max_limit)

    kinds =
      case Keyword.get(opts, :kinds) do
        list when is_list(list) -> Enum.filter(list, &(&1 in Document.kinds()))
        _ -> nil
      end

    space_id =
      case Keyword.get(opts, :space_id) do
        id when is_binary(id) ->
          case Ecto.UUID.cast(id) do
            {:ok, uuid} -> uuid
            :error -> nil
          end

        _ ->
          nil
      end

    if trimmed == "" do
      {:ok, []}
    else
      scope = Permissions.scope_for(user, workspace_id)

      if scope.empty? do
        {:ok, []}
      else
        fetch_authorized_results(
          backend_mod,
          user,
          workspace_id,
          trimmed,
          scope,
          kinds,
          space_id,
          limit
        )
      end
    end
  end

  defp fetch_authorized_results(
         backend_mod,
         user,
         workspace_id,
         query,
         scope,
         kinds,
         space_id,
         limit
       ) do
    batch_size = max(limit * 3, 40)
    deadline = System.monotonic_time(:millisecond) + @max_filter_budget_ms

    case paginate_authorized(
           backend_mod,
           user,
           workspace_id,
           query,
           scope,
           kinds,
           space_id,
           limit,
           batch_size,
           0,
           0,
           deadline,
           []
         ) do
      {:ok, authorized} ->
        highlighted = backend_mod.highlight_hits(workspace_id, query, authorized)
        {:ok, Enum.map(highlighted, &serialize_hit/1)}

      {:error, _} = err ->
        err
    end
  end

  defp paginate_authorized(
         backend_mod,
         user,
         workspace_id,
         query,
         scope,
         kinds,
         space_id,
         limit,
         batch_size,
         offset,
         batch_num,
         deadline,
         acc
       ) do
    remaining = limit - length(acc)

    if remaining <= 0 or batch_num >= @max_filter_batches or
         (batch_num > 0 and System.monotonic_time(:millisecond) >= deadline) do
      {:ok, acc}
    else
      opts = [kinds: kinds, space_id: space_id, limit: batch_size, offset: offset]

      case backend_mod.search(workspace_id, query, scope, opts) do
        {:ok, []} ->
          {:ok, acc}

        {:ok, batch} ->
          more = Permissions.filter_authorized(user, workspace_id, batch, remaining)
          next_acc = acc ++ more

          if length(next_acc) >= limit or length(batch) < batch_size do
            {:ok, next_acc}
          else
            paginate_authorized(
              backend_mod,
              user,
              workspace_id,
              query,
              scope,
              kinds,
              space_id,
              limit,
              batch_size,
              offset + batch_size,
              batch_num + 1,
              deadline,
              next_acc
            )
          end

        {:error, reason} ->
          if acc == [], do: {:error, reason}, else: {:ok, acc}
      end
    end
  end

  @doc "Enqueues incremental indexing for blocks, subtrees, and rows touched by committed transactions."
  def sync_transactions(transactions) when is_list(transactions) do
    transactions
    |> Enum.group_by(& &1.workspace_id)
    |> Enum.each(fn {workspace_id, ws_txs} ->
      %{blocks: blocks, subtrees: subtrees, rows: rows, table_rows: table_rows} =
        classify_transactions(ws_txs)

      if subtrees != [], do: Queue.enqueue(workspace_id, {:subtrees, subtrees})
      if blocks != [], do: Queue.enqueue(workspace_id, {:blocks, blocks})
      if table_rows != [], do: Queue.enqueue(workspace_id, {:table_rows, table_rows})
      if rows != [], do: Queue.enqueue(workspace_id, {:rows, rows})
    end)

    :ok
  end

  def sync_block(workspace_id, block_id) when is_binary(block_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(block_id) do
      Queue.enqueue(workspace_id, {:blocks, [uuid]})
    end

    :ok
  end

  def sync_resource_subtree(workspace_id, resource_id) when is_binary(resource_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(resource_id) do
      Queue.enqueue(workspace_id, {:subtrees, [uuid]})
    end

    :ok
  end

  def sync_rows(workspace_id, row_ids) when is_list(row_ids) do
    uuids = valid_uuids(row_ids)
    if uuids != [], do: Queue.enqueue(workspace_id, {:rows, uuids})
    :ok
  end

  def sync_table_rows(workspace_id, table_id) when is_binary(table_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(table_id) do
      Queue.enqueue(workspace_id, {:table_rows, [uuid]})
    end

    :ok
  end

  def sync_channel_messages(workspace_id, channel_id) when is_binary(channel_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(channel_id) do
      Queue.enqueue(workspace_id, {:channel_messages, [uuid]})
    end

    :ok
  end

  def sync_message(%Message{workspace_id: workspace_id, id: message_id}) do
    Queue.enqueue(workspace_id, {:message_upsert, message_id})
    :ok
  end

  def delete_message(workspace_id, message_id) when is_binary(message_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(message_id) do
      Queue.enqueue(workspace_id, {:message_delete, uuid})
    end

    :ok
  end

  def delete_workspace(workspace_id) when is_binary(workspace_id) do
    Queue.enqueue(workspace_id, :delete_workspace)
    :ok
  end

  # ---------------------------------------------------------------------------
  # Transaction Classification
  # ---------------------------------------------------------------------------

  defp classify_transactions(transactions) do
    initial = %{
      blocks: MapSet.new(),
      subtrees: MapSet.new(),
      rows: MapSet.new(),
      table_rows: MapSet.new()
    }

    result =
      Enum.reduce(transactions, initial, fn
        %Transaction{operations: operations}, acc when is_list(operations) ->
          Enum.reduce(operations, acc, &classify_operation/2)

        _, acc ->
          acc
      end)

    %{
      blocks: MapSet.to_list(result.blocks),
      subtrees: MapSet.to_list(result.subtrees),
      rows: MapSet.to_list(result.rows),
      table_rows: MapSet.to_list(result.table_rows)
    }
  end

  defp classify_operation(op, acc) do
    cmd = op.command
    args = op.args || %{}
    ptr_block_id = pointer_block_id(op.pointer)
    ptr_any_id = pointer_id(op.pointer)

    cond do
      cmd in @ignored_commands ->
        acc

      cmd == "setParent" ->
        acc
        |> put_uuids(:subtrees, [ptr_block_id])
        |> put_uuids(:blocks, [arg(args, "parentId"), arg(args, "parent_id")])

      cmd in ["listAfter", "listBefore"] ->
        # Moving a child block under a new parent can reparent a resource subtree.
        acc
        |> put_uuids(:subtrees, [arg(args, "id")])
        |> put_uuids(:blocks, [ptr_block_id])

      cmd == "update" and alive_or_structural_change?(args) ->
        acc
        |> put_uuids(:subtrees, [ptr_block_id])

      cmd == "set" and alive_false?(args) ->
        acc
        |> put_uuids(:subtrees, [ptr_block_id])

      cmd in @table_schema_row_commands ->
        acc
        |> put_uuids(:table_rows, [arg(args, "tableId"), ptr_block_id])
        |> put_uuids(:blocks, [arg(args, "tableId"), ptr_block_id])

      cmd in @row_commands ->
        acc
        |> put_uuids(:rows, [arg(args, "rowId"), ptr_any_id])
        |> put_uuids(:blocks, [
          arg(args, "tableId"),
          arg(args, "sourceTableId"),
          arg(args, "targetTableId")
        ])

      true ->
        ids =
          [
            ptr_block_id,
            arg(args, "id"),
            arg(args, "rowId"),
            arg(args, "tableId")
          ] ++ List.wrap(arg(args, "ids"))

        put_uuids(acc, :blocks, ids)
    end
  end

  defp pointer_block_id(%{"table" => "block", "id" => id}), do: id
  defp pointer_block_id(%{table: "block", id: id}), do: id
  defp pointer_block_id(_), do: nil

  defp pointer_id(%{"id" => id}), do: id
  defp pointer_id(%{id: id}), do: id
  defp pointer_id(_), do: nil

  defp arg(args, key) when is_map(args) do
    case Map.fetch(args, key) do
      {:ok, val} -> val
      :error -> Map.get(args, String.to_existing_atom(key))
    end
  rescue
    ArgumentError -> nil
  end

  defp alive_or_structural_change?(args) when is_map(args) do
    Map.has_key?(args, "alive") or Map.has_key?(args, :alive) or
      Map.has_key?(args, "permission_mode") or Map.has_key?(args, :permission_mode) or
      Map.has_key?(args, "permissionMode") or
      Map.has_key?(args, "space_id") or Map.has_key?(args, "spaceId")
  end

  defp alive_false?(args) when is_map(args) do
    Map.get(args, "alive") == false or Map.get(args, :alive) == false
  end

  defp put_uuids(acc, key, values) do
    uuids = valid_uuids(values)
    Map.update!(acc, key, &MapSet.union(&1, MapSet.new(uuids)))
  end

  defp valid_uuids(values) do
    values
    |> Enum.reduce([], fn
      id, acc when is_binary(id) ->
        case Ecto.UUID.cast(id) do
          {:ok, uuid} -> [uuid | acc]
          :error -> acc
        end

      _, acc ->
        acc
    end)
    |> Enum.uniq()
  end

  defp serialize_hit(hit) do
    meta = hit.metadata || %{}

    %{
      id: hit.id,
      kind: hit.kind,
      entityId: hit.entity_id,
      resourceId: hit.resource_id,
      spaceId: hit.space_id,
      title: hit.title,
      titleHighlight: hit.title_highlight || hit.title,
      snippet: hit.snippet || "",
      icon: meta["icon"],
      parentTitle: meta["parentTitle"],
      tableId: meta["tableId"],
      rowNumber: meta["rowNumber"],
      conversationId: meta["conversationId"],
      threadId: meta["threadId"],
      parentMessageId: meta["parentMessageId"],
      authorName: meta["authorName"],
      updatedAt:
        case hit.doc_updated_at do
          %DateTime{} = dt -> DateTime.to_iso8601(dt)
          iso when is_binary(iso) -> iso
          _ -> nil
        end
    }
  end
end
