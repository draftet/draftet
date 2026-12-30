defmodule Backend.Operations.Apply do
  import Ecto.Query

  alias Backend.Blocks.{Block, Store}
  alias Backend.Repo
  alias Backend.{Files, Messages, Permissions, Sidebar, Tables, Tasks, TextCrdt, Workspaces}
  alias Backend.TextCrdt.UpdateError
  alias Backend.Workspaces.HistorySettings

  @allow_app_bundle_hashes_key {__MODULE__, :allow_app_bundle_hashes}

  @doc false
  def allowing_app_bundle_hashes(fun) when is_function(fun, 0) do
    prev = Process.get(@allow_app_bundle_hashes_key)
    Process.put(@allow_app_bundle_hashes_key, true)

    try do
      fun.()
    after
      if is_nil(prev),
        do: Process.delete(@allow_app_bundle_hashes_key),
        else: Process.put(@allow_app_bundle_hashes_key, prev)
    end
  end

  defp allow_app_bundle_hashes?, do: Process.get(@allow_app_bundle_hashes_key) == true

  def apply!(workspace_id, actor_id, %{"command" => "set"} = operation) do
    args = Map.fetch!(operation, "args")

    canonical_id =
      case args["id"] do
        id when is_binary(id) ->
          case Ecto.UUID.cast(id) do
            {:ok, uuid} -> uuid
            :error -> id
          end

        other ->
          other
      end

    canonical_parent_id =
      case args["parent_id"] do
        pid when is_binary(pid) ->
          case Ecto.UUID.cast(pid) do
            {:ok, uuid} -> uuid
            :error -> pid
          end

        other ->
          other
      end

    if is_binary(canonical_parent_id) and canonical_parent_id == canonical_id do
      raise ArgumentError, "a block cannot be its own parent"
    end

    args =
      args
      |> Map.put("id", canonical_id)
      |> Map.put("parent_id", canonical_parent_id)

    type = parse_type(args["type"])
    alive = Map.get(args, "alive", true)
    unless is_boolean(alive), do: raise(ArgumentError, "alive must be a boolean")
    properties = Map.get(args, "properties", %{})

    properties =
      if type == :app and is_map(properties) and not allow_app_bundle_hashes?() do
        Map.drop(properties, ["functionsHash", "uiHashes", "uiEntries"])
      else
        properties
      end

    Files.validate_reference!(workspace_id, type, properties)
    space_id = space_for_new_block!(workspace_id, args)

    block =
      Store.insert!(
        Block.system_changeset(
          %Block{},
          Map.merge(initial_text(args["id"], args["textState"]), %{
            id: args["id"],
            workspace_id: workspace_id,
            space_id: space_id,
            type: type,
            alive: alive,
            parent_id: args["parent_id"],
            children: Map.get(args, "children", []),
            properties: properties,
            created_by: actor_id,
            updated_by: actor_id
          })
        )
      )

    if block.type == :conversation do
      Messages.create_channel_for_block!(block, actor_id)
    end

    if block.type == :agent do
      Backend.Agents.create_for_block!(block, actor_id)
    end

    if block.type == :app do
      Backend.Apps.create_for_block!(block, actor_id)
    end

    if block.type == :table do
      Tables.ensure_required_fields!(workspace_id, actor_id, block.id)
    end

    block
  end

  def apply!(workspace_id, actor_id, %{"command" => "update"} = operation) do
    block = block!(workspace_id, operation)
    attrs = normalize_update_args(operation["args"])
    type = Map.get(attrs, :type, block.type)

    # Synced clients don't receive an app's `functionsHash` or `uiHashes` (and do receive computed
    # `uiEntries`). External client updates must never overwrite bundle hashes directly — only
    # `Backend.Apps.update_app_properties!/3` (via `allowing_app_bundle_hashes/1`) may set them.
    attrs =
      if block.type == :app and is_map(Map.get(attrs, :properties)) do
        incoming =
          if allow_app_bundle_hashes?() do
            Map.delete(attrs.properties, "uiEntries")
          else
            Map.drop(attrs.properties, ["functionsHash", "uiHashes", "uiEntries"])
          end

        merged = Map.merge(block.properties || %{}, incoming)
        Map.put(attrs, :properties, merged)
      else
        attrs
      end

    properties =
      Map.get(attrs, :properties, if(Map.has_key?(attrs, :type), do: %{}, else: block.properties))

    Files.validate_reference!(workspace_id, type, properties)

    # An agent's or app's page stays one: the agent or app is made with it.
    if type != block.type and :agent in [type, block.type],
      do: raise(ArgumentError, "an agent's page can't change its type")

    if type != block.type and :app in [type, block.type],
      do: raise(ArgumentError, "an app's page can't change its type")

    if type != block.type and
         (type in [:page, :table, :conversation] or block.type in [:page, :table, :conversation]),
       do: raise(ArgumentError, "a resource block's type cannot be changed")

    if block.type == :table and
         Tables.pages_enabled?(block) !=
           (Map.get(properties || %{}, "pagesEnabled", true) != false),
       do: raise(ArgumentError, "change table pages through table settings")

    attrs =
      case {block.alive, Map.get(attrs, :alive)} do
        {true, false} ->
          attrs
          |> Map.put(:deleted_at, DateTime.utc_now())
          |> Map.put(:deleted_by, actor_id)

        {false, true} ->
          attrs
          |> Map.put(:deleted_at, nil)
          |> Map.put(:deleted_by, nil)

        _ ->
          attrs
      end

    block
    |> Block.system_changeset(Map.put(attrs, :updated_by, actor_id))
    |> Store.update!()
  end

  def apply!(workspace_id, actor_id, %{"command" => "setParent"} = operation) do
    block = block!(workspace_id, operation)
    args = Map.fetch!(operation, "args")
    parent_id = args["parentId"]
    ensure_no_parent_cycle!(workspace_id, block.id, parent_id)
    parent = Repo.get_by!(locked(Block), id: parent_id, workspace_id: workspace_id)
    ensure_same_content_tree!(block, parent)

    remove_from_other_parents!(workspace_id, block.id, parent_id, actor_id)
    add_to_parent_children!(workspace_id, parent_id, block.id, actor_id)

    block
    |> Block.system_changeset(%{
      parent_id: parent_id,
      updated_by: actor_id
    })
    |> Store.update!()
  end

  def apply!(workspace_id, actor_id, %{"command" => "listAfter"} = operation) do
    parent = block!(workspace_id, operation)
    args = Map.fetch!(operation, "args")
    child = Repo.get_by(Block, id: args["id"], workspace_id: workspace_id)
    ensure_generic_children_allowed!(parent, child && child.type)
    remove_from_other_parents!(workspace_id, args["id"], parent.id, actor_id)
    set_child_parent!(workspace_id, args["id"], parent.id, actor_id)

    children =
      parent.children |> remove_id(args["id"]) |> insert_after(args["id"], args["afterId"])

    parent
    |> Block.system_changeset(%{children: children, updated_by: actor_id})
    |> Store.update!()
  end

  def apply!(workspace_id, actor_id, %{"command" => "listBefore"} = operation) do
    parent = block!(workspace_id, operation)
    args = Map.fetch!(operation, "args")
    child = Repo.get_by(Block, id: args["id"], workspace_id: workspace_id)
    ensure_generic_children_allowed!(parent, child && child.type)
    remove_from_other_parents!(workspace_id, args["id"], parent.id, actor_id)
    set_child_parent!(workspace_id, args["id"], parent.id, actor_id)

    children =
      parent.children |> remove_id(args["id"]) |> insert_before(args["id"], args["beforeId"])

    parent
    |> Block.system_changeset(%{children: children, updated_by: actor_id})
    |> Store.update!()
  end

  def apply!(workspace_id, actor_id, %{"command" => "insertChildrenAfter"} = operation) do
    parent = block!(workspace_id, operation)
    args = Map.fetch!(operation, "args")
    ids = Map.fetch!(args, "ids")

    Enum.each(ids, fn id ->
      child = Repo.get_by(Block, id: id, workspace_id: workspace_id)
      ensure_generic_children_allowed!(parent, child && child.type)
    end)

    children =
      ids
      |> Enum.reduce(parent.children, &remove_id(&2, &1))
      |> insert_many_after(ids, args["afterId"])

    Enum.each(ids, &remove_from_other_parents!(workspace_id, &1, parent.id, actor_id))

    Enum.each(ids, fn id ->
      ensure_no_parent_cycle!(workspace_id, id, parent.id)
      child = Repo.get_by!(locked(Block), workspace_id: workspace_id, id: id)
      ensure_same_content_tree!(child, parent)

      child
      |> Block.system_changeset(%{
        parent_id: parent.id,
        alive: true,
        updated_by: actor_id
      })
      |> Store.update!()
    end)

    parent
    |> Block.system_changeset(%{children: children, updated_by: actor_id})
    |> Store.update!()
  end

  def apply!(workspace_id, actor_id, %{"command" => "listRemove"} = operation) do
    parent = block!(workspace_id, operation)
    args = Map.fetch!(operation, "args")
    clear_child_parent!(workspace_id, args["id"], parent.id, actor_id)

    parent
    |> Block.system_changeset(%{
      children: remove_id(parent.children, args["id"]),
      updated_by: actor_id
    })
    |> Store.update!()
  end

  def apply!(workspace_id, actor_id, %{"command" => "textUpdate"} = operation) do
    %{"id" => block_id} = Map.fetch!(operation, "pointer")
    update = operation |> Map.fetch!("args") |> Map.fetch!("update") |> decode_text!(block_id)

    block =
      Repo.one!(
        from b in Block,
          where: b.id == ^block_id and b.workspace_id == ^workspace_id,
          lock: "FOR UPDATE",
          select_merge: %{text_state: b.text_state, text_versions: b.text_versions}
      )

    case TextCrdt.merge(block, update, HistorySettings.for_workspace(workspace_id)) do
      {:ok, fields} ->
        block =
          block
          |> Block.system_changeset(Map.put(fields, :updated_by, actor_id))
          |> Store.update!()

        if block.type == :agent, do: Backend.Agents.rename_for_block!(block)
        if block.type == :app, do: Backend.Apps.rename_for_block!(block)
        block

      {:error, reason} ->
        raise UpdateError, block_id: block_id, reason: reason
    end
  end

  def apply!(workspace_id, actor_id, %{"command" => "sidebarAddPrivatePage"} = operation) do
    workspace = Workspaces.get_workspace!(workspace_id)
    user = Backend.Accounts.get_workspace_user!(actor_id)
    args = Map.fetch!(operation, "args")

    Sidebar.add_page_to_private!(workspace, user, Map.fetch!(args, "pageBlockId"), args)
  end

  def apply!(workspace_id, actor_id, %{"command" => "sidebarAddFavorite"} = operation) do
    workspace = Workspaces.get_workspace!(workspace_id)
    user = Backend.Accounts.get_workspace_user!(actor_id)
    args = Map.fetch!(operation, "args")

    Sidebar.add_favorite!(workspace, user, Map.fetch!(args, "pageBlockId"), args)
  end

  def apply!(_workspace_id, actor_id, %{"command" => "sidebarSetLayout"} = operation) do
    user = Backend.Accounts.get_workspace_user!(actor_id)
    Sidebar.set_layout!(user, Map.fetch!(operation, "args"))
  end

  def apply!(workspace_id, actor_id, %{"command" => "sidebarMoveItem"} = operation) do
    workspace = Workspaces.get_workspace!(workspace_id)
    user = Backend.Accounts.get_workspace_user!(actor_id)
    args = Map.fetch!(operation, "args")

    Sidebar.move_item!(workspace, user, Map.fetch!(args, "itemId"), Map.fetch!(args, "rank"))
  end

  def apply!(workspace_id, actor_id, %{"command" => "sidebarRemoveItem"} = operation) do
    workspace = Workspaces.get_workspace!(workspace_id)
    user = Backend.Accounts.get_workspace_user!(actor_id)
    args = Map.fetch!(operation, "args")

    Sidebar.remove_item!(workspace, user, Map.fetch!(args, "itemId"))
  end

  def apply!(workspace_id, actor_id, %{"command" => "pageOpened"} = operation) do
    workspace = Workspaces.get_workspace!(workspace_id)
    user = Backend.Accounts.get_workspace_user!(actor_id)
    args = Map.fetch!(operation, "args")

    Sidebar.record_page_opened!(
      workspace,
      user,
      operation |> Map.fetch!("pointer") |> Map.fetch!("id"),
      parse_datetime(Map.fetch!(args, "openedAt")),
      Map.get(args, "deviceId")
    )
  end

  def apply!(workspace_id, actor_id, %{"command" => "createTableField"} = operation) do
    pointer = Map.fetch!(operation, "pointer")

    Tables.create_field!(
      workspace_id,
      actor_id,
      Map.fetch!(pointer, "id"),
      Map.fetch!(operation, "args")
    )
  end

  def apply!(workspace_id, actor_id, %{"command" => "updateTableField"} = operation) do
    pointer = Map.fetch!(operation, "pointer")

    Tables.update_field!(
      workspace_id,
      actor_id,
      Map.fetch!(pointer, "id"),
      Map.fetch!(operation, "args")
    )
  end

  def apply!(workspace_id, actor_id, %{"command" => "setTableViewFieldVisibility"} = operation) do
    pointer = Map.fetch!(operation, "pointer")

    Tables.set_view_field_visibility!(
      workspace_id,
      actor_id,
      Map.fetch!(pointer, "id"),
      Map.fetch!(operation, "args")
    )
  end

  def apply!(workspace_id, actor_id, %{"command" => "reorderTableViewField"} = operation) do
    pointer = Map.fetch!(operation, "pointer")

    Tables.reorder_view_field!(
      workspace_id,
      actor_id,
      Map.fetch!(pointer, "id"),
      Map.fetch!(operation, "args")
    )
  end

  def apply!(workspace_id, actor_id, %{"command" => "createTableRow"} = operation) do
    pointer = Map.fetch!(operation, "pointer")

    Tables.create_row!(
      workspace_id,
      actor_id,
      Map.fetch!(pointer, "id"),
      Map.fetch!(operation, "args")
    )
  end

  def apply!(workspace_id, actor_id, %{"command" => "deleteTableRow"} = operation) do
    pointer = Map.fetch!(operation, "pointer")

    Tables.delete_row!(
      workspace_id,
      actor_id,
      Map.fetch!(pointer, "id"),
      Map.fetch!(operation, "args")
    )
  end

  def apply!(workspace_id, actor_id, %{"command" => "restoreTableRow"} = operation) do
    pointer = Map.fetch!(operation, "pointer")

    Tables.restore_row!(
      workspace_id,
      actor_id,
      Map.fetch!(pointer, "id"),
      Map.fetch!(operation, "args")
    )
  end

  def apply!(workspace_id, actor_id, %{"command" => "duplicateTableRow"} = operation) do
    pointer = Map.fetch!(operation, "pointer")

    Tables.duplicate_row!(
      workspace_id,
      actor_id,
      Map.fetch!(pointer, "id"),
      Map.fetch!(operation, "args")
    )
  end

  def apply!(workspace_id, actor_id, %{"command" => "reorderTableRow"} = operation) do
    pointer = Map.fetch!(operation, "pointer")

    Tables.reorder_row!(
      workspace_id,
      actor_id,
      Map.fetch!(pointer, "id"),
      Map.fetch!(operation, "args")
    )
  end

  def apply!(workspace_id, actor_id, %{"command" => "moveTableRow"} = operation) do
    pointer = Map.fetch!(operation, "pointer")

    Tables.move_row!(
      workspace_id,
      actor_id,
      Map.fetch!(pointer, "id"),
      Map.fetch!(operation, "args")
    )
  end

  def apply!(workspace_id, actor_id, %{"command" => "permanentlyDeleteTableRow"} = operation) do
    pointer = Map.fetch!(operation, "pointer")

    Tables.permanently_delete_row!(
      workspace_id,
      actor_id,
      Map.fetch!(pointer, "id"),
      Map.fetch!(operation, "args")
    )
  end

  def apply!(workspace_id, actor_id, %{"command" => "reorderTableField"} = operation) do
    pointer = Map.fetch!(operation, "pointer")

    Tables.reorder_field!(
      workspace_id,
      actor_id,
      Map.fetch!(pointer, "id"),
      Map.fetch!(operation, "args")
    )
  end

  def apply!(workspace_id, actor_id, %{"command" => "deleteTableField"} = operation) do
    pointer = Map.fetch!(operation, "pointer")

    Tables.delete_field!(
      workspace_id,
      actor_id,
      Map.fetch!(pointer, "id"),
      Map.fetch!(operation, "args")
    )
  end

  def apply!(workspace_id, actor_id, %{"command" => "restoreTableField"} = operation) do
    pointer = Map.fetch!(operation, "pointer")

    Tables.restore_field!(
      workspace_id,
      actor_id,
      Map.fetch!(pointer, "id"),
      Map.fetch!(operation, "args")
    )
  end

  def apply!(workspace_id, actor_id, %{"command" => "permanentlyDeleteTableField"} = operation) do
    pointer = Map.fetch!(operation, "pointer")

    Tables.permanently_delete_field!(
      workspace_id,
      actor_id,
      Map.fetch!(pointer, "id"),
      Map.fetch!(operation, "args")
    )
  end

  def apply!(workspace_id, actor_id, %{"command" => "convertTableField"} = operation) do
    pointer = Map.fetch!(operation, "pointer")

    Tables.convert_field!(
      workspace_id,
      actor_id,
      Map.fetch!(pointer, "id"),
      Map.fetch!(operation, "args")
    )
  end

  def apply!(workspace_id, actor_id, %{"command" => "createTableFieldOption"} = operation) do
    pointer = Map.fetch!(operation, "pointer")

    Tables.create_field_option!(
      workspace_id,
      actor_id,
      Map.fetch!(pointer, "id"),
      Map.fetch!(operation, "args")
    )
  end

  def apply!(workspace_id, actor_id, %{"command" => "updateTableFieldOption"} = operation) do
    pointer = Map.fetch!(operation, "pointer")

    Tables.update_field_option!(
      workspace_id,
      actor_id,
      Map.fetch!(pointer, "id"),
      Map.fetch!(operation, "args")
    )
  end

  def apply!(workspace_id, actor_id, %{"command" => "reorderTableFieldOption"} = operation) do
    pointer = Map.fetch!(operation, "pointer")

    Tables.reorder_field_option!(
      workspace_id,
      actor_id,
      Map.fetch!(pointer, "id"),
      Map.fetch!(operation, "args")
    )
  end

  def apply!(workspace_id, actor_id, %{"command" => "deleteTableFieldOption"} = operation) do
    pointer = Map.fetch!(operation, "pointer")

    Tables.delete_field_option!(
      workspace_id,
      actor_id,
      Map.fetch!(pointer, "id"),
      Map.fetch!(operation, "args")
    )
  end

  def apply!(workspace_id, actor_id, %{"command" => "restoreTableFieldOption"} = operation) do
    pointer = Map.fetch!(operation, "pointer")

    Tables.restore_field_option!(
      workspace_id,
      actor_id,
      Map.fetch!(pointer, "id"),
      Map.fetch!(operation, "args")
    )
  end

  def apply!(workspace_id, actor_id, %{"command" => "setTableCell"} = operation) do
    Tables.set_cell!(workspace_id, actor_id, Map.fetch!(operation, "args"))
  end

  def apply!(workspace_id, actor_id, %{"command" => "addTableRelation"} = operation) do
    Tables.add_relation!(workspace_id, actor_id, Map.fetch!(operation, "args"))
  end

  def apply!(workspace_id, actor_id, %{"command" => "removeTableRelation"} = operation) do
    Tables.remove_relation!(workspace_id, actor_id, Map.fetch!(operation, "args"))
  end

  def apply!(workspace_id, actor_id, %{"command" => "createTaskSource"} = operation) do
    pointer = Map.fetch!(operation, "pointer")

    Tasks.create_source!(
      workspace_id,
      actor_id,
      Map.fetch!(pointer, "id"),
      Map.fetch!(operation, "args")
    )
  end

  def apply!(workspace_id, actor_id, %{"command" => "updateTaskSource"} = operation) do
    pointer = Map.fetch!(operation, "pointer")

    Tasks.update_source!(
      workspace_id,
      actor_id,
      Map.fetch!(pointer, "id"),
      Map.fetch!(operation, "args")
    )
  end

  def apply!(workspace_id, actor_id, %{"command" => "deleteTaskSource"} = operation) do
    pointer = Map.fetch!(operation, "pointer")
    Tasks.delete_source!(workspace_id, actor_id, Map.fetch!(pointer, "id"))
  end

  def apply!(workspace_id, actor_id, %{"command" => "addTaskViewSource"} = operation) do
    pointer = Map.fetch!(operation, "pointer")

    Tasks.create_view_source!(
      workspace_id,
      actor_id,
      Map.fetch!(pointer, "id"),
      Map.fetch!(operation, "args")
    )
  end

  def apply!(workspace_id, actor_id, %{"command" => "removeTaskViewSource"} = operation) do
    pointer = Map.fetch!(operation, "pointer")
    Tasks.delete_view_source!(workspace_id, actor_id, Map.fetch!(pointer, "id"))
  end

  def apply!(_workspace_id, _actor_id, operation) do
    raise ArgumentError, "unsupported operation #{inspect(operation["command"])}"
  end

  # Blocks are locked when read for a change, so the change never builds on a value another
  # transaction is about to replace (another edit of the same list, or a branch merge).
  defp locked(query), do: lock(query, "FOR UPDATE")

  defp block!(workspace_id, operation) do
    pointer = Map.fetch!(operation, "pointer")

    unless pointer["table"] == "block" do
      raise ArgumentError, "unsupported pointer table #{inspect(pointer["table"])}"
    end

    Repo.get_by!(locked(Block), id: pointer["id"], workspace_id: workspace_id)
  end

  defp normalize_update_args(args) do
    args
    |> Enum.reduce(%{}, fn
      {"type", value}, acc ->
        Map.put(acc, :type, parse_type(value))

      {"alive", value}, acc when is_boolean(value) ->
        Map.put(acc, :alive, value)

      {"alive", _value}, _acc ->
        raise ArgumentError, "alive must be a boolean"

      {"parent_id", nil}, acc ->
        Map.put(acc, :parent_id, nil)

      {"parent_id", _value}, _acc ->
        raise ArgumentError, "use setParent to change a block's parent"

      {"children", value}, acc ->
        Map.put(acc, :children, value)

      {"properties", value}, acc ->
        Map.put(acc, :properties, value)

      {_key, _value}, acc ->
        acc
    end)
  end

  defp parse_type(value) when is_binary(value) do
    case value do
      "page" -> :page
      "table" -> :table
      "conversation" -> :conversation
      "agent" -> :agent
      "table_view" -> :table_view
      "database_view" -> :database_view
      "html" -> :html
      "embed" -> :embed
      "app" -> :app
      "app_embed" -> :app_embed
      "image" -> :image
      "file" -> :file
      "text" -> :text
      "heading_1" -> :heading_1
      "heading_2" -> :heading_2
      "heading_3" -> :heading_3
      "heading_4" -> :heading_4
      "bullet_list" -> :bullet_list
      "numbered_list" -> :numbered_list
      "todo" -> :todo
      "quote" -> :quote
      "code" -> :code
      "divider" -> :divider
      "callout" -> :callout
      _ -> raise ArgumentError, "unsupported block type #{inspect(value)}"
    end
  end

  defp parse_type(value) when is_atom(value), do: value

  defp space_for_new_block!(workspace_id, args) do
    parent_id = args["parent_id"]

    case parent_id && Repo.get_by(Block, id: parent_id, workspace_id: workspace_id) do
      %Block{} = parent ->
        requested_space_id = args["space_id"]

        if requested_space_id && requested_space_id != parent.space_id do
          raise ArgumentError, "a child resource must belong to its parent's space"
        end

        parent.space_id

      _ ->
        space_id = Map.fetch!(args, "space_id")
        Permissions.get_space!(workspace_id, space_id).id
    end
  end

  defp parse_datetime(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> datetime
      {:error, _reason} -> raise ArgumentError, "invalid datetime #{inspect(value)}"
    end
  end

  defp remove_id(children, id), do: Enum.reject(children, &(&1 == id))

  defp remove_from_other_parents!(workspace_id, child_id, parent_id, actor_id) do
    Block
    |> where([b], b.workspace_id == ^workspace_id and b.id != ^parent_id)
    # As `blocks_children_gin_idx` has it; `= ANY` can't use an index.
    |> where(
      [b],
      fragment("? <> '{}' AND ? @> ARRAY[?]", b.children, b.children, type(^child_id, Ecto.UUID))
    )
    |> locked()
    |> Repo.all()
    |> Enum.each(fn parent ->
      children = remove_id(parent.children, child_id)

      if children != parent.children do
        parent
        |> Block.system_changeset(%{children: children, updated_by: actor_id})
        |> Store.update!()
      end
    end)
  end

  defp add_to_parent_children!(_workspace_id, nil, _child_id, _actor_id), do: :ok

  defp add_to_parent_children!(workspace_id, parent_id, child_id, actor_id) do
    parent = Repo.get_by!(locked(Block), id: parent_id, workspace_id: workspace_id)
    child = Repo.get_by(Block, id: child_id, workspace_id: workspace_id)
    ensure_generic_children_allowed!(parent, child && child.type)

    if child_id in parent.children do
      :ok
    else
      parent
      |> Block.system_changeset(%{children: parent.children ++ [child_id], updated_by: actor_id})
      |> Store.update!()
    end
  end

  defp ensure_generic_children_allowed!(%Block{type: :table}, :table_view), do: :ok

  defp ensure_generic_children_allowed!(%Block{type: :table}, _child_type) do
    raise ArgumentError, "table blocks can only contain views"
  end

  defp ensure_generic_children_allowed!(%Block{type: :agent}, _child_type) do
    raise ArgumentError, "agent pages cannot contain blocks"
  end

  defp ensure_generic_children_allowed!(%Block{type: :app}, :table), do: :ok

  defp ensure_generic_children_allowed!(%Block{type: :app}, _child_type) do
    raise ArgumentError, "app pages can only contain their owned tables"
  end

  defp ensure_generic_children_allowed!(%Block{}, _child_type), do: :ok

  defp set_child_parent!(workspace_id, child_id, parent_id, actor_id) do
    ensure_no_parent_cycle!(workspace_id, child_id, parent_id)
    child = Repo.get_by!(locked(Block), id: child_id, workspace_id: workspace_id)
    parent = Repo.get_by!(locked(Block), id: parent_id, workspace_id: workspace_id)
    ensure_same_content_tree!(child, parent)

    if child.parent_id == parent_id do
      :ok
    else
      child
      |> Block.system_changeset(%{parent_id: parent_id, updated_by: actor_id})
      |> Store.update!()
    end
  end

  defp ensure_no_parent_cycle!(_workspace_id, id, id) do
    raise ArgumentError, "a block cannot be moved inside itself"
  end

  defp ensure_no_parent_cycle!(workspace_id, child_id, parent_id)
       when is_binary(child_id) and is_binary(parent_id) do
    if ancestor_contains?(workspace_id, parent_id, child_id, MapSet.new(), 0) do
      raise ArgumentError, "a block cannot be moved inside one of its descendants"
    end

    :ok
  end

  defp ensure_no_parent_cycle!(_workspace_id, _child_id, _parent_id), do: :ok

  defp ancestor_contains?(_workspace_id, nil, _target, _seen, _depth), do: false
  defp ancestor_contains?(_workspace_id, _current, _target, _seen, 64), do: true

  defp ancestor_contains?(workspace_id, current, target, seen, depth) do
    cond do
      current == target ->
        true

      MapSet.member?(seen, current) ->
        false

      true ->
        case Repo.one(
               from b in Block,
                 where: b.workspace_id == ^workspace_id and b.id == ^current,
                 select: b.parent_id
             ) do
          nil ->
            false

          next_parent ->
            ancestor_contains?(
              workspace_id,
              next_parent,
              target,
              MapSet.put(seen, current),
              depth + 1
            )
        end
    end
  end

  defp ensure_same_content_tree!(child, parent) do
    unless child.space_id == parent.space_id do
      raise ArgumentError, "content must be moved between spaces explicitly"
    end
  end

  defp clear_child_parent!(workspace_id, child_id, parent_id, actor_id) do
    child = Repo.get_by(locked(Block), id: child_id, workspace_id: workspace_id)

    if child && child.alive && child.parent_id == parent_id do
      child
      |> Block.system_changeset(%{parent_id: nil, updated_by: actor_id})
      |> Store.update!()
    else
      :ok
    end
  end

  defp insert_after(children, id, nil), do: children ++ [id]

  defp insert_after(children, id, after_id) do
    index = Enum.find_index(children, &(&1 == after_id))

    if index do
      List.insert_at(children, index + 1, id)
    else
      children ++ [id]
    end
  end

  defp insert_before(children, id, nil), do: [id | children]

  defp insert_before(children, id, before_id) do
    index = Enum.find_index(children, &(&1 == before_id))

    if index do
      List.insert_at(children, index, id)
    else
      [id | children]
    end
  end

  defp insert_many_after(children, ids, nil), do: children ++ ids

  defp insert_many_after(children, ids, after_id) do
    index = Enum.find_index(children, &(&1 == after_id))

    if index do
      {left, right} = Enum.split(children, index + 1)
      left ++ ids ++ right
    else
      children ++ ids
    end
  end

  defp initial_text(_block_id, nil), do: %{}

  defp initial_text(block_id, encoded) do
    case TextCrdt.merge(nil, decode_text!(encoded, block_id), HistorySettings.defaults()) do
      {:ok, fields} -> fields
      {:error, reason} -> raise UpdateError, block_id: block_id, reason: reason
    end
  end

  defp decode_text!(encoded, block_id) do
    case is_binary(encoded) && Base.decode64(encoded) do
      {:ok, binary} -> binary
      _invalid -> raise UpdateError, block_id: block_id, reason: :invalid
    end
  end
end
