defmodule Backend.Search.Indexer do
  @moduledoc """
  Extracts normalized search documents (pages + block bodies, tables, paged and pageless table
  rows + cell text, channels, messages, apps, agents) with their exact structural permission
  metadata (`space_id`, `permission_root_id`, `app_ancestor_id`, `ancestor_ids`, `resource_id`)
  and dispatches upserts/deletes to the configured `Backend.Search.Backend`.
  """

  import Ecto.Query

  alias Backend.Blocks.Block
  alias Backend.Branches
  alias Backend.Messages.{Conversation, Message}
  alias Backend.Repo
  alias Backend.Search
  alias Backend.Search.Document
  alias Backend.Tables.{Field, FieldOption, Row}

  @resource_types [:page, :table, :conversation, :agent, :app]
  @max_body_chars 32_000
  @max_depth 64
  @batch_size 200

  @doc """
  Reindexes an entire workspace cleanly in bounded batches without clearing search first.
  Uses a recursive CTE to include only blocks whose entire ancestor chain is alive and excludes
  branch copies, then sweeps stale documents older than `started_at`.
  """
  def reindex_workspace(workspace_id, backend \\ Search.backend()) do
    started_at = DateTime.utc_now()
    alive_resources = list_alive_tree_resources(workspace_id)

    non_row_resource_ids =
      alive_resources
      |> Enum.reject(& &1.table_row)
      |> Enum.map(& &1.id)

    alive_table_ids =
      alive_resources
      |> Enum.filter(&(&1.type == "table"))
      |> Enum.map(& &1.id)

    alive_channel_ids =
      alive_resources
      |> Enum.filter(&(&1.type == "conversation"))
      |> Enum.map(& &1.id)

    with :ok <- upsert_resource_chunks(workspace_id, non_row_resource_ids, backend),
         :ok <- upsert_table_row_chunks(workspace_id, alive_table_ids, backend),
         :ok <- upsert_channel_message_chunks(workspace_id, alive_channel_ids, backend) do
      backend.delete_older_than(workspace_id, started_at)
    end
  end

  @doc """
  Incrementally syncs a set of changed block IDs (pages, content blocks, tables, rows, channels,
  apps, agents) into the active search backend.
  """
  def sync_blocks(workspace_id, block_ids, backend \\ Search.backend())
  def sync_blocks(_workspace_id, [], _backend), do: :ok

  def sync_blocks(workspace_id, block_ids, backend) do
    ids = valid_uuids(block_ids)

    if ids == [] do
      :ok
    else
      resource_ids = resolve_affected_resource_ids(workspace_id, ids)

      if resource_ids == [] do
        :ok
      else
        sync_resources(workspace_id, resource_ids, backend)
      end
    end
  end

  @doc """
  Reindexes a resource and its entire descendant subtree (e.g. after moving spaces, reparenting,
  toggling restricted, or trashing/restoring a page, table, or channel).
  """
  def sync_subtree(workspace_id, root_id, backend \\ Search.backend()) do
    case Ecto.UUID.cast(root_id) do
      {:ok, uuid} ->
        subtree_ids = collect_subtree_ids(workspace_id, [uuid], MapSet.new(), 0)
        sync_resources(workspace_id, subtree_ids, backend)

        table_ids =
          Repo.all(
            from b in Block,
              where: b.workspace_id == ^workspace_id and b.id in ^subtree_ids and b.type == :table,
              select: b.id
          )

        if table_ids != [] do
          sync_table_rows(workspace_id, table_ids, backend)
        end

        channel_ids =
          Repo.all(
            from c in Conversation,
              where:
                c.workspace_id == ^workspace_id and c.id in ^subtree_ids and c.kind == "channel",
              select: c.id
          )

        if channel_ids != [] do
          sync_channel_messages(workspace_id, channel_ids, backend)
        end

        :ok

      :error ->
        :ok
    end
  end

  @doc "Incrementally syncs specific table row IDs (supports both paged and pageless rows)."
  def sync_rows(workspace_id, row_ids, backend \\ Search.backend())
  def sync_rows(_workspace_id, [], _backend), do: :ok

  def sync_rows(workspace_id, row_ids, backend) do
    ids = valid_uuids(row_ids)

    if ids == [] do
      :ok
    else
      rows =
        Repo.all(
          from r in Row,
            where: r.workspace_id == ^workspace_id and r.id in ^ids
        )

      {alive_rows, dead_rows} = Enum.split_with(rows, & &1.alive)
      found_ids = MapSet.new(rows, & &1.id)
      missing_ids = Enum.reject(ids, &MapSet.member?(found_ids, &1))

      dead_doc_ids =
        Enum.map(dead_rows, &Document.doc_id("row", &1.id)) ++
          Enum.map(missing_ids, &Document.doc_id("row", &1))

      if alive_rows == [] do
        if dead_doc_ids != [], do: backend.delete(workspace_id, Enum.uniq(dead_doc_ids)), else: :ok
      else
        table_ids = alive_rows |> Enum.map(& &1.table_id) |> Enum.uniq()
        row_id_list = Enum.map(alive_rows, & &1.id)

        ancestor_blocks = load_ancestor_blocks(workspace_id, Enum.uniq(table_ids ++ row_id_list))
        content_blocks = load_descendant_content_blocks(workspace_id, row_id_list)
        blocks_by_id = Map.merge(ancestor_blocks, content_blocks)
        branch_ids = load_branch_ids(workspace_id, Map.keys(blocks_by_id))

        {upserts, extra_deletes} =
          build_row_docs_and_deletes(workspace_id, alive_rows, blocks_by_id, branch_ids)

        all_deletes = Enum.uniq(dead_doc_ids ++ extra_deletes)
        if all_deletes != [], do: backend.delete(workspace_id, all_deletes)
        if upserts != [], do: backend.upsert(workspace_id, upserts)
        :ok
      end
    end
  end

  @doc "Reindexes or deletes all rows belonging to one or more tables in bounded batches."
  def sync_table_rows(workspace_id, table_ids, backend \\ Search.backend())
  def sync_table_rows(_workspace_id, [], _backend), do: :ok

  def sync_table_rows(workspace_id, table_ids, backend) do
    ids = valid_uuids(table_ids)

    if ids == [] do
      :ok
    else
      ancestor_blocks = load_ancestor_blocks(workspace_id, ids)
      branch_ids = load_branch_ids(workspace_id, Map.keys(ancestor_blocks))
      fields_by_table = load_fields_by_table(workspace_id, ids)
      options_by_id = load_options_by_id(workspace_id, ids)

      stream_rows_by_tables(workspace_id, ids, nil, fn batch_rows ->
        {alive_rows, dead_rows} = Enum.split_with(batch_rows, & &1.alive)
        dead_doc_ids = Enum.map(dead_rows, &Document.doc_id("row", &1.id))

        alive_row_ids = Enum.map(alive_rows, & &1.id)

        row_blocks =
          if alive_row_ids == [] do
            %{}
          else
            Repo.all(
              from b in Block,
                where: b.workspace_id == ^workspace_id and b.id in ^alive_row_ids
            )
            |> Map.new(&{&1.id, &1})
          end

        content_blocks =
          if map_size(row_blocks) == 0 do
            %{}
          else
            load_descendant_content_blocks(workspace_id, Map.keys(row_blocks))
          end

        blocks_by_id = ancestor_blocks |> Map.merge(row_blocks) |> Map.merge(content_blocks)

        {upserts, extra_deletes} =
          build_row_docs_and_deletes(
            workspace_id,
            alive_rows,
            blocks_by_id,
            branch_ids,
            fields_by_table,
            options_by_id
          )

        all_deletes = Enum.uniq(dead_doc_ids ++ extra_deletes)
        if all_deletes != [], do: backend.delete(workspace_id, all_deletes)
        if upserts != [], do: backend.upsert(workspace_id, upserts)
        :ok
      end)
    end
  end

  @doc "Indexes or deletes a single message in the active search backend."
  def sync_message(%Message{} = message, backend \\ Search.backend()) do
    sync_messages(message.workspace_id, [message.id], backend)
  end

  @doc "Loads fresh messages by ID and upserts/deletes them in the active search backend."
  def sync_messages(workspace_id, message_ids, backend \\ Search.backend())
  def sync_messages(_workspace_id, [], _backend), do: :ok

  def sync_messages(workspace_id, message_ids, backend) do
    ids = valid_uuids(message_ids)

    if ids == [] do
      :ok
    else
      rows =
        Repo.all(
          from m in Message,
            where: m.workspace_id == ^workspace_id and m.id in ^ids,
            left_join: a in assoc(m, :author),
            select: {m, a.name}
        )

      found_ids = MapSet.new(rows, fn {m, _} -> m.id end)
      missing_deletes = ids |> Enum.reject(&MapSet.member?(found_ids, &1)) |> Enum.map(&Document.doc_id("message", &1))

      conv_ids = rows |> Enum.map(fn {m, _} -> m.conversation_id end) |> Enum.uniq()

      convs_by_id =
        if conv_ids == [] do
          %{}
        else
          Repo.all(
            from c in Conversation,
              where: c.workspace_id == ^workspace_id and c.id in ^conv_ids
          )
          |> Map.new(&{&1.id, &1})
        end

      channel_ids =
        convs_by_id
        |> Map.values()
        |> Enum.map(&(&1.parent_conversation_id || &1.id))
        |> Enum.uniq()

      blocks_by_id = load_ancestor_blocks(workspace_id, channel_ids)
      branch_ids = load_branch_ids(workspace_id, Map.keys(blocks_by_id))

      {upserts, deletes} =
        Enum.reduce(rows, {[], missing_deletes}, fn {msg, author_name}, {ups, dels} ->
          conv = Map.get(convs_by_id, msg.conversation_id)
          ch_id = (conv && conv.parent_conversation_id) || (conv && conv.id)
          ch_block = ch_id && Map.get(blocks_by_id, ch_id)

          if is_nil(msg.deleted_at) and
               match?(%Block{alive: true}, ch_block) and
               ancestors_alive?(ch_block, blocks_by_id, branch_ids) do
            {[build_message_doc(msg, conv, ch_block, blocks_by_id, author_name) | ups], dels}
          else
            {ups, [Document.doc_id("message", msg.id) | dels]}
          end
        end)

      if deletes != [], do: backend.delete(workspace_id, Enum.uniq(deletes))
      if upserts != [], do: backend.upsert(workspace_id, upserts)
      :ok
    end
  end

  def delete_message(workspace_id, message_id, backend \\ Search.backend()) do
    delete_messages(workspace_id, [message_id], backend)
  end

  def delete_messages(workspace_id, message_ids, backend \\ Search.backend())
  def delete_messages(_workspace_id, [], _backend), do: :ok

  def delete_messages(workspace_id, message_ids, backend) do
    doc_ids =
      message_ids
      |> valid_uuids()
      |> Enum.map(&Document.doc_id("message", &1))

    if doc_ids != [], do: backend.delete(workspace_id, doc_ids), else: :ok
  end

  @doc "Reindexes or deletes all messages inside one or more channels in bounded batches."
  def sync_channel_messages(workspace_id, channel_ids, backend \\ Search.backend())
  def sync_channel_messages(_workspace_id, [], _backend), do: :ok

  def sync_channel_messages(workspace_id, channel_ids, backend) do
    ids = valid_uuids(channel_ids)

    if ids == [] do
      :ok
    else
      blocks_by_id = load_ancestor_blocks(workspace_id, ids)
      branch_ids = load_branch_ids(workspace_id, Map.keys(blocks_by_id))

      convs =
        Repo.all(
          from c in Conversation,
            where:
              c.workspace_id == ^workspace_id and
                (c.id in ^ids or c.parent_conversation_id in ^ids)
        )

      conv_ids = Enum.map(convs, & &1.id)
      convs_by_id = Map.new(convs, &{&1.id, &1})

      if conv_ids == [] do
        :ok
      else
        stream_messages_by_conversations(workspace_id, conv_ids, nil, fn batch ->
          {upserts, deletes} =
            Enum.reduce(batch, {[], []}, fn {msg, author_name}, {ups, dels} ->
              conv = Map.get(convs_by_id, msg.conversation_id)
              ch_id = (conv && conv.parent_conversation_id) || (conv && conv.id)
              ch_block = ch_id && Map.get(blocks_by_id, ch_id)

              if is_nil(msg.deleted_at) and
                   match?(%Block{alive: true}, ch_block) and
                   ancestors_alive?(ch_block, blocks_by_id, branch_ids) do
                {[build_message_doc(msg, conv, ch_block, blocks_by_id, author_name) | ups], dels}
              else
                {ups, [Document.doc_id("message", msg.id) | dels]}
              end
            end)

          if deletes != [], do: backend.delete(workspace_id, deletes)
          if upserts != [], do: backend.upsert(workspace_id, upserts)
          :ok
        end)
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Batched Reindex Helpers (M5)
  # ---------------------------------------------------------------------------

  defp list_alive_tree_resources(workspace_id) do
    ws_bin = Ecto.UUID.dump!(workspace_id)

    %{rows: rows} =
      Repo.query!(
        """
        WITH RECURSIVE branch_ids AS (
          SELECT branch_page_id FROM branches WHERE workspace_id = $1
        ),
        alive_tree(id, type, table_row, depth) AS (
          SELECT b.id, b.type, b.table_row, 0
          FROM blocks b
          WHERE b.workspace_id = $1
            AND b.alive = true
            AND b.parent_id IS NULL
            AND NOT EXISTS (SELECT 1 FROM branch_ids bi WHERE bi.branch_page_id = b.id)
          UNION ALL
          SELECT b.id, b.type, b.table_row, t.depth + 1
          FROM blocks b
          JOIN alive_tree t ON b.parent_id = t.id
          WHERE b.workspace_id = $1
            AND b.alive = true
            AND t.depth < $2
            AND NOT EXISTS (SELECT 1 FROM branch_ids bi WHERE bi.branch_page_id = b.id)
        )
        SELECT DISTINCT id, type, table_row
        FROM alive_tree
        WHERE type IN ('page', 'table', 'conversation', 'agent', 'app')
        ORDER BY id
        """,
        [ws_bin, @max_depth]
      )

    Enum.map(rows, fn [id_bin, type, table_row] ->
      %{id: Ecto.UUID.load!(id_bin), type: type, table_row: table_row == true}
    end)
  end

  defp upsert_resource_chunks(_workspace_id, [], _backend), do: :ok

  defp upsert_resource_chunks(workspace_id, resource_ids, backend) do
    resource_ids
    |> Enum.chunk_every(@batch_size)
    |> Enum.reduce_while(:ok, fn chunk_ids, :ok ->
      ancestor_blocks = load_ancestor_blocks(workspace_id, chunk_ids)
      content_blocks = load_descendant_content_blocks(workspace_id, chunk_ids)
      blocks_by_id = Map.merge(ancestor_blocks, content_blocks)
      branch_ids = load_branch_ids(workspace_id, Map.keys(blocks_by_id))

      docs =
        chunk_ids
        |> Enum.map(&Map.get(blocks_by_id, &1))
        |> Enum.reject(&is_nil/1)
        |> Enum.filter(fn b ->
          b.alive and b.type in @resource_types and not b.table_row and
            ancestors_alive?(b, blocks_by_id, branch_ids)
        end)
        |> Enum.map(&build_resource_doc(&1, blocks_by_id))
        |> Enum.reject(&is_nil/1)

      case if(docs == [], do: :ok, else: backend.upsert(workspace_id, docs)) do
        :ok -> {:cont, :ok}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp upsert_table_row_chunks(_workspace_id, [], _backend), do: :ok

  defp upsert_table_row_chunks(workspace_id, table_ids, backend) do
    ancestor_blocks = load_ancestor_blocks(workspace_id, table_ids)
    branch_ids = load_branch_ids(workspace_id, Map.keys(ancestor_blocks))
    fields_by_table = load_fields_by_table(workspace_id, table_ids)
    options_by_id = load_options_by_id(workspace_id, table_ids)

    stream_alive_rows_by_tables(workspace_id, table_ids, nil, fn batch_rows ->
      row_ids = Enum.map(batch_rows, & &1.id)

      row_blocks =
        Repo.all(
          from b in Block,
            where: b.workspace_id == ^workspace_id and b.id in ^row_ids and b.alive == true
        )
        |> Map.new(&{&1.id, &1})

      content_blocks =
        if map_size(row_blocks) == 0 do
          %{}
        else
          load_descendant_content_blocks(workspace_id, Map.keys(row_blocks))
        end

      blocks_by_id = ancestor_blocks |> Map.merge(row_blocks) |> Map.merge(content_blocks)

      {docs, _deletes} =
        build_row_docs_and_deletes(
          workspace_id,
          batch_rows,
          blocks_by_id,
          branch_ids,
          fields_by_table,
          options_by_id
        )

      if docs == [], do: :ok, else: backend.upsert(workspace_id, docs)
    end)
  end

  defp upsert_channel_message_chunks(_workspace_id, [], _backend), do: :ok

  defp upsert_channel_message_chunks(workspace_id, channel_ids, backend) do
    blocks_by_id = load_ancestor_blocks(workspace_id, channel_ids)
    branch_ids = load_branch_ids(workspace_id, Map.keys(blocks_by_id))

    convs =
      Repo.all(
        from c in Conversation,
          where:
            c.workspace_id == ^workspace_id and
              (c.id in ^channel_ids or c.parent_conversation_id in ^channel_ids)
      )

    conv_ids = Enum.map(convs, & &1.id)
    convs_by_id = Map.new(convs, &{&1.id, &1})

    if conv_ids == [] do
      :ok
    else
      stream_alive_messages_by_conversations(workspace_id, conv_ids, nil, fn batch ->
        docs =
          Enum.flat_map(batch, fn {msg, author_name} ->
            conv = Map.get(convs_by_id, msg.conversation_id)
            ch_id = (conv && conv.parent_conversation_id) || (conv && conv.id)
            ch_block = ch_id && Map.get(blocks_by_id, ch_id)

            if match?(%Block{alive: true}, ch_block) and
                 ancestors_alive?(ch_block, blocks_by_id, branch_ids) do
              [build_message_doc(msg, conv, ch_block, blocks_by_id, author_name)]
            else
              []
            end
          end)

        if docs == [], do: :ok, else: backend.upsert(workspace_id, docs)
      end)
    end
  end

  defp stream_rows_by_tables(workspace_id, table_ids, cursor_id, fun) do
    query =
      from(r in Row,
        where: r.workspace_id == ^workspace_id and r.table_id in ^table_ids,
        order_by: [asc: r.id],
        limit: @batch_size
      )

    query = if cursor_id, do: where(query, [r], r.id > ^cursor_id), else: query

    case Repo.all(query) do
      [] ->
        :ok

      batch ->
        with :ok <- fun.(batch) do
          if length(batch) < @batch_size do
            :ok
          else
            stream_rows_by_tables(workspace_id, table_ids, List.last(batch).id, fun)
          end
        end
    end
  end

  defp stream_alive_rows_by_tables(workspace_id, table_ids, cursor_id, fun) do
    query =
      from(r in Row,
        where: r.workspace_id == ^workspace_id and r.table_id in ^table_ids and r.alive == true,
        order_by: [asc: r.id],
        limit: @batch_size
      )

    query = if cursor_id, do: where(query, [r], r.id > ^cursor_id), else: query

    case Repo.all(query) do
      [] ->
        :ok

      batch ->
        with :ok <- fun.(batch) do
          if length(batch) < @batch_size do
            :ok
          else
            stream_alive_rows_by_tables(workspace_id, table_ids, List.last(batch).id, fun)
          end
        end
    end
  end

  defp stream_messages_by_conversations(workspace_id, conv_ids, cursor_id, fun) do
    query =
      from(m in Message,
        where: m.workspace_id == ^workspace_id and m.conversation_id in ^conv_ids,
        left_join: a in assoc(m, :author),
        order_by: [asc: m.id],
        limit: @batch_size,
        select: {m, a.name}
      )

    query = if cursor_id, do: where(query, [m], m.id > ^cursor_id), else: query

    case Repo.all(query) do
      [] ->
        :ok

      batch ->
        with :ok <- fun.(batch) do
          if length(batch) < @batch_size do
            :ok
          else
            {last_msg, _} = List.last(batch)
            stream_messages_by_conversations(workspace_id, conv_ids, last_msg.id, fun)
          end
        end
    end
  end

  defp stream_alive_messages_by_conversations(workspace_id, conv_ids, cursor_id, fun) do
    query =
      from(m in Message,
        where:
          m.workspace_id == ^workspace_id and m.conversation_id in ^conv_ids and
            is_nil(m.deleted_at),
        left_join: a in assoc(m, :author),
        order_by: [asc: m.id],
        limit: @batch_size,
        select: {m, a.name}
      )

    query = if cursor_id, do: where(query, [m], m.id > ^cursor_id), else: query

    case Repo.all(query) do
      [] ->
        :ok

      batch ->
        with :ok <- fun.(batch) do
          if length(batch) < @batch_size do
            :ok
          else
            {last_msg, _} = List.last(batch)
            stream_alive_messages_by_conversations(workspace_id, conv_ids, last_msg.id, fun)
          end
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Incremental Resource Sync
  # ---------------------------------------------------------------------------

  defp sync_resources(workspace_id, resource_ids, backend) do
    resource_ids
    |> Enum.uniq()
    |> Enum.chunk_every(@batch_size)
    |> Enum.each(fn chunk_ids ->
      sync_resources_chunk(workspace_id, chunk_ids, backend)
    end)

    :ok
  end

  defp sync_resources_chunk(workspace_id, resource_ids, backend) do
    resources =
      Repo.all(
        from b in Block,
          where: b.workspace_id == ^workspace_id and b.id in ^resource_ids
      )

    {alive_resources, dead_resources} = Enum.split_with(resources, & &1.alive)
    found_ids = MapSet.new(resources, & &1.id)
    missing_ids = Enum.reject(resource_ids, &MapSet.member?(found_ids, &1))

    dead_doc_ids =
      Enum.flat_map(dead_resources, &doc_ids_for_block/1) ++
        Enum.flat_map(missing_ids, fn id ->
          Enum.map(~w(page table row channel app agent), &Document.doc_id(&1, id))
        end)

    if alive_resources == [] do
      if dead_doc_ids != [], do: backend.delete(workspace_id, Enum.uniq(dead_doc_ids))
    else
      alive_ids = Enum.map(alive_resources, & &1.id)
      ancestor_blocks = load_ancestor_blocks(workspace_id, alive_ids)
      content_blocks = load_descendant_content_blocks(workspace_id, alive_ids)
      blocks_by_id = Map.merge(ancestor_blocks, content_blocks)
      branch_ids = load_branch_ids(workspace_id, Map.keys(blocks_by_id))

      {valid_alive, invalid_alive} =
        Enum.split_with(alive_resources, &ancestors_alive?(&1, blocks_by_id, branch_ids))

      invalid_doc_ids = Enum.flat_map(invalid_alive, &doc_ids_for_block/1)

      valid_ids = Enum.map(valid_alive, & &1.id)

      rows =
        if valid_ids == [] do
          []
        else
          Repo.all(
            from r in Row,
              where: r.workspace_id == ^workspace_id and r.id in ^valid_ids and r.alive == true
          )
        end

      row_ids = MapSet.new(rows, & &1.id)

      # If a block is marked `table_row: true` but has no alive Row, ensure its row doc is removed.
      orphan_row_doc_ids =
        valid_alive
        |> Enum.filter(&(&1.table_row and not MapSet.member?(row_ids, &1.id)))
        |> Enum.flat_map(&doc_ids_for_block/1)

      non_row_docs =
        valid_alive
        |> Enum.reject(&MapSet.member?(row_ids, &1.id))
        |> Enum.reject(& &1.table_row)
        |> Enum.filter(&(&1.type in @resource_types))
        |> Enum.map(&build_resource_doc(&1, blocks_by_id))
        |> Enum.reject(&is_nil/1)

      {row_docs, row_deletes} =
        build_row_docs_and_deletes(workspace_id, rows, blocks_by_id, branch_ids)

      all_deletes = Enum.uniq(dead_doc_ids ++ invalid_doc_ids ++ orphan_row_doc_ids ++ row_deletes)
      upserts = non_row_docs ++ row_docs

      if all_deletes != [], do: backend.delete(workspace_id, all_deletes)
      if upserts != [], do: backend.upsert(workspace_id, upserts)
    end
  end

  defp doc_ids_for_block(%Block{table_row: true, id: id}) do
    [Document.doc_id("row", id), Document.doc_id("page", id)]
  end

  defp doc_ids_for_block(%Block{type: type, id: id} = block) when type in @resource_types do
    [Document.doc_id(kind_for_block(block), id)]
  end

  defp doc_ids_for_block(_block), do: []

  # ---------------------------------------------------------------------------
  # Document Builders
  # ---------------------------------------------------------------------------

  defp build_resource_doc(%Block{type: type} = block, blocks_by_id)
       when type in @resource_types do
    kind = kind_for_block(block)
    {permission_root_id, app_ancestor_id, ancestor_ids} = permission_chain(block, blocks_by_id)
    title = fallback_title(block.text, kind)
    body = if type == :page, do: collect_page_body(block, blocks_by_id), else: ""

    metadata =
      %{}
      |> maybe_put("icon", icon_value(block.properties))
      |> maybe_put("conversationId", if(kind == "channel", do: block.id, else: nil))

    Document.build(%{
      workspace_id: block.workspace_id,
      space_id: block.space_id,
      resource_id: block.id,
      permission_root_id: permission_root_id,
      app_ancestor_id: app_ancestor_id,
      ancestor_ids: ancestor_ids,
      kind: kind,
      entity_id: block.id,
      title: title,
      body: body,
      metadata: metadata,
      doc_updated_at: block.updated_at || block.inserted_at
    })
  end

  defp build_resource_doc(_block, _blocks_by_id), do: nil

  defp build_row_docs_and_deletes(
         workspace_id,
         rows,
         blocks_by_id,
         branch_ids,
         fields_by_table \\ nil,
         options_by_id \\ nil
       )

  defp build_row_docs_and_deletes(_workspace_id, [], _blocks_by_id, _branch_ids, _f, _o),
    do: {[], []}

  defp build_row_docs_and_deletes(
         workspace_id,
         rows,
         blocks_by_id,
         branch_ids,
         fields_by_table,
         options_by_id
       ) do
    table_ids = rows |> Enum.map(& &1.table_id) |> Enum.uniq()
    fields_by_table = fields_by_table || load_fields_by_table(workspace_id, table_ids)
    options_by_id = options_by_id || load_options_by_id(workspace_id, table_ids)

    Enum.reduce(rows, {[], []}, fn row, {ups, dels} ->
      table_block = Map.get(blocks_by_id, row.table_id)
      row_block = Map.get(blocks_by_id, row.id)

      cond do
        not match?(%Block{type: :table, alive: true}, table_block) ->
          {ups, [Document.doc_id("row", row.id) | dels]}

        not ancestors_alive?(table_block, blocks_by_id, branch_ids) ->
          {ups, [Document.doc_id("row", row.id) | dels]}

        match?(%Block{alive: true}, row_block) ->
          if ancestors_alive?(row_block, blocks_by_id, branch_ids) do
            doc =
              build_single_row_doc(
                workspace_id,
                row,
                row_block,
                table_block,
                blocks_by_id,
                fields_by_table,
                options_by_id
              )

            {[doc | ups], dels}
          else
            {ups, [Document.doc_id("row", row.id) | dels]}
          end

        true ->
          # Pageless row (H3): authorized via its parent table block
          doc =
            build_single_row_doc(
              workspace_id,
              row,
              nil,
              table_block,
              blocks_by_id,
              fields_by_table,
              options_by_id
            )

          {[doc | ups], dels}
      end
    end)
    |> then(fn {ups, dels} -> {Enum.reverse(ups), Enum.reverse(dels)} end)
  end

  defp build_single_row_doc(
         workspace_id,
         row,
         row_block,
         table_block,
         blocks_by_id,
         fields_by_table,
         options_by_id
       ) do
    auth_block = row_block || table_block
    {permission_root_id, app_ancestor_id, ancestor_ids} = permission_chain(auth_block, blocks_by_id)

    fields = Map.get(fields_by_table, row.table_id, [])
    cell_text = extract_row_cell_text(row.cell_values || %{}, fields, options_by_id)
    page_body = if row_block, do: collect_page_body(row_block, blocks_by_id), else: ""

    body =
      [cell_text, page_body]
      |> Enum.reject(&(&1 == ""))
      |> Enum.join("\n")
      |> String.slice(0, @max_body_chars)

    title =
      nonempty(row.title) || (row_block && nonempty(row_block.text)) || "Untitled row"

    metadata =
      %{"tableId" => row.table_id}
      |> maybe_put("icon", row_block && icon_value(row_block.properties))
      |> maybe_put("rowNumber", row.number)

    Document.build(%{
      workspace_id: workspace_id,
      space_id: auth_block.space_id,
      resource_id: auth_block.id,
      permission_root_id: permission_root_id,
      app_ancestor_id: app_ancestor_id,
      ancestor_ids: ancestor_ids,
      kind: "row",
      entity_id: row.id,
      title: title,
      body: body,
      metadata: metadata,
      doc_updated_at: row.updated_at || (row_block && row_block.updated_at) || table_block.updated_at
    })
  end

  defp build_message_doc(msg, conv, channel_block, blocks_by_id, author_name) do
    {permission_root_id, app_ancestor_id, ancestor_ids} =
      permission_chain(channel_block, blocks_by_id)

    thread_id =
      if conv && conv.kind == "message_thread", do: conv.id, else: nil

    metadata =
      %{"conversationId" => channel_block.id}
      |> maybe_put("threadId", thread_id)
      |> maybe_put("authorName", nonempty(author_name))
      |> maybe_put("parentMessageId", conv && conv.parent_message_id)

    Document.build(%{
      workspace_id: msg.workspace_id,
      space_id: channel_block.space_id,
      resource_id: channel_block.id,
      permission_root_id: permission_root_id,
      app_ancestor_id: app_ancestor_id,
      ancestor_ids: ancestor_ids,
      kind: "message",
      entity_id: msg.id,
      title: "",
      body: String.slice(msg.body || "", 0, @max_body_chars),
      metadata: metadata,
      doc_updated_at: msg.edited_at || msg.inserted_at
    })
  end

  # ---------------------------------------------------------------------------
  # Structural Permission Chain, Alive Checks & Content Extraction
  # ---------------------------------------------------------------------------

  # Mirrors `Backend.Authz.resource_capabilities_with_bindings`: walks ancestors up to the first
  # `permission_mode == "restricted"` boundary and tracks any strict `:app` ancestor so non-editors
  # never receive app-owned database documents as candidates.
  defp permission_chain(%Block{} = block, blocks_by_id) do
    chain = walk_ancestors(block, blocks_by_id, [], MapSet.new(), 0)
    boundary = Enum.find_index(chain, &(&1.permission_mode == "restricted"))

    inherited =
      case boundary do
        nil -> chain
        idx -> Enum.take(chain, idx + 1)
      end

    permission_root_id =
      case boundary do
        nil -> nil
        idx -> Enum.at(chain, idx).id
      end

    app_ancestor_id =
      case Enum.find(tl(chain), &(&1.type == :app)) do
        %Block{id: id} -> id
        nil -> nil
      end

    {permission_root_id, app_ancestor_id, Enum.map(inherited, & &1.id)}
  end

  defp ancestors_alive?(%Block{alive: true} = block, blocks_by_id, branch_ids) do
    if MapSet.member?(branch_ids, block.id) do
      false
    else
      do_ancestors_alive?(block.parent_id, blocks_by_id, branch_ids, MapSet.new([block.id]), 0)
    end
  end

  defp ancestors_alive?(_, _blocks_by_id, _branch_ids), do: false

  defp do_ancestors_alive?(nil, _blocks_by_id, _branch_ids, _seen, _depth), do: true
  defp do_ancestors_alive?(_pid, _blocks_by_id, _branch_ids, _seen, depth) when depth >= @max_depth,
    do: false

  defp do_ancestors_alive?(parent_id, blocks_by_id, branch_ids, seen, depth) do
    if MapSet.member?(seen, parent_id) or MapSet.member?(branch_ids, parent_id) do
      false
    else
      case Map.get(blocks_by_id, parent_id) do
        %Block{alive: true, parent_id: next_pid} ->
          do_ancestors_alive?(
            next_pid,
            blocks_by_id,
            branch_ids,
            MapSet.put(seen, parent_id),
            depth + 1
          )

        _ ->
          false
      end
    end
  end

  defp walk_ancestors(_block, _by_id, acc, _seen, depth) when depth >= @max_depth,
    do: Enum.reverse(acc)

  defp walk_ancestors(%Block{} = block, blocks_by_id, acc, seen, depth) do
    if MapSet.member?(seen, block.id) do
      Enum.reverse(acc)
    else
      seen = MapSet.put(seen, block.id)
      acc = [block | acc]

      case block.parent_id && Map.get(blocks_by_id, block.parent_id) do
        %Block{} = parent -> walk_ancestors(parent, blocks_by_id, acc, seen, depth + 1)
        nil -> Enum.reverse(acc)
      end
    end
  end

  defp collect_page_body(%Block{} = page, blocks_by_id) do
    page.children
    |> collect_child_texts(blocks_by_id, MapSet.new([page.id]), [])
    |> Enum.reverse()
    |> Enum.join("\n")
    |> String.slice(0, @max_body_chars)
  end

  defp collect_child_texts([], _by_id, _seen, acc), do: acc

  defp collect_child_texts([child_id | rest], blocks_by_id, seen, acc) do
    if MapSet.member?(seen, child_id) do
      collect_child_texts(rest, blocks_by_id, seen, acc)
    else
      seen = MapSet.put(seen, child_id)

      case Map.get(blocks_by_id, child_id) do
        %Block{alive: true, type: type} = child when type not in @resource_types ->
          text = extract_block_text(child)
          acc = if text != "", do: [text | acc], else: acc
          acc = collect_child_texts(child.children || [], blocks_by_id, seen, acc)
          collect_child_texts(rest, blocks_by_id, seen, acc)

        _ ->
          collect_child_texts(rest, blocks_by_id, seen, acc)
      end
    end
  end

  defp extract_block_text(%Block{type: type, text: text, properties: props}) do
    parts =
      [nonempty(text)] ++
        if type in [:file, :image] do
          [nonempty(props["filename"]), nonempty(props["caption"])]
        else
          []
        end

    parts |> Enum.reject(&is_nil/1) |> Enum.uniq() |> Enum.join(" ")
  end

  defp extract_row_cell_text(cell_values, fields, options_by_id) do
    fields
    |> Enum.flat_map(fn field ->
      val = Map.get(cell_values, field.id)
      extract_cell_value(field.type, val, options_by_id)
    end)
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" · ")
  end

  defp extract_cell_value(_type, nil, _opts), do: []
  defp extract_cell_value(:text, val, _opts) when is_binary(val), do: [String.trim(val)]
  defp extract_cell_value(:number, val, _opts) when is_number(val), do: [to_string(val)]
  defp extract_cell_value(:number, val, _opts) when is_binary(val), do: [val]

  defp extract_cell_value(type, val, opts) when type in [:select, :status] and is_binary(val) do
    case Map.get(opts, val) do
      name when is_binary(name) -> [name]
      _ -> []
    end
  end

  defp extract_cell_value(:multi_select, vals, opts) when is_list(vals) do
    vals |> Enum.map(&Map.get(opts, &1)) |> Enum.reject(&is_nil/1)
  end

  defp extract_cell_value(:file, val, _opts) when is_map(val) do
    [nonempty(val["filename"])]
  end

  defp extract_cell_value(:file, vals, _opts) when is_list(vals) do
    Enum.flat_map(vals, &extract_cell_value(:file, &1, %{}))
  end

  defp extract_cell_value(_type, _val, _opts), do: []

  # ---------------------------------------------------------------------------
  # Graph Loading Helpers
  # ---------------------------------------------------------------------------

  defp load_fields_by_table(workspace_id, table_ids) do
    Repo.all(
      from f in Field,
        where: f.workspace_id == ^workspace_id and f.table_id in ^table_ids and f.alive == true
    )
    |> Enum.group_by(& &1.table_id)
  end

  defp load_options_by_id(workspace_id, table_ids) do
    Repo.all(
      from o in FieldOption,
        where: o.workspace_id == ^workspace_id and o.table_id in ^table_ids and o.alive == true,
        select: {o.id, o.name}
    )
    |> Map.new()
  end

  defp load_branch_ids(_workspace_id, []), do: MapSet.new()

  defp load_branch_ids(workspace_id, block_ids) do
    Repo.all(
      from b in Branches.branch_page_ids(workspace_id),
        where: b.branch_page_id in ^block_ids
    )
    |> MapSet.new()
  end

  defp resolve_affected_resource_ids(workspace_id, ids) do
    walk_to_resources(workspace_id, ids, MapSet.new(), MapSet.new(), 0)
  end

  defp walk_to_resources(_ws, [], _seen, resources, _depth), do: MapSet.to_list(resources)
  defp walk_to_resources(_ws, _ids, _seen, resources, depth) when depth >= @max_depth,
    do: MapSet.to_list(resources)

  defp walk_to_resources(workspace_id, ids, seen, resources, depth) do
    unseen = Enum.reject(ids, &MapSet.member?(seen, &1))

    if unseen == [] do
      MapSet.to_list(resources)
    else
      seen = Enum.reduce(unseen, seen, &MapSet.put(&2, &1))

      rows =
        Repo.all(
          from b in Block,
            where: b.workspace_id == ^workspace_id and b.id in ^unseen,
            select: {b.id, b.type, b.parent_id}
        )

      found_ids = MapSet.new(rows, &elem(&1, 0))
      missing = Enum.reject(unseen, &MapSet.member?(found_ids, &1))
      resources = Enum.reduce(missing, resources, &MapSet.put(&2, &1))

      {resources, next_parents} =
        Enum.reduce(rows, {resources, []}, fn
          {id, type, _parent_id}, {res, parents} when type in @resource_types ->
            {MapSet.put(res, id), parents}

          {_id, _type, nil}, acc ->
            acc

          {_id, _type, parent_id}, {res, parents} ->
            {res, [parent_id | parents]}
        end)

      walk_to_resources(workspace_id, next_parents, seen, resources, depth + 1)
    end
  end

  defp load_ancestor_blocks(workspace_id, seed_ids) do
    do_load_ancestors(workspace_id, Enum.uniq(seed_ids), %{}, 0)
  end

  defp do_load_ancestors(_ws, [], acc, _depth), do: acc
  defp do_load_ancestors(_ws, _ids, acc, depth) when depth >= @max_depth, do: acc

  defp do_load_ancestors(workspace_id, ids, acc, depth) do
    missing = Enum.reject(ids, &Map.has_key?(acc, &1))

    if missing == [] do
      acc
    else
      loaded =
        Repo.all(
          from b in Block,
            where: b.workspace_id == ^workspace_id and b.id in ^missing
        )

      acc = Enum.reduce(loaded, acc, &Map.put(&2, &1.id, &1))

      next_parents =
        loaded
        |> Enum.map(& &1.parent_id)
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()

      do_load_ancestors(workspace_id, next_parents, acc, depth + 1)
    end
  end

  defp load_descendant_content_blocks(workspace_id, page_ids) do
    do_load_content(workspace_id, Enum.uniq(page_ids), %{}, 0)
  end

  defp do_load_content(_ws, [], acc, _depth), do: acc
  defp do_load_content(_ws, _ids, acc, depth) when depth >= @max_depth, do: acc

  defp do_load_content(workspace_id, parent_ids, acc, depth) do
    children =
      Repo.all(
        from b in Block,
          where:
            b.workspace_id == ^workspace_id and b.parent_id in ^parent_ids and b.alive == true and
              b.type not in ^@resource_types
      )

    if children == [] do
      acc
    else
      acc = Enum.reduce(children, acc, &Map.put(&2, &1.id, &1))
      next_ids = Enum.map(children, & &1.id)
      do_load_content(workspace_id, next_ids, acc, depth + 1)
    end
  end

  defp collect_subtree_ids(_ws, [], seen, _depth), do: MapSet.to_list(seen)
  defp collect_subtree_ids(_ws, _ids, seen, depth) when depth >= @max_depth, do: MapSet.to_list(seen)

  defp collect_subtree_ids(workspace_id, ids, seen, depth) do
    unseen = Enum.reject(ids, &MapSet.member?(seen, &1))

    if unseen == [] do
      MapSet.to_list(seen)
    else
      seen = Enum.reduce(unseen, seen, &MapSet.put(&2, &1))

      child_ids =
        Repo.all(
          from b in Block,
            where: b.workspace_id == ^workspace_id and b.parent_id in ^unseen,
            select: b.id
        )

      collect_subtree_ids(workspace_id, child_ids, seen, depth + 1)
    end
  end

  defp valid_uuids(ids) when is_list(ids) do
    ids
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

  defp valid_uuids(_), do: []

  defp kind_for_block(%Block{type: :conversation}), do: "channel"
  defp kind_for_block(%Block{type: type}), do: Atom.to_string(type)

  defp fallback_title(text, kind) do
    case nonempty(text) do
      nil ->
        case kind do
          "channel" -> "Channel"
          "table" -> "Untitled table"
          "app" -> "Untitled app"
          "agent" -> "Untitled agent"
          _ -> "Untitled"
        end

      val ->
        val
    end
  end

  defp icon_value(%{"icon" => icon}) when is_binary(icon) and icon != "", do: icon
  defp icon_value(%{"icon" => %{"value" => val}}) when is_binary(val) and val != "", do: val
  defp icon_value(_), do: nil

  defp nonempty(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp nonempty(_), do: nil

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)
end
