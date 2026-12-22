defmodule Backend.Blocks do
  import Ecto.Query

  alias Backend.Blocks.Block
  alias Backend.{Authz, Operations, Permissions, Repo, TextCrdt}

  def get_block(id), do: Repo.get(Block, id)
  def get_block!(id), do: Repo.get!(Block, id)

  # The blocks and those above them, a query a level, however many blocks.
  def containing_table_rows(workspace_id, block_ids) do
    block_ids = Enum.uniq(block_ids)
    known = load_up(workspace_id, block_ids, %{}, 64)

    block_ids
    |> Enum.flat_map(fn block_id ->
      case known[block_id] do
        nil -> []
        block -> containing_table_row(known, block, MapSet.new())
      end
    end)
    |> Enum.uniq()
  end

  defp load_up(_workspace_id, [], known, _depth), do: known
  defp load_up(_workspace_id, _ids, known, 0), do: known

  defp load_up(workspace_id, ids, known, depth) do
    found =
      Repo.all(
        from b in Block,
          where: b.workspace_id == ^workspace_id and b.id in ^ids,
          select: %{id: b.id, type: b.type, parent_id: b.parent_id}
      )

    known = Enum.into(found, known, &{&1.id, &1})

    parents =
      for %{type: type, parent_id: parent_id} <- found,
          type != :table,
          is_binary(parent_id),
          not Map.has_key?(known, parent_id),
          uniq: true,
          do: parent_id

    load_up(workspace_id, parents, known, depth - 1)
  end

  defp containing_table_row(_known, %{type: :table, id: id}, _seen), do: [{id, nil}]

  defp containing_table_row(known, block, seen) do
    if is_nil(block.parent_id) or MapSet.member?(seen, block.id) do
      []
    else
      case known[block.parent_id] do
        %{type: :table, id: table_id} when block.type == :page -> [{table_id, block.id}]
        %{} = parent -> containing_table_row(known, parent, MapSet.put(seen, block.id))
        nil -> []
      end
    end
  end

  def get_root_page!(workspace) do
    Repo.one!(
      from b in Block,
        where: b.workspace_id == ^workspace.id and b.type == :page and is_nil(b.parent_id),
        order_by: [asc: b.inserted_at, asc: b.id],
        limit: 1
    )
  end

  def first_accessible_page!(workspace, user) do
    root =
      Repo.all(
        from block in Block,
          where:
            block.workspace_id == ^workspace.id and block.alive == true and
              is_nil(block.parent_id) and
              block.type in [:page, :table, :conversation, :agent, :app],
          order_by: [asc: block.inserted_at, asc: block.id]
      )
      |> then(fn blocks ->
        Authz.with_cache(fn -> Enum.find(blocks, &Authz.can?(user, :view, &1)) end)
      end)

    root ||
      first_accessible_nested_page!(workspace, user) ||
      first_accessible_row_page!(workspace, user) || raise(Ecto.NoResultsError)
  end

  defp first_accessible_nested_page!(workspace, user) do
    Repo.all(
      from block in Block,
        where:
          block.workspace_id == ^workspace.id and block.alive == true and
            block.type in [:page, :table, :conversation, :agent, :app] and
            block.table_row == false,
        order_by: [asc: block.inserted_at, asc: block.id]
    )
    |> then(fn blocks ->
      Authz.with_cache(fn -> Enum.find(blocks, &Authz.can?(user, :view, &1)) end)
    end)
  end

  defp first_accessible_row_page!(workspace, user) do
    Repo.all(
      from block in Block,
        where:
          block.workspace_id == ^workspace.id and block.alive == true and
            block.type == :page and block.table_row,
        order_by: [asc: block.inserted_at, asc: block.id]
    )
    |> then(fn blocks ->
      Authz.with_cache(fn -> Enum.find(blocks, &Authz.can?(user, :view, &1)) end)
    end)
  end

  def create_root_page!(workspace, user, title \\ "Untitled") do
    space = Permissions.ensure_bootstrapped!(workspace)

    create_root_page_in_space!(workspace, user, space, title)
  end

  def create_root_page_in_space!(workspace, user, space, title \\ "Untitled") do
    if space.workspace_id != workspace.id,
      do: raise(ArgumentError, "space belongs to another workspace")

    block =
      Repo.insert!(
        Block.system_changeset(
          %Block{},
          Map.merge(TextCrdt.put_plain_text(title), %{
            workspace_id: workspace.id,
            space_id: space.id,
            type: :page,
            alive: true,
            children: [],
            properties: %{},
            created_by: user.id,
            updated_by: user.id
          })
        )
      )

    Backend.Events.after_commit(fn -> Backend.Search.sync_block(workspace.id, block.id) end)
    block
  end

  def list_children(parent_id) do
    parent = Repo.get!(Block, parent_id)
    blocks = Repo.all(from b in Block, where: b.id in ^parent.children and b.alive == true)
    by_id = Map.new(blocks, &{&1.id, &1})

    parent.children
    |> Enum.map(&Map.get(by_id, &1))
    |> Enum.reject(&is_nil/1)
  end

  @doc """
  The blocks below a page through `parent_id`, deleted ones included. Branch pages sit below their
  original but aren't part of it; `branches: true` includes them, for changes to the whole tree.
  """
  def list_page_subtree_changed(workspace_id, page_id, opts \\ []) do
    page = Repo.get_by!(Block, id: page_id, workspace_id: workspace_id)
    ids = subtree_ids(page, workspace_id, Keyword.get(opts, :branches, false))

    Repo.all(
      from b in Block,
        where: b.workspace_id == ^workspace_id and b.id in ^ids,
        order_by: [asc: b.updated_at, asc: b.id]
    )
  end

  def list_authorized_page_subtree_changed(user, workspace_id, page_id) do
    blocks = list_page_subtree_changed(workspace_id, page_id)

    (blocks ++ listed_elsewhere(workspace_id, page_id, blocks))
    |> Authz.filter_viewable_blocks(user)
  end

  # Blocks the page's blocks list that live elsewhere: a branch page's child pages and tables are
  # the original's, shown as they are. Only those listed by the blocks given (all of them on a
  # full sync).
  defp listed_elsewhere(workspace_id, page_id, blocks) do
    known = MapSet.new(blocks, & &1.id)

    ids =
      blocks
      |> Enum.flat_map(& &1.children)
      |> Enum.reject(&MapSet.member?(known, &1))
      |> Enum.uniq()

    if ids == [] or is_nil(Backend.Branches.for_branch_page(page_id)) do
      []
    else
      Repo.all(
        from b in Block,
          where:
            b.workspace_id == ^workspace_id and b.id in ^ids and
              b.type in [:page, :table, :conversation, :agent, :app]
      )
    end
  end

  def create_child!(parent, user, attrs \\ %{}) do
    type = Map.get(attrs, :type, :text)
    text = Map.get(attrs, :text, "")

    Repo.transaction(fn ->
      block =
        Repo.insert!(
          Block.system_changeset(
            %Block{},
            Map.merge(TextCrdt.put_plain_text(text), %{
              workspace_id: parent.workspace_id,
              space_id: parent.space_id,
              type: type,
              alive: true,
              parent_id: parent.id,
              children: [],
              properties: Map.get(attrs, :properties, %{}),
              created_by: user.id,
              updated_by: user.id
            })
          )
        )

      fresh_parent = Repo.get!(Block, parent.id)

      fresh_parent
      |> Block.system_changeset(%{
        children: fresh_parent.children ++ [block.id],
        updated_by: user.id
      })
      |> Repo.update!()

      if block.type == :table do
        Backend.Tables.ensure_required_fields!(block.workspace_id, user.id, block.id)
      end

      if block.type == :app, do: Backend.Apps.create_for_block!(block, user.id)

      Operations.record_transaction!(parent.workspace_id, user.id, [
        set_operation(block),
        update_operation(block.id, %{parent_id: parent.id, alive: true}),
        list_after_operation(parent.id, block.id, List.last(parent.children))
      ])

      block
    end)
    |> unwrap_transaction()
  end

  @doc """
  Loads a block's Loro text state and recorded versions (`Backend.TextCrdt`), which ordinary block
  queries leave out. `nil` when the block has no text state.
  """
  def stored_text(block_id) do
    Repo.one(
      from b in Block,
        where: b.id == ^block_id and not is_nil(b.text_state),
        select: %{text_state: b.text_state, text_versions: b.text_versions}
    )
  end

  @doc "Loads the Loro text states of `block_ids`, which ordinary block queries leave out."
  def text_states(block_ids) do
    Repo.all(
      from b in Block,
        where: b.id in ^block_ids and not is_nil(b.text_state),
        select: {b.id, b.text_state}
    )
    |> Map.new()
  end

  def serialize(block) do
    %{
      id: block.id,
      workspaceId: block.workspace_id,
      spaceId: block.space_id,
      permissionMode: block.permission_mode,
      type: Atom.to_string(block.type),
      alive: block.alive,
      parentId: block.parent_id,
      children: block.children,
      properties: serialize_properties(block),
      text: block.text,
      textSpans: block.text_spans,
      updatedBy: block.updated_by,
      updatedAt: block.updated_at
    }
  end

  # Never leak server function source or multi-MB UI HTML bundles into general workspace sync.
  # AppPage and AppEmbed load UI entries on demand via AppController.show/2 and app:describe.
  defp serialize_properties(%Block{type: :app, properties: properties} = block)
       when is_map(properties) do
    properties
    |> Map.drop(["functionsHash", "uiHashes"])
    |> Map.put("uiEntries", Backend.Apps.ui_entry_names(block))
  end

  defp serialize_properties(%Block{properties: properties}), do: properties

  defp subtree_ids(root, workspace_id, branches?) do
    collect_subtree_ids([root.id], workspace_id, branches?, MapSet.new()) |> MapSet.to_list()
  end

  defp collect_subtree_ids([], _workspace_id, _branches?, seen), do: seen

  defp collect_subtree_ids(frontier, workspace_id, branches?, seen) do
    unseen = Enum.reject(frontier, &MapSet.member?(seen, &1))

    if unseen == [] do
      seen
    else
      # Query one depth at a time so the (workspace_id, parent_id) index is used.
      # PostgreSQL chose a full 600K-row hash-join scan for a recursive CTE here.
      query =
        from block in Block,
          where: block.workspace_id == ^workspace_id and block.parent_id in ^unseen,
          select: block.id

      query =
        if branches?,
          do: query,
          else:
            from(block in query,
              where: block.id not in subquery(Backend.Branches.branch_page_ids(workspace_id))
            )

      seen = Enum.reduce(unseen, seen, &MapSet.put(&2, &1))
      collect_subtree_ids(Repo.all(query), workspace_id, branches?, seen)
    end
  end

  @doc """
  The pages that contain `block_ids`: for each block, the nearest page, database or conversation
  among itself and its ancestors.
  """
  def containing_page_ids(_workspace_id, []), do: []

  def containing_page_ids(workspace_id, block_ids) do
    collect_page_ids(workspace_id, Enum.uniq(block_ids), MapSet.new(), MapSet.new())
  end

  defp collect_page_ids(_workspace_id, [], _seen, pages), do: MapSet.to_list(pages)

  defp collect_page_ids(workspace_id, ids, seen, pages) do
    # One query per tree level, like `collect_subtree_ids/3`.
    blocks =
      Repo.all(
        from b in Block,
          where: b.workspace_id == ^workspace_id and b.id in ^ids,
          select: {b.id, b.type, b.parent_id}
      )

    seen = Enum.reduce(ids, seen, &MapSet.put(&2, &1))

    {pages, parents} =
      Enum.reduce(blocks, {pages, []}, fn
        {id, type, _parent_id}, {pages, parents}
        when type in [:page, :table, :conversation, :agent, :app] ->
          {MapSet.put(pages, id), parents}

        {_id, _type, nil}, acc ->
          acc

        {_id, _type, parent_id}, {pages, parents} ->
          {pages, [parent_id | parents]}
      end)

    collect_page_ids(
      workspace_id,
      parents |> Enum.uniq() |> Enum.reject(&MapSet.member?(seen, &1)),
      seen,
      pages
    )
  end

  defp set_operation(block) do
    %{
      command: "set",
      pointer: pointer(block.id, block.workspace_id),
      path: [],
      args:
        %{
          id: block.id,
          type: Atom.to_string(block.type),
          workspace_id: block.workspace_id,
          alive: block.alive,
          children: block.children,
          properties: block.properties
        }
        |> put_text_state(block.text_state)
    }
  end

  defp put_text_state(args, nil), do: args
  defp put_text_state(args, state), do: Map.put(args, :textState, Base.encode64(state))

  defp update_operation(block_id, args) do
    %{command: "update", pointer: pointer(block_id), path: [], args: stringify_values(args)}
  end

  defp list_after_operation(parent_id, child_id, nil) do
    %{
      command: "listAfter",
      pointer: pointer(parent_id),
      path: ["children"],
      args: %{id: child_id}
    }
  end

  defp list_after_operation(parent_id, child_id, after_id) do
    %{
      command: "listAfter",
      pointer: pointer(parent_id),
      path: ["children"],
      args: %{id: child_id, afterId: after_id}
    }
  end

  defp pointer(block_id), do: %{"table" => "block", "id" => block_id}

  defp pointer(block_id, workspace_id),
    do: %{"table" => "block", "id" => block_id, "workspaceId" => workspace_id}

  defp stringify_values(map) do
    Map.new(map, fn
      {key, value} when is_atom(value) -> {key, Atom.to_string(value)}
      entry -> entry
    end)
  end

  defp unwrap_transaction({:ok, value}), do: value
  defp unwrap_transaction({:error, reason}), do: raise(inspect(reason))
end
