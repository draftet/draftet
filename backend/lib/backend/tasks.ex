defmodule Backend.Tasks do
  import Ecto.Query

  alias Backend.Accounts.WorkspaceUser
  alias Backend.Authz
  alias Backend.Blocks.Block
  alias Backend.Repo
  alias Backend.Tables.{Field, FieldOption, Row, RowValues}
  alias Backend.Tasks.{TaskSource, TaskView, TaskViewSource}

  @filters ~w(all assigned_to_me unassigned overdue completed)
  @default_limit 50
  @max_limit 100
  @max_hierarchy_depth 8

  def max_hierarchy_depth, do: @max_hierarchy_depth

  def create_source!(workspace_id, actor_id, source_id, attrs) do
    table_id = Map.fetch!(attrs, "tableId")
    status_field_id = Map.fetch!(attrs, "statusFieldId")
    assignee_field_id = Map.fetch!(attrs, "assigneeFieldId")
    due_date_field_id = Map.get(attrs, "dueDateFieldId")
    parent_field_id = Map.get(attrs, "parentFieldId")

    validate_mapping!(
      workspace_id,
      table_id,
      status_field_id,
      assignee_field_id,
      due_date_field_id,
      parent_field_id
    )

    source =
      %TaskSource{}
      |> TaskSource.changeset(%{
        id: source_id,
        workspace_id: workspace_id,
        table_id: table_id,
        status_field_id: status_field_id,
        assignee_field_id: assignee_field_id,
        due_date_field_id: due_date_field_id,
        parent_field_id: parent_field_id,
        alive: true,
        created_by: actor_id,
        updated_by: actor_id
      })
      |> Repo.insert!()

    Backend.Operations.track_table_change(table_id)
    source
  end

  def update_source!(workspace_id, actor_id, source_id, attrs) do
    source = Repo.get_by!(TaskSource, id: source_id, workspace_id: workspace_id, alive: true)
    table_id = source.table_id
    status_field_id = Map.get(attrs, "statusFieldId", source.status_field_id)
    assignee_field_id = Map.get(attrs, "assigneeFieldId", source.assignee_field_id)
    due_date_field_id = Map.get(attrs, "dueDateFieldId", source.due_date_field_id)
    parent_field_id = Map.get(attrs, "parentFieldId", source.parent_field_id)

    validate_mapping!(
      workspace_id,
      table_id,
      status_field_id,
      assignee_field_id,
      due_date_field_id,
      parent_field_id
    )

    source
    |> TaskSource.changeset(%{
      status_field_id: status_field_id,
      assignee_field_id: assignee_field_id,
      due_date_field_id: due_date_field_id,
      parent_field_id: parent_field_id,
      updated_by: actor_id
    })
    |> Repo.update!()
    |> tap(fn _ -> Backend.Operations.track_table_change(table_id) end)
  end

  def delete_source!(workspace_id, actor_id, source_id) do
    source = Repo.get_by!(TaskSource, id: source_id, workspace_id: workspace_id, alive: true)

    source
    |> TaskSource.changeset(%{alive: false, updated_by: actor_id})
    |> Repo.update!()
    |> tap(fn _ -> Backend.Operations.track_table_change(source.table_id) end)
  end

  def create_view_source!(workspace_id, actor_id, membership_id, attrs) do
    task_source_id = Map.fetch!(attrs, "taskSourceId")

    Repo.get_by!(TaskSource,
      id: task_source_id,
      workspace_id: workspace_id,
      alive: true
    )

    %TaskViewSource{}
    |> TaskViewSource.changeset(%{
      id: membership_id,
      workspace_id: workspace_id,
      user_id: actor_id,
      task_source_id: task_source_id,
      alive: true,
      created_by: actor_id,
      updated_by: actor_id
    })
    |> Repo.insert!()
  end

  def delete_view_source!(workspace_id, actor_id, membership_id) do
    membership =
      Repo.get_by!(TaskViewSource,
        id: membership_id,
        workspace_id: workspace_id,
        user_id: actor_id,
        alive: true
      )

    membership
    |> TaskViewSource.changeset(%{alive: false, updated_by: actor_id})
    |> Repo.update!()
  end

  def ensure_field_not_used!(workspace_id, field_id) do
    if Repo.exists?(
         from source in TaskSource,
           where:
             source.workspace_id == ^workspace_id and source.alive == true and
               (source.status_field_id == ^field_id or source.assignee_field_id == ^field_id or
                  source.due_date_field_id == ^field_id or source.parent_field_id == ^field_id)
       ) do
      raise ArgumentError, "field is used by a task source"
    end

    :ok
  end

  def validate_field_config_update!(workspace_id, %Field{} = field, next_type, next_config) do
    if Repo.exists?(
         from source in TaskSource,
           where:
             source.workspace_id == ^workspace_id and source.alive == true and
               source.parent_field_id == ^field.id
       ) do
      if next_type != :relation or
           next_config["targetTableId"] != field.table_id or
           next_config["cardinality"] != "one" do
        raise ArgumentError, "field is used as a task parent relation"
      end
    end

    :ok
  end

  @doc """
  Enforces acyclic, depth-bounded parent-child links when writing a self-relation field that is
  mapped as a live `TaskSource.parent_field_id` (or its paired two-way inverse field).
  Called while the table lock is held by `Backend.Tables`.
  """
  def validate_parent_relation_write!(
        workspace_id,
        table_id,
        %Field{} = field,
        inverse,
        row_id,
        target_row_ids
      ) do
    case live_parent_field_id(workspace_id, table_id) do
      nil ->
        :ok

      parent_field_id when parent_field_id == field.id ->
        case target_row_ids do
          [] ->
            :ok

          [parent_id] ->
            validate_parent_link!(workspace_id, table_id, parent_field_id, row_id, parent_id)
        end

      parent_field_id when not is_nil(inverse) and inverse.id == parent_field_id ->
        Enum.each(target_row_ids, fn child_id ->
          validate_parent_link!(workspace_id, table_id, parent_field_id, child_id, row_id)
        end)

      _ ->
        :ok
    end
  end

  def delete_inactive_sources_for_field!(workspace_id, field_id) do
    from(source in TaskSource,
      where:
        source.workspace_id == ^workspace_id and source.alive == false and
          (source.status_field_id == ^field_id or source.assignee_field_id == ^field_id or
             source.due_date_field_id == ^field_id or source.parent_field_id == ^field_id)
    )
    |> Repo.delete_all()

    :ok
  end

  # ---------------------------------------------------------------------------
  # Per-User Custom Task Views
  # ---------------------------------------------------------------------------

  @default_views [
    %{name: "All", layout: "list", config: %{"subtasks" => "nested"}},
    %{
      name: "Assigned to me",
      layout: "list",
      config: %{"assignee" => "me", "subtasks" => "flat"}
    },
    %{name: "Board", layout: "board", config: %{"subtasks" => "flat"}},
    %{
      name: "Overdue",
      layout: "list",
      config: %{
        "due" => "overdue",
        "statusGroups" => ["to_do", "in_progress"],
        "subtasks" => "flat",
        "sortBy" => "due_date",
        "sortDir" => "asc"
      }
    },
    %{
      name: "Completed",
      layout: "list",
      config: %{"statusGroups" => ["complete"], "subtasks" => "flat"}
    }
  ]

  @doc "Seeds the starter per-user custom task views when a human workspace user is created."
  def seed_default_views!(workspace_id, user_id) do
    if not Repo.exists?(
         from v in TaskView,
           where: v.workspace_id == ^workspace_id and v.user_id == ^user_id
       ) do
      now = DateTime.utc_now()

      entries =
        @default_views
        |> Enum.with_index()
        |> Enum.map(fn {spec, idx} ->
          %{
            id: Ecto.UUID.generate(),
            workspace_id: workspace_id,
            user_id: user_id,
            name: spec.name,
            icon: nil,
            position: idx,
            layout: spec.layout,
            config: TaskView.normalize_config(spec.config),
            inserted_at: now,
            updated_at: now
          }
        end)

      Repo.insert_all(TaskView, entries)
    end

    :ok
  end

  def list_views(workspace_id, user_id) do
    Repo.all(
      from v in TaskView,
        where: v.workspace_id == ^workspace_id and v.user_id == ^user_id,
        order_by: [asc: v.position, asc: v.inserted_at, asc: v.id]
    )
  end

  def create_view(workspace_id, user_id, attrs) when is_map(attrs) do
    max_pos =
      Repo.one(
        from v in TaskView,
          where: v.workspace_id == ^workspace_id and v.user_id == ^user_id,
          select: max(v.position)
      )

    params = %{
      workspace_id: workspace_id,
      user_id: user_id,
      name: Map.get(attrs, "name", Map.get(attrs, :name)),
      icon: Map.get(attrs, "icon", Map.get(attrs, :icon)),
      layout: Map.get(attrs, "layout", Map.get(attrs, :layout, "list")),
      config: Map.get(attrs, "config", Map.get(attrs, :config, %{})),
      position: Map.get(attrs, "position", Map.get(attrs, :position, (max_pos || -1) + 1))
    }

    %TaskView{}
    |> TaskView.changeset(params)
    |> Repo.insert()
  end

  def update_view(workspace_id, user_id, view_id, attrs) when is_map(attrs) do
    with {:ok, uuid} <- Ecto.UUID.cast(view_id),
         %TaskView{} = view <-
           Repo.get_by(TaskView, id: uuid, workspace_id: workspace_id, user_id: user_id) do
      params =
        %{}
        |> maybe_put_attr(attrs, "name", :name)
        |> maybe_put_attr(attrs, "icon", :icon)
        |> maybe_put_attr(attrs, "layout", :layout)
        |> maybe_put_attr(attrs, "config", :config)
        |> maybe_put_attr(attrs, "position", :position)

      view
      |> TaskView.changeset(params)
      |> Repo.update()
    else
      _ -> {:error, :not_found}
    end
  end

  def delete_view(workspace_id, user_id, view_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(view_id),
         %TaskView{} = view <-
           Repo.get_by(TaskView, id: uuid, workspace_id: workspace_id, user_id: user_id) do
      Repo.delete(view)
    else
      _ -> {:error, :not_found}
    end
  end

  def reorder_views(workspace_id, user_id, view_ids) when is_list(view_ids) do
    valid_ids =
      view_ids
      |> Enum.reduce([], fn
        id, acc when is_binary(id) ->
          case Ecto.UUID.cast(id) do
            {:ok, uuid} -> [uuid | acc]
            :error -> acc
          end

        _, acc ->
          acc
      end)
      |> Enum.reverse()
      |> Enum.uniq()

    Repo.transaction(fn ->
      existing = list_views(workspace_id, user_id)
      existing_ids = Enum.map(existing, & &1.id)
      existing_set = MapSet.new(existing_ids)

      ordered =
        Enum.filter(valid_ids, &MapSet.member?(existing_set, &1)) ++
          Enum.reject(existing_ids, &(&1 in valid_ids))

      ordered
      |> Enum.with_index()
      |> Enum.each(fn {id, idx} ->
        from(v in TaskView,
          where: v.id == ^id and v.workspace_id == ^workspace_id and v.user_id == ^user_id
        )
        |> Repo.update_all(set: [position: idx, updated_at: DateTime.utc_now()])
      end)

      list_views(workspace_id, user_id)
    end)
  end

  def serialize_view(%TaskView{} = view) do
    %{
      id: view.id,
      name: view.name,
      icon: view.icon,
      position: view.position,
      layout: view.layout,
      config: TaskView.normalize_config(view.config)
    }
  end

  defp maybe_put_attr(acc, attrs, str_key, atom_key) do
    cond do
      Map.has_key?(attrs, str_key) -> Map.put(acc, atom_key, Map.get(attrs, str_key))
      Map.has_key?(attrs, atom_key) -> Map.put(acc, atom_key, Map.get(attrs, atom_key))
      true -> acc
    end
  end

  def serialize_workspace(workspace_id, user_or_id, params \\ %{})

  def serialize_workspace(workspace_id, %WorkspaceUser{} = user, params) do
    limit = parse_limit(Map.get(params, "limit"))
    offset = decode_offset_cursor(Map.get(params, "cursor"))
    search = params |> Map.get("search", "") |> String.trim() |> String.slice(0, 255)

    views = list_views(workspace_id, user.id)
    {active_view, effective_config} = resolve_active_view_and_config(views, params)

    all_sources =
      workspace_id
      |> live_sources()
      |> then(fn sources ->
        Authz.with_cache(fn -> Enum.filter(sources, &Authz.can?(user, :view, &1.table)) end)
      end)

    sources_by_id = Map.new(all_sources, &{&1.id, &1})

    effective_source_ids =
      case effective_config["sourceIds"] do
        ids when is_list(ids) and ids != [] ->
          Enum.filter(ids, &Map.has_key?(sources_by_id, &1))

        _ ->
          Enum.map(all_sources, & &1.id)
      end

    accessible_restricted_row_ids =
      accessible_restricted_row_ids(workspace_id, effective_source_ids, user)

    top_level_only? =
      search == "" and effective_config["subtasks"] in ["nested", "top_level_only"]

    rows =
      workspace_id
      |> task_rows_query(
        effective_source_ids,
        accessible_restricted_row_ids,
        user.id,
        effective_config,
        search,
        offset,
        top_level_only?
      )
      |> limit(^(limit + 1))
      |> Repo.all()

    {page_rows, next_cursor} = paginate_offset(rows, offset, limit)
    title_fields_by_table = load_title_field_ids(workspace_id, Enum.map(all_sources, & &1.table_id))
    members = load_workspace_members(workspace_id)

    %{
      views: Enum.map(views, &serialize_view/1),
      activeViewId: active_view && active_view.id,
      sources:
        Enum.map(all_sources, fn source ->
          serialize_source(source, nil, Map.get(title_fields_by_table, source.table_id))
        end),
      availableSources: [],
      members: members,
      tasks: serialize_tasks(workspace_id, page_rows, accessible_restricted_row_ids),
      nextCursor: next_cursor
    }
  end

  def serialize_workspace(workspace_id, user_id, params) when is_binary(user_id) do
    serialize_workspace(workspace_id, Repo.get!(WorkspaceUser, user_id), params)
  end

  @doc """
  Returns the authorized ancestor breadcrumb chain, direct sub-tasks (each with its own recursive
  progress counts for multi-level expansion), and recursive subtree progress for `task_id`.
  """
  def list_subtasks(workspace_id, %WorkspaceUser{} = user, task_id) do
    with {:ok, task_uuid} <- Ecto.UUID.cast(task_id),
         %Row{} = row <- Repo.get_by(Row, id: task_uuid, workspace_id: workspace_id, alive: true),
         %Block{type: :table, alive: true} = table <-
           Repo.get_by(Block, id: row.table_id, workspace_id: workspace_id),
         true <- Authz.can?(user, :view, table),
         true <- can_view_row?(user, workspace_id, row) do
      case load_live_source_for_table(workspace_id, table.id) do
        nil ->
          {:error, :not_a_task_table}

        source ->
          title_field_id =
            load_title_field_ids(workspace_id, [table.id]) |> Map.get(table.id)

          serialized_source = serialize_source(source, nil, title_field_id)

          if is_nil(source.parent_field_id) do
            {:ok,
             %{
               taskId: row.id,
               tableId: table.id,
               taskSource: serialized_source,
               ancestors: [],
               subtasks: [],
               progress: %{total: 0, completed: 0}
             }}
          else
            accessible_restricted =
              accessible_restricted_row_ids(workspace_id, [source.id], user)

            ancestors =
              load_authorized_ancestors(
                workspace_id,
                table.id,
                source.parent_field_id,
                row.id,
                accessible_restricted
              )

            direct_rows =
              load_direct_subtask_rows(
                workspace_id,
                source,
                row.id,
                accessible_restricted
              )

            stats_map =
              descendant_stats_by_parent(
                workspace_id,
                source,
                [row.id | Enum.map(direct_rows, & &1.row.id)],
                accessible_restricted
              )

            own_stats = Map.get(stats_map, row.id, %{total: 0, completed: 0, direct: 0})

            subtasks =
              serialize_tasks_with_stats(
                workspace_id,
                direct_rows,
                accessible_restricted,
                stats_map
              )

            {:ok,
             %{
               taskId: row.id,
               tableId: table.id,
               taskSource: serialized_source,
               ancestors: ancestors,
               subtasks: subtasks,
               progress: %{total: own_stats.total, completed: own_stats.completed}
             }}
          end
      end
    else
      :error -> {:error, :not_found}
      nil -> {:error, :not_found}
      false -> {:error, :forbidden}
    end
  end

  def list_subtasks(workspace_id, user_id, task_id) when is_binary(user_id) do
    list_subtasks(workspace_id, Repo.get!(WorkspaceUser, user_id), task_id)
  end

  def serialize_source_for_table(workspace_id, table, fields) do
    case Repo.get_by(TaskSource,
           workspace_id: workspace_id,
           table_id: table.id,
           alive: true
         ) do
      nil ->
        nil

      source ->
        fields_by_id = Map.new(fields, &{&1.id, &1})
        title_field = Enum.find(fields, &(&1.type == :title))
        parent_field = source.parent_field_id && Map.get(fields_by_id, source.parent_field_id)

        %{
          id: source.id,
          membershipId: nil,
          tableId: source.table_id,
          tableName: table.text,
          titleFieldId: title_field && title_field.id,
          statusField: fields_by_id |> Map.fetch!(source.status_field_id) |> serialize_field(),
          assigneeField:
            fields_by_id |> Map.fetch!(source.assignee_field_id) |> serialize_field(),
          dueDateField:
            if(source.due_date_field_id,
              do: fields_by_id |> Map.fetch!(source.due_date_field_id) |> serialize_field(),
              else: nil
            ),
          parentField: if(parent_field, do: serialize_field(parent_field), else: nil),
          subtasksFieldId: parent_field && Map.get(parent_field.config || %{}, "twoWayFieldId")
        }
    end
  end

  # ---------------------------------------------------------------------------
  # Querying & Serialization
  # ---------------------------------------------------------------------------

  defp resolve_active_view_and_config(views, params) do
    explicit_filter = Map.get(params, "filter")
    requested_view_id = Map.get(params, "viewId")

    override_config =
      case Map.get(params, "config") do
        raw when is_binary(raw) and raw != "" ->
          case Jason.decode(raw) do
            {:ok, map} when is_map(map) -> map
            _ -> raise ArgumentError, "invalid view config"
          end

        map when is_map(map) ->
          map

        _ ->
          nil
      end

    cond do
      is_binary(requested_view_id) and requested_view_id != "" ->
        view = Enum.find(views, &(&1.id == requested_view_id)) || List.first(views)
        base = if view, do: TaskView.normalize_config(view.config), else: TaskView.default_config()
        config = if override_config, do: TaskView.normalize_config(Map.merge(base, override_config)), else: base
        {view, config}

      is_binary(explicit_filter) and explicit_filter != "" ->
        unless explicit_filter in @filters, do: raise(ArgumentError, "invalid task filter")
        base = legacy_filter_config(explicit_filter)
        config = if override_config, do: TaskView.normalize_config(Map.merge(base, override_config)), else: base
        {nil, config}

      true ->
        view = List.first(views)
        base = if view, do: TaskView.normalize_config(view.config), else: TaskView.default_config()
        config = if override_config, do: TaskView.normalize_config(Map.merge(base, override_config)), else: base
        {view, config}
    end
  end

  defp legacy_filter_config("all"), do: TaskView.normalize_config(%{"subtasks" => "nested"})

  defp legacy_filter_config("assigned_to_me"),
    do: TaskView.normalize_config(%{"assignee" => "me", "subtasks" => "flat"})

  defp legacy_filter_config("unassigned"),
    do: TaskView.normalize_config(%{"assignee" => "unassigned", "subtasks" => "flat"})

  defp legacy_filter_config("overdue"),
    do:
      TaskView.normalize_config(%{
        "due" => "overdue",
        "statusGroups" => ["to_do", "in_progress"],
        "subtasks" => "flat"
      })

  defp legacy_filter_config("completed"),
    do: TaskView.normalize_config(%{"statusGroups" => ["complete"], "subtasks" => "flat"})

  defp task_rows_query(
         workspace_id,
         source_ids,
         accessible_restricted_row_ids,
         user_id,
         config,
         search,
         offset,
         top_level_only?
       ) do
    query =
      from row in Row,
        as: :row,
        join: source in TaskSource,
        as: :source,
        on: source.table_id == row.table_id,
        join: table in Block,
        on:
          table.id == source.table_id and table.workspace_id == source.workspace_id and
            table.type == :table and table.alive == true,
        join: status_option in FieldOption,
        as: :status_option,
        on:
          status_option.id ==
            fragment("(? ->> ?::text)::uuid", row.cell_values, source.status_field_id) and
            status_option.field_id == source.status_field_id and
            status_option.table_id == source.table_id and
            status_option.workspace_id == source.workspace_id and status_option.alive == true,
        where:
          source.id in ^source_ids and source.workspace_id == ^workspace_id and
            source.alive == true and
            row.workspace_id == ^workspace_id and row.alive == true and
            (not row.restricted or row.id in ^accessible_restricted_row_ids),
        select: %{
          row: row,
          source: source,
          status: status_option,
          due: fragment("? -> ?::text", row.cell_values, source.due_date_field_id),
          parent_id:
            fragment(
              "CASE WHEN ? IS NULL THEN NULL ELSE (? -> ?::text ->> 0)::uuid END",
              source.parent_field_id,
              row.cell_values,
              source.parent_field_id
            )
        }

    query
    |> maybe_filter_top_level(top_level_only?, workspace_id, accessible_restricted_row_ids)
    |> apply_status_groups_filter(config["statusGroups"])
    |> apply_assignee_filter(config["assignee"], config["assigneeIds"], user_id)
    |> apply_due_filter(config["due"])
    |> apply_search(search)
    |> apply_sort(config["sortBy"], config["sortDir"])
    |> offset(^offset)
  end

  defp maybe_filter_top_level(query, false, _workspace_id, _accessible_restricted), do: query

  defp maybe_filter_top_level(query, true, workspace_id, accessible_restricted) do
    # Keep rows with no parent, OR rows whose parent is dead/inaccessible so nothing vanishes.
    where(
      query,
      [row: row, source: source],
      is_nil(source.parent_field_id) or
        fragment(
          """
          (? -> ?::text ->> 0) IS NULL OR NOT EXISTS (
            SELECT 1 FROM table_rows parent_r
            WHERE parent_r.workspace_id = ?
              AND parent_r.table_id = ?
              AND parent_r.id = (? -> ?::text ->> 0)::uuid
              AND parent_r.alive = true
              AND (NOT parent_r.restricted OR parent_r.id = ANY(?))
          )
          """,
          row.cell_values,
          source.parent_field_id,
          type(^workspace_id, :binary_id),
          row.table_id,
          row.cell_values,
          source.parent_field_id,
          type(^accessible_restricted, {:array, :binary_id})
        )
    )
  end

  defp load_direct_subtask_rows(workspace_id, %TaskSource{} = source, parent_id, accessible_restricted) do
    due_field_id = source.due_date_field_id

    Repo.all(
      from row in Row,
        join: status_option in FieldOption,
        on:
          status_option.id ==
            fragment("(? ->> ?::text)::uuid", row.cell_values, ^source.status_field_id) and
            status_option.field_id == ^source.status_field_id and
            status_option.table_id == ^source.table_id and
            status_option.workspace_id == ^workspace_id and status_option.alive == true,
        where:
          row.workspace_id == ^workspace_id and row.table_id == ^source.table_id and
            row.alive == true and
            (not row.restricted or row.id in ^accessible_restricted) and
            fragment(
              "(? -> ?::text ->> 0) IS NOT NULL AND (? -> ?::text ->> 0)::uuid = ?",
              row.cell_values,
              ^source.parent_field_id,
              row.cell_values,
              ^source.parent_field_id,
              type(^parent_id, :binary_id)
            ),
        order_by: [asc: row.rank, asc: row.id],
        select: %{
          row: row,
          status: status_option,
          due: fragment("? -> ?::text", row.cell_values, type(^due_field_id, :string))
        }
    )
    |> Enum.map(fn item ->
      item
      |> Map.put(:source, source)
      |> Map.put(:parent_id, parent_id)
    end)
  end

  defp accessible_restricted_row_ids(_workspace_id, [], _user), do: []

  defp accessible_restricted_row_ids(workspace_id, source_ids, user) do
    Repo.all(
      from row in Block,
        join: source in TaskSource,
        on: source.table_id == row.parent_id,
        where:
          source.id in ^source_ids and source.workspace_id == ^workspace_id and
            row.workspace_id == ^workspace_id and row.table_row and row.alive == true and
            row.permission_mode == "restricted",
        select: row
    )
    |> Authz.filter_viewable_blocks(user)
    |> Enum.map(& &1.id)
  end

  defp can_view_row?(_user, _workspace_id, %Row{restricted: false}), do: true

  defp can_view_row?(user, workspace_id, %Row{id: row_id, restricted: true}) do
    case Repo.get_by(Block, id: row_id, workspace_id: workspace_id, alive: true) do
      %Block{} = block -> Authz.can?(user, :view, block)
      nil -> false
    end
  end

  defp apply_status_groups_filter(query, groups) when is_list(groups) and groups != [] do
    where(query, [status_option: option], option.group in ^groups)
  end

  defp apply_status_groups_filter(query, _), do: query

  defp apply_assignee_filter(query, "any", _ids, _user_id), do: query

  defp apply_assignee_filter(query, "me", _ids, user_id) do
    where(
      query,
      [row: values, source: source],
      fragment(
        "COALESCE(jsonb_exists(? -> ?::text, ?), FALSE)",
        values.cell_values,
        source.assignee_field_id,
        ^user_id
      )
    )
  end

  defp apply_assignee_filter(query, "unassigned", _ids, _user_id) do
    where(
      query,
      [row: values, source: source],
      fragment(
        "NOT COALESCE(jsonb_exists(?, ?::text), FALSE) OR COALESCE(jsonb_array_length(? -> ?::text), 0) = 0",
        values.cell_values,
        source.assignee_field_id,
        values.cell_values,
        source.assignee_field_id
      )
    )
  end

  defp apply_assignee_filter(query, "specific", ids, _user_id) when is_list(ids) and ids != [] do
    where(
      query,
      [row: values, source: source],
      fragment(
        "COALESCE(jsonb_exists_any(? -> ?::text, ?), FALSE)",
        values.cell_values,
        source.assignee_field_id,
        type(^ids, {:array, :string})
      )
    )
  end

  defp apply_assignee_filter(query, _mode, _ids, _user_id), do: query

  defp apply_due_filter(query, "any"), do: query

  defp apply_due_filter(query, "overdue") do
    now_ms = DateTime.to_unix(DateTime.utc_now(), :millisecond)

    where(
      query,
      [status_option: option, row: values, source: source],
      option.group != "complete" and
        not is_nil(source.due_date_field_id) and
        fragment(
          "(? ->> ?::text) IS NOT NULL AND (? ->> ?::text)::bigint < ?",
          values.cell_values,
          source.due_date_field_id,
          values.cell_values,
          source.due_date_field_id,
          ^now_ms
        )
    )
  end

  defp apply_due_filter(query, "today") do
    start_ms =
      Date.utc_today() |> DateTime.new!(~T[00:00:00], "Etc/UTC") |> DateTime.to_unix(:millisecond)

    end_ms = start_ms + 86_400_000

    where(
      query,
      [row: values, source: source],
      not is_nil(source.due_date_field_id) and
        fragment(
          "(? ->> ?::text) IS NOT NULL AND (? ->> ?::text)::bigint >= ? AND (? ->> ?::text)::bigint < ?",
          values.cell_values,
          source.due_date_field_id,
          values.cell_values,
          source.due_date_field_id,
          ^start_ms,
          values.cell_values,
          source.due_date_field_id,
          ^end_ms
        )
    )
  end

  defp apply_due_filter(query, "next_7_days") do
    start_ms =
      Date.utc_today() |> DateTime.new!(~T[00:00:00], "Etc/UTC") |> DateTime.to_unix(:millisecond)

    end_ms = start_ms + 7 * 86_400_000

    where(
      query,
      [row: values, source: source],
      not is_nil(source.due_date_field_id) and
        fragment(
          "(? ->> ?::text) IS NOT NULL AND (? ->> ?::text)::bigint >= ? AND (? ->> ?::text)::bigint < ?",
          values.cell_values,
          source.due_date_field_id,
          values.cell_values,
          source.due_date_field_id,
          ^start_ms,
          values.cell_values,
          source.due_date_field_id,
          ^end_ms
        )
    )
  end

  defp apply_due_filter(query, "has_due") do
    where(
      query,
      [row: values, source: source],
      not is_nil(source.due_date_field_id) and
        fragment("(? ->> ?::text) IS NOT NULL", values.cell_values, source.due_date_field_id)
    )
  end

  defp apply_due_filter(query, "no_due") do
    where(
      query,
      [row: values, source: source],
      is_nil(source.due_date_field_id) or
        fragment("(? ->> ?::text) IS NULL", values.cell_values, source.due_date_field_id)
    )
  end

  defp apply_due_filter(query, _), do: query

  defp apply_sort(query, "due_date", "desc") do
    order_by(
      query,
      [row: row, source: source],
      [
        desc_nulls_last:
          fragment(
            "CASE WHEN ? IS NULL THEN NULL ELSE (? ->> ?::text)::bigint END",
            source.due_date_field_id,
            row.cell_values,
            source.due_date_field_id
          ),
        desc: row.updated_at,
        asc: row.id
      ]
    )
  end

  defp apply_sort(query, "due_date", _dir) do
    order_by(
      query,
      [row: row, source: source],
      [
        asc_nulls_last:
          fragment(
            "CASE WHEN ? IS NULL THEN NULL ELSE (? ->> ?::text)::bigint END",
            source.due_date_field_id,
            row.cell_values,
            source.due_date_field_id
          ),
        desc: row.updated_at,
        asc: row.id
      ]
    )
  end

  defp apply_sort(query, "title", "desc") do
    order_by(query, [row: row], [desc: fragment("lower(coalesce(?, ''))", row.title), asc: row.id])
  end

  defp apply_sort(query, "title", _dir) do
    order_by(query, [row: row], [asc: fragment("lower(coalesce(?, ''))", row.title), asc: row.id])
  end

  defp apply_sort(query, "status", "desc") do
    order_by(
      query,
      [status_option: opt, row: row],
      [
        desc:
          fragment(
            "CASE ? WHEN 'to_do' THEN 0 WHEN 'in_progress' THEN 1 ELSE 2 END",
            opt.group
          ),
        desc: opt.rank,
        desc: row.updated_at,
        asc: row.id
      ]
    )
  end

  defp apply_sort(query, "status", _dir) do
    order_by(
      query,
      [status_option: opt, row: row],
      [
        asc:
          fragment(
            "CASE ? WHEN 'to_do' THEN 0 WHEN 'in_progress' THEN 1 ELSE 2 END",
            opt.group
          ),
        asc: opt.rank,
        desc: row.updated_at,
        asc: row.id
      ]
    )
  end

  defp apply_sort(query, "updated_at", "asc") do
    order_by(query, [row: row], [asc: row.updated_at, asc: row.id])
  end

  defp apply_sort(query, _sort_by, _dir) do
    order_by(query, [row: row], [desc: row.updated_at, asc: row.id])
  end

  defp apply_search(query, ""), do: query

  defp apply_search(query, search) do
    pattern = "%#{escape_like(search)}%"
    where(query, [row: row], ilike(row.title, ^pattern))
  end

  defp load_workspace_members(workspace_id) do
    Repo.all(
      from u in WorkspaceUser,
        where:
          u.workspace_id == ^workspace_id and u.status == "active" and
            u.account_type in ["owner", "member", "guest"],
        order_by: [asc: fragment("lower(?)", u.name), asc: u.id],
        select: %{id: u.id, name: u.name, avatar: u.avatar}
    )
  end

  defp serialize_tasks(_workspace_id, [], _accessible_restricted), do: []

  defp serialize_tasks(workspace_id, rows, accessible_restricted) do
    stats_by_parent =
      rows
      |> Enum.group_by(& &1.source)
      |> Enum.reduce(%{}, fn {source, source_rows}, acc ->
        if source.parent_field_id do
          ids = Enum.map(source_rows, & &1.row.id)
          Map.merge(acc, descendant_stats_by_parent(workspace_id, source, ids, accessible_restricted))
        else
          acc
        end
      end)

    serialize_tasks_with_stats(workspace_id, rows, accessible_restricted, stats_by_parent)
  end

  defp serialize_tasks_with_stats(workspace_id, rows, accessible_restricted, stats_by_parent) do
    assignees_by_row = load_assignees(rows)
    parent_titles = load_authorized_parent_titles(workspace_id, rows, accessible_restricted)

    Enum.map(rows, fn item ->
      parent_id = dump_uuid_if_binary(item.parent_id)
      authorized_parent_title = parent_id && Map.get(parent_titles, parent_id)
      stats = Map.get(stats_by_parent, item.row.id, %{total: 0, completed: 0, direct: 0})

      %{
        id: item.row.id,
        title: item.row.title,
        tableId: item.source.table_id,
        taskSourceId: item.source.id,
        status: serialize_option(item.status),
        assignees: Map.get(assignees_by_row, item.row.id, []),
        dueDate: serialize_due_date(item.due),
        parentId: if(authorized_parent_title != nil, do: parent_id, else: nil),
        parentTitle: authorized_parent_title,
        subtaskCount: stats.total,
        completedSubtaskCount: stats.completed,
        directSubtaskCount: stats.direct,
        updatedAt: item.row.updated_at
      }
    end)
  end

  defp load_authorized_parent_titles(workspace_id, rows, accessible_restricted) do
    parent_ids =
      rows
      |> Enum.map(&dump_uuid_if_binary(&1.parent_id))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    if parent_ids == [] do
      %{}
    else
      Repo.all(
        from r in Row,
          where:
            r.workspace_id == ^workspace_id and r.id in ^parent_ids and r.alive == true and
              (not r.restricted or r.id in ^accessible_restricted),
          select: {r.id, r.title}
      )
      |> Map.new(fn {id, title} -> {id, title || ""} end)
    end
  end

  defp descendant_stats_by_parent(_workspace_id, _source, [], _restricted), do: %{}

  defp descendant_stats_by_parent(workspace_id, %TaskSource{} = source, parent_ids, accessible_restricted) do
    ws_bin = Ecto.UUID.dump!(workspace_id)
    table_bin = Ecto.UUID.dump!(source.table_id)
    parent_bins = Enum.map(parent_ids, &Ecto.UUID.dump!/1)
    restricted_bins = Enum.map(accessible_restricted, &Ecto.UUID.dump!/1)

    %{rows: result_rows} =
      Repo.query!(
        """
        WITH RECURSIVE tree(root_id, row_id, status_group, depth) AS (
          SELECT (r.cell_values -> $3 ->> 0)::uuid AS root_id,
                 r.id AS row_id,
                 o.group AS status_group,
                 1 AS depth
          FROM table_rows r
          JOIN table_field_options o
            ON o.id = (r.cell_values ->> $4)::uuid
           AND o.field_id = $4::uuid
           AND o.table_id = $2
           AND o.workspace_id = $1
           AND o.alive = true
          WHERE r.workspace_id = $1
            AND r.table_id = $2
            AND r.alive = true
            AND (NOT r.restricted OR r.id = ANY($6))
            AND (r.cell_values -> $3 ->> 0) IS NOT NULL
            AND (r.cell_values -> $3 ->> 0)::uuid = ANY($5)
          UNION ALL
          SELECT t.root_id,
                 r.id AS row_id,
                 o.group AS status_group,
                 t.depth + 1
          FROM table_rows r
          JOIN tree t ON (r.cell_values -> $3 ->> 0) IS NOT NULL
                     AND (r.cell_values -> $3 ->> 0)::uuid = t.row_id
          JOIN table_field_options o
            ON o.id = (r.cell_values ->> $4)::uuid
           AND o.field_id = $4::uuid
           AND o.table_id = $2
           AND o.workspace_id = $1
           AND o.alive = true
          WHERE r.workspace_id = $1
            AND r.table_id = $2
            AND r.alive = true
            AND (NOT r.restricted OR r.id = ANY($6))
            AND t.depth < $7
        )
        SELECT root_id,
               COUNT(DISTINCT row_id)::integer AS total,
               COUNT(DISTINCT row_id) FILTER (WHERE status_group = 'complete')::integer AS completed,
               COUNT(DISTINCT row_id) FILTER (WHERE depth = 1)::integer AS direct_count
        FROM tree
        GROUP BY root_id
        """,
        [
          ws_bin,
          table_bin,
          source.parent_field_id,
          source.status_field_id,
          parent_bins,
          restricted_bins,
          @max_hierarchy_depth
        ]
      )

    Map.new(result_rows, fn [root_bin, total, completed, direct] ->
      {Ecto.UUID.load!(root_bin), %{total: total, completed: completed, direct: direct}}
    end)
  end

  defp load_authorized_ancestors(workspace_id, table_id, parent_field_id, row_id, accessible_restricted) do
    ws_bin = Ecto.UUID.dump!(workspace_id)
    table_bin = Ecto.UUID.dump!(table_id)
    row_bin = Ecto.UUID.dump!(row_id)
    restricted_set = MapSet.new(accessible_restricted)

    %{rows: rows} =
      Repo.query!(
        """
        WITH RECURSIVE chain(id, title, restricted, parent_id, depth) AS (
          SELECT r.id, r.title, r.restricted, (r.cell_values -> $3 ->> 0)::uuid, 0
          FROM table_rows r
          WHERE r.workspace_id = $1 AND r.table_id = $2 AND r.id = $4 AND r.alive = true
          UNION ALL
          SELECT p.id, p.title, p.restricted, (p.cell_values -> $3 ->> 0)::uuid, c.depth + 1
          FROM table_rows p
          JOIN chain c ON p.id = c.parent_id
          WHERE p.workspace_id = $1 AND p.table_id = $2 AND p.alive = true AND c.depth < $5
        )
        SELECT id, title, restricted, depth
        FROM chain
        WHERE depth > 0
        ORDER BY depth DESC
        """,
        [ws_bin, table_bin, parent_field_id, row_bin, @max_hierarchy_depth]
      )

    rows
    |> Enum.reduce([], fn [id_bin, title, restricted, _depth], acc ->
      id = Ecto.UUID.load!(id_bin)

      if not restricted or MapSet.member?(restricted_set, id) do
        [%{id: id, title: title || ""} | acc]
      else
        acc
      end
    end)
    |> Enum.reverse()
  end

  # ---------------------------------------------------------------------------
  # Cycle Detection & Depth Validation
  # ---------------------------------------------------------------------------

  defp live_parent_field_id(workspace_id, table_id) do
    Repo.one(
      from s in TaskSource,
        where:
          s.workspace_id == ^workspace_id and s.table_id == ^table_id and s.alive == true and
            not is_nil(s.parent_field_id),
        select: s.parent_field_id
    )
  end

  defp validate_parent_link!(workspace_id, table_id, parent_field_id, child_id, parent_id) do
    if child_id == parent_id do
      raise ArgumentError, "a task cannot be its own parent"
    end

    ws_bin = Ecto.UUID.dump!(workspace_id)
    table_bin = Ecto.UUID.dump!(table_id)
    parent_bin = Ecto.UUID.dump!(parent_id)
    child_bin = Ecto.UUID.dump!(child_id)

    # Walk ancestors of `parent_id` to detect cycles and compute parent's depth.
    %{rows: ancestor_rows} =
      Repo.query!(
        """
        WITH RECURSIVE ancestors(id, parent_id, depth) AS (
          SELECT r.id, (r.cell_values -> $3 ->> 0)::uuid, 0
          FROM table_rows r
          WHERE r.workspace_id = $1 AND r.table_id = $2 AND r.id = $4 AND r.alive = true
          UNION ALL
          SELECT p.id, (p.cell_values -> $3 ->> 0)::uuid, a.depth + 1
          FROM table_rows p
          JOIN ancestors a ON p.id = a.parent_id
          WHERE p.workspace_id = $1 AND p.table_id = $2 AND p.alive = true AND a.depth < $5
        )
        SELECT id, depth FROM ancestors
        """,
        [ws_bin, table_bin, parent_field_id, parent_bin, @max_hierarchy_depth + 2]
      )

    if Enum.any?(ancestor_rows, fn [id_bin, _depth] -> id_bin == child_bin end) do
      raise ArgumentError, "cannot create a circular parent-child task relationship"
    end

    parent_depth =
      ancestor_rows
      |> Enum.map(&Enum.at(&1, 1))
      |> Enum.max(fn -> 0 end)

    # Compute height of the subtree rooted at `child_id`.
    %{rows: [[subtree_height]]} =
      Repo.query!(
        """
        WITH RECURSIVE descendants(id, depth) AS (
          SELECT $4::uuid, 0
          UNION ALL
          SELECT r.id, d.depth + 1
          FROM table_rows r
          JOIN descendants d ON (r.cell_values -> $3 ->> 0) IS NOT NULL
                            AND (r.cell_values -> $3 ->> 0)::uuid = d.id
          WHERE r.workspace_id = $1 AND r.table_id = $2 AND r.alive = true AND d.depth < $5
        )
        SELECT COALESCE(MAX(depth), 0)::integer FROM descendants
        """,
        [ws_bin, table_bin, parent_field_id, child_bin, @max_hierarchy_depth + 2]
      )

    if parent_depth + 1 + subtree_height > @max_hierarchy_depth do
      raise ArgumentError, "sub-tasks can be nested at most #{@max_hierarchy_depth} levels deep"
    end

    :ok
  end

  defp validate_existing_hierarchy!(workspace_id, table_id, parent_field_id) do
    ws_bin = Ecto.UUID.dump!(workspace_id)
    table_bin = Ecto.UUID.dump!(table_id)

    %{rows: edges} =
      Repo.query!(
        """
        SELECT r.id, (r.cell_values -> $3 ->> 0)::uuid AS parent_id
        FROM table_rows r
        WHERE r.workspace_id = $1 AND r.table_id = $2 AND r.alive = true
          AND (r.cell_values -> $3 ->> 0) IS NOT NULL
        """,
        [ws_bin, table_bin, parent_field_id]
      )

    parent_by_id =
      Map.new(edges, fn [id_bin, pid_bin] ->
        {Ecto.UUID.load!(id_bin), Ecto.UUID.load!(pid_bin)}
      end)

    Enum.each(parent_by_id, fn {row_id, _parent_id} ->
      check_chain_acyclic!(row_id, parent_by_id, MapSet.new(), 0)
    end)
  end

  defp check_chain_acyclic!(id, parent_by_id, seen, depth) do
    cond do
      MapSet.member?(seen, id) ->
        raise ArgumentError, "existing relation contains a circular parent-child relationship"

      depth > @max_hierarchy_depth ->
        raise ArgumentError, "sub-tasks can be nested at most #{@max_hierarchy_depth} levels deep"

      true ->
        case Map.get(parent_by_id, id) do
          nil -> :ok
          parent_id -> check_chain_acyclic!(parent_id, parent_by_id, MapSet.put(seen, id), depth + 1)
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  # The users of each task's assignee field, in the cell's order.
  defp load_assignees(rows) do
    ids_by_row =
      for item <- rows, item.source.assignee_field_id != nil, into: %{} do
        {item.row.id, {item.row.table_id, item.source.assignee_field_id}}
      end
      |> Enum.group_by(fn {_row_id, table_and_field} -> table_and_field end, &elem(&1, 0))
      |> Enum.flat_map(fn {{table_id, field_id}, row_ids} ->
        RowValues.values_by_row(%Field{id: field_id, table_id: table_id, type: :person}, row_ids)
        |> Enum.to_list()
      end)
      |> Map.new()

    users =
      ids_by_row
      |> Map.values()
      |> List.flatten()
      |> Enum.uniq()
      |> then(&Repo.all(from user in WorkspaceUser, where: user.id in ^&1))
      |> Map.new(&{&1.id, %{id: &1.id, name: &1.name, avatar: &1.avatar}})

    Map.new(ids_by_row, fn {row_id, user_ids} ->
      {row_id, user_ids |> Enum.map(&Map.get(users, &1)) |> Enum.reject(&is_nil/1)}
    end)
  end

  defp serialize_due_date(nil), do: nil
  defp serialize_due_date(value), do: RowValues.decode(value, :datetime)

  defp live_sources(workspace_id) do
    options_query =
      from option in FieldOption,
        where: option.alive == true,
        order_by: [asc: option.rank, asc: option.id]

    Repo.all(
      from source in TaskSource,
        where: source.workspace_id == ^workspace_id and source.alive == true,
        order_by: [asc: source.inserted_at, asc: source.id]
    )
    |> Repo.preload([
      :table,
      status_field: [options: options_query],
      assignee_field: [options: options_query],
      due_date_field: [options: options_query],
      parent_field: [options: options_query]
    ])
  end

  defp load_live_source_for_table(workspace_id, table_id) do
    options_query =
      from option in FieldOption,
        where: option.alive == true,
        order_by: [asc: option.rank, asc: option.id]

    Repo.get_by(TaskSource, workspace_id: workspace_id, table_id: table_id, alive: true)
    |> case do
      nil ->
        nil

      source ->
        Repo.preload(source, [
          :table,
          status_field: [options: options_query],
          assignee_field: [options: options_query],
          due_date_field: [options: options_query],
          parent_field: [options: options_query]
        ])
    end
  end

  defp load_title_field_ids(_workspace_id, []), do: %{}

  defp load_title_field_ids(workspace_id, table_ids) do
    Repo.all(
      from f in Field,
        where:
          f.workspace_id == ^workspace_id and f.table_id in ^Enum.uniq(table_ids) and
            f.type == :title and f.alive == true,
        select: {f.table_id, f.id}
    )
    |> Map.new()
  end

  defp serialize_source(source, membership_id, title_field_id) do
    %{
      id: source.id,
      membershipId: membership_id,
      tableId: source.table_id,
      tableName: source.table.text,
      titleFieldId: title_field_id,
      statusField: serialize_field(source.status_field),
      assigneeField: serialize_field(source.assignee_field),
      dueDateField:
        if(source.due_date_field, do: serialize_field(source.due_date_field), else: nil),
      parentField:
        if(source.parent_field, do: serialize_field(source.parent_field), else: nil),
      subtasksFieldId:
        source.parent_field && Map.get(source.parent_field.config || %{}, "twoWayFieldId")
    }
  end

  defp serialize_field(field) do
    options =
      case Map.get(field, :options) do
        options when is_list(options) -> options
        _ -> []
      end

    %{
      id: field.id,
      name: field.name,
      type: field.type,
      options: Enum.map(options, &serialize_option/1)
    }
  end

  defp serialize_option(option) do
    %{id: option.id, name: option.name, color: option.color, group: option.group}
  end

  defp validate_mapping!(
         workspace_id,
         table_id,
         status_field_id,
         assignee_field_id,
         due_date_field_id,
         parent_field_id
       ) do
    Repo.get_by!(Block, id: table_id, workspace_id: workspace_id, type: :table, alive: true)
    validate_field!(workspace_id, table_id, status_field_id, :status)
    validate_field!(workspace_id, table_id, assignee_field_id, :person)

    if due_date_field_id,
      do: validate_field!(workspace_id, table_id, due_date_field_id, :datetime)

    if parent_field_id do
      field = validate_field!(workspace_id, table_id, parent_field_id, :relation)

      if field.config["targetTableId"] != table_id or field.config["cardinality"] != "one" do
        raise ArgumentError, "parent field must be a single self-relation to the same table"
      end

      validate_existing_hierarchy!(workspace_id, table_id, parent_field_id)
    end

    :ok
  end

  defp validate_field!(workspace_id, table_id, field_id, type) do
    Repo.get_by!(Field,
      id: field_id,
      workspace_id: workspace_id,
      table_id: table_id,
      type: type,
      alive: true
    )
  end

  defp dump_uuid_if_binary(nil), do: nil

  defp dump_uuid_if_binary(<<_::128>> = bin), do: Ecto.UUID.load!(bin)
  defp dump_uuid_if_binary(uuid) when is_binary(uuid), do: uuid

  defp parse_limit(nil), do: @default_limit

  defp parse_limit(value) when is_binary(value) do
    case Integer.parse(value) do
      {limit, ""} when limit > 0 -> min(limit, @max_limit)
      _ -> raise ArgumentError, "invalid task limit"
    end
  end

  defp decode_offset_cursor(nil), do: 0
  defp decode_offset_cursor(""), do: 0

  defp decode_offset_cursor(cursor) do
    with {:ok, json} <- Base.url_decode64(cursor, padding: false),
         {:ok, %{"offset" => offset}} when is_integer(offset) and offset >= 0 <- Jason.decode(json) do
      offset
    else
      _ -> raise ArgumentError, "invalid task cursor"
    end
  end

  defp paginate_offset(rows, offset, limit) do
    page = Enum.take(rows, limit)

    cursor =
      if length(rows) > limit do
        Jason.encode!(%{offset: offset + limit})
        |> Base.url_encode64(padding: false)
      end

    {page, cursor}
  end

  defp escape_like(value), do: String.replace(value, ["%", "_", "\\"], fn char -> "\\#{char}" end)
end
