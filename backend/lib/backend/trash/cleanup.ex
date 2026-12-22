defmodule Backend.Trash.Cleanup do
  @moduledoc """
  Periodic garbage collector for soft-deleted workspace content past each workspace's
  `trash_retention_days` policy.

  Purges in bounded batches:
  - expired soft-deleted structural and content `blocks` (and their subtrees, branches, history,
    conversations, and unreferenced app blobs via `Backend.Trash.purge_block_subtree!/2`);
  - expired soft-deleted `table_rows` (including their row pages);
  - expired soft-deleted `table_fields` and `table_field_options`;
  - expired soft-deleted `messages` that have no surviving live replies.
  """

  import Ecto.Query

  alias Backend.{LiveQueries, Repo, Search, Trash, Usage}
  alias Backend.Blocks.Block
  alias Backend.Tables.{Field, FieldOption, Row}
  alias Backend.Workspaces.Workspace

  @default_batch_size 100
  @max_batches_per_workspace 25

  def run(opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    batch_size = Keyword.get(opts, :batch_size, @default_batch_size)
    workspace_id = Keyword.get(opts, :workspace_id)

    workspaces =
      from(w in Workspace,
        where: not is_nil(w.trash_retention_days),
        select: %{id: w.id, trash_retention_days: w.trash_retention_days}
      )
      |> then(fn query ->
        if is_binary(workspace_id), do: where(query, [w], w.id == ^workspace_id), else: query
      end)
      |> Repo.all()

    Enum.reduce(
      workspaces,
      %{workspaces: 0, blocks: 0, rows: 0, fields: 0, options: 0, messages: 0},
      fn ws, acc ->
        cutoff = DateTime.add(now, -ws.trash_retention_days, :day)
        stats = cleanup_workspace(ws.id, cutoff, batch_size)

        if stats.blocks + stats.rows + stats.fields + stats.options + stats.messages > 0 do
          LiveQueries.changed(ws.id)
          Usage.reconcile_workspace!(ws.id)
        end

        %{
          workspaces: acc.workspaces + 1,
          blocks: acc.blocks + stats.blocks,
          rows: acc.rows + stats.rows,
          fields: acc.fields + stats.fields,
          options: acc.options + stats.options,
          messages: acc.messages + stats.messages
        }
      end
    )
  end

  defp cleanup_workspace(workspace_id, cutoff, batch_size) do
    blocks = sweep_blocks(workspace_id, cutoff, batch_size, 0, 0)
    rows = sweep_rows(workspace_id, cutoff, batch_size, 0, 0)
    fields = sweep_fields(workspace_id, cutoff, batch_size)
    options = sweep_field_options(workspace_id, cutoff, batch_size)
    messages = sweep_messages(workspace_id, cutoff, batch_size)

    %{blocks: blocks, rows: rows, fields: fields, options: options, messages: messages}
  end

  defp sweep_blocks(_workspace_id, _cutoff, _batch_size, batches, count)
       when batches >= @max_batches_per_workspace,
       do: count

  defp sweep_blocks(workspace_id, cutoff, batch_size, batches, count) do
    ids =
      Repo.all(
        from b in Block,
          where:
            b.workspace_id == ^workspace_id and b.alive == false and b.table_row == false and
              fragment("COALESCE(?, ?)", b.deleted_at, b.updated_at) <= ^cutoff,
          order_by: [asc: fragment("COALESCE(?, ?)", b.deleted_at, b.updated_at)],
          limit: ^batch_size,
          select: b.id
      )

    if ids == [] do
      count
    else
      purged =
        Enum.reduce(ids, 0, fn id, acc ->
          {:ok, n} = Trash.purge_block_subtree!(workspace_id, id)
          acc + n
        end)

      if length(ids) < batch_size do
        count + purged
      else
        sweep_blocks(workspace_id, cutoff, batch_size, batches + 1, count + purged)
      end
    end
  end

  defp sweep_rows(_workspace_id, _cutoff, _batch_size, batches, count)
       when batches >= @max_batches_per_workspace,
       do: count

  defp sweep_rows(workspace_id, cutoff, batch_size, batches, count) do
    expired_rows =
      Repo.all(
        from r in Row,
          where:
            r.workspace_id == ^workspace_id and r.alive == false and
              fragment("COALESCE(?, ?, ?)", r.deleted_at, r.updated_at, r.created_at) <= ^cutoff,
          order_by: [asc: fragment("COALESCE(?, ?, ?)", r.deleted_at, r.updated_at, r.created_at)],
          limit: ^batch_size,
          select: {r.id, r.table_id}
      )

    if expired_rows == [] do
      count
    else
      row_ids = Enum.map(expired_rows, &elem(&1, 0))
      ws_bin = Ecto.UUID.dump!(workspace_id)
      row_bins = Enum.map(row_ids, &Ecto.UUID.dump!/1)

      # Delete any row page blocks (and their subtrees) first.
      for row_id <- row_ids do
        Trash.purge_block_subtree!(workspace_id, row_id)
      end

      {deleted_count, _} =
        Repo.delete_all(
          from r in Row,
            where: r.workspace_id == ^workspace_id and r.id in ^row_ids and r.alive == false
        )

      Repo.query!(
        "DELETE FROM search_documents WHERE workspace_id = $1 AND (resource_id = ANY($2) OR entity_id = ANY($2))",
        [ws_bin, row_bins]
      )

      Search.sync_rows(workspace_id, row_ids)

      if length(expired_rows) < batch_size do
        count + deleted_count
      else
        sweep_rows(workspace_id, cutoff, batch_size, batches + 1, count + deleted_count)
      end
    end
  end

  defp sweep_fields(workspace_id, cutoff, batch_size) do
    ids =
      Repo.all(
        from f in Field,
          where:
            f.workspace_id == ^workspace_id and f.alive == false and
              fragment("COALESCE(?, ?)", f.deleted_at, f.updated_at) <= ^cutoff,
          limit: ^batch_size,
          select: f.id
      )

    if ids == [] do
      0
    else
      {deleted_count, _} =
        Repo.delete_all(
          from f in Field,
            where: f.workspace_id == ^workspace_id and f.id in ^ids and f.alive == false
        )

      deleted_count
    end
  end

  defp sweep_field_options(workspace_id, cutoff, batch_size) do
    ids =
      Repo.all(
        from o in FieldOption,
          where:
            o.workspace_id == ^workspace_id and o.alive == false and o.updated_at <= ^cutoff,
          limit: ^batch_size,
          select: o.id
      )

    if ids == [] do
      0
    else
      {deleted_count, _} =
        Repo.delete_all(
          from o in FieldOption,
            where: o.workspace_id == ^workspace_id and o.id in ^ids and o.alive == false
        )

      deleted_count
    end
  end

  defp sweep_messages(workspace_id, cutoff, batch_size) do
    ws_bin = Ecto.UUID.dump!(workspace_id)

    # Only purge soft-deleted messages that do not have any live replies referencing them
    # (via a thread conversation whose parent_message_id is this message).
    sql = """
    DELETE FROM messages
    WHERE id IN (
      SELECT m.id
      FROM messages AS m
      WHERE m.workspace_id = $1
        AND m.deleted_at IS NOT NULL
        AND m.deleted_at <= $2
        AND NOT EXISTS (
          SELECT 1
          FROM conversations AS thread
          JOIN messages AS reply
            ON reply.conversation_id = thread.id AND reply.deleted_at IS NULL
          WHERE thread.parent_message_id = m.id
        )
      ORDER BY m.deleted_at ASC
      LIMIT $3
    )
    """

    Repo.query!(sql, [ws_bin, cutoff, batch_size]).num_rows
  end
end
