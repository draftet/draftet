defmodule Backend.Tables do
  import Ecto.Query

  alias Backend.Blocks
  alias Backend.Blocks.Block
  alias Backend.Accounts.WorkspaceUser
  alias Backend.Repo
  alias Backend.TextCrdt
  alias Backend.Workspaces
  alias Backend.Workspaces.HistorySettings
  alias Backend.Tasks

  alias Backend.Tables.{
    CellConflicts,
    CellValue,
    Field,
    FieldOption,
    ReadCache,
    Row,
    RowQuery,
    RowValues
  }

  alias Backend.Tables.Rollups

  @max_fields_per_table 200
  @writes_key {__MODULE__, :transaction_writes}
  @max_options_per_field 500
  @max_rows_per_table 1_000_000
  @row_rank_gap 4_294_967_296
  @option_types [:select, :status, :multi_select]
  @convert_chunk 5_000

  @required_system_fields [
    {:created_time, "Created time", %{}, "z00000001"},
    {:created_by, "Created by", %{}, "z00000002"},
    {:last_edited_time, "Last edited time", %{}, "z00000003"},
    {:unique_id, "Unique ID", %{"prefix" => ""}, "z00000004"}
  ]

  def get_table_block!(workspace_id, table_id) do
    Repo.get_by!(Block, id: table_id, workspace_id: workspace_id, type: :table, alive: true)
  end

  @doc "Whether rows of `table` have backing pages (default `true`)."
  def pages_enabled?(%Block{type: :table, properties: properties}) do
    Map.get(properties || %{}, "pagesEnabled", true) != false
  end

  @doc "Counts live row pages of `table_id` and how many have page content or custom settings."
  def row_page_stats(workspace_id, table_id) do
    %{rows: [[page_count, content_count]]} =
      Repo.query!(
        """
        SELECT count(*),
               count(*) FILTER (
                 WHERE cardinality(children) > 0
                    OR permission_mode = 'restricted'
                    OR nullif(properties ->> 'icon', '') IS NOT NULL
                    OR nullif(properties ->> 'cover', '') IS NOT NULL
                    OR coalesce((properties ->> 'fullWidth')::boolean, false) = true
               )
        FROM blocks
        WHERE workspace_id = $1 AND parent_id = $2 AND table_row = true AND alive = true
        """,
        [Ecto.UUID.dump!(workspace_id), Ecto.UUID.dump!(table_id)]
      )

    %{pageCount: page_count, pagesWithContentCount: content_count}
  end

  @doc """
  Enables or disables backing pages for rows of `table_id`. Disabling permanently deletes all
  existing row pages (and their descendant blocks) while preserving the rows' properties in
  `table_rows`. Enabling is immediate; existing pageless rows materialize their page on first
  open (`ensure_row_page!/3`).
  """
  def set_pages_enabled!(workspace_id, actor_id, table_id, enabled) when is_boolean(enabled) do
    {:ok, updated} =
      Repo.transaction(
        fn ->
          table = get_table_block_for_update!(workspace_id, table_id)
          next_props = Map.put(table.properties || %{}, "pagesEnabled", enabled)

          updated =
            table
            |> Block.system_changeset(%{properties: next_props, updated_by: actor_id})
            |> Repo.update!()

          if not enabled do
            row_page_ids =
              Repo.all(
                from b in Block,
                  where:
                    b.workspace_id == ^workspace_id and b.parent_id == ^table_id and
                      b.table_row == true,
                  select: b.id
              )

            delete_pages = fn ->
              delete_row_pages_for_table!(workspace_id, table_id)

              from(row in Row,
                where:
                  row.workspace_id == ^workspace_id and row.table_id == ^table_id and
                    row.restricted == true
              )
              |> Repo.update_all(
                set: [restricted: false, updated_by: actor_id, updated_at: DateTime.utc_now()],
                inc: [version: 1]
              )
            end

            if row_page_ids == [] do
              delete_pages.()
            else
              Backend.PageSync.changing_access(
                workspace_id,
                Enum.map(row_page_ids, &{:resource, &1}),
                delete_pages
              )
            end
          end

          touch_table!(updated, actor_id)

          Backend.Events.after_commit(fn ->
            Backend.Search.sync_table_rows(workspace_id, table_id)
          end)

          updated
        end,
        timeout: :infinity
      )

    updated
  end

  # Permanently removes all row pages of `table_id` and every descendant block, deleting deepest
  # levels first so the self-referential `blocks.parent_id` foreign key is always respected.
  defp delete_row_pages_for_table!(workspace_id, table_id) do
    ws_bin = Ecto.UUID.dump!(workspace_id)
    table_bin = Ecto.UUID.dump!(table_id)

    %{rows: tree_rows} =
      Repo.query!(
        """
        WITH RECURSIVE tree(id, depth) AS (
          SELECT id, 0 FROM blocks
          WHERE workspace_id = $1 AND parent_id = $2 AND table_row = true
          UNION ALL
          SELECT b.id, t.depth + 1 FROM blocks b JOIN tree t ON b.parent_id = t.id
          WHERE b.workspace_id = $1
        )
        SELECT depth, array_agg(DISTINCT id) FROM tree GROUP BY depth ORDER BY depth DESC
        """,
        [ws_bin, table_bin],
        timeout: :infinity
      )

    for [_depth, ids] <- tree_rows do
      Repo.query!(
        "DELETE FROM blocks WHERE workspace_id = $1 AND id = ANY($2)",
        [ws_bin, ids],
        timeout: :infinity
      )
    end

    :ok
  end

  @doc """
  Materializes a row's backing `:page` block lazily if `row_id` is a live row of a table with
  pages enabled that `user` can view. Returns the `%Block{}` or `nil`.
  """
  def ensure_row_page!(workspace_id, row_id, user) do
    with %Row{table_id: table_id, alive: true} = row <-
           Repo.get_by(Row, id: row_id, workspace_id: workspace_id),
         %Block{type: :table, alive: true} = table <-
           Repo.get_by(Block, id: table_id, workspace_id: workspace_id),
         true <- pages_enabled?(table),
         true <- Backend.Authz.can?(user, :view, table) do
      settings = HistorySettings.for_workspace(workspace_id)

      text =
        if row.title in [nil, ""],
          do: %{text: "", text_spans: []},
          else: TextCrdt.put_plain_text(nil, row.title, settings)

      page =
        Map.merge(
          %{
            id: row.id,
            workspace_id: workspace_id,
            space_id: table.space_id,
            type: :page,
            alive: true,
            parent_id: table.id,
            table_row: true,
            children: [],
            properties: %{},
            permission_mode: "inherit",
            created_by: row.created_by,
            updated_by: row.updated_by,
            inserted_at: row.created_at,
            updated_at: row.updated_at
          },
          text
        )

      {inserted, _} =
        Repo.insert_all(Block, [page], on_conflict: :nothing, conflict_target: [:id])

      if inserted > 0 do
        Backend.Events.after_commit(fn ->
          Backend.Search.sync_rows(workspace_id, [row.id])
        end)
      end

      Repo.get_by(Block, id: row.id, workspace_id: workspace_id)
    else
      _ -> nil
    end
  end

  def ensure_required_fields!(workspace_id, actor_id, table_id) do
    table = get_table_block_for_update!(workspace_id, table_id)

    {title, title_created?} =
      ensure_required_field!(workspace_id, actor_id, table_id, :title, "Name", %{}, "a00000000")

    system_fields =
      Enum.map(@required_system_fields, fn {type, name, config, rank} ->
        ensure_required_field!(workspace_id, actor_id, table_id, type, name, config, rank)
      end)

    if title_created? or Enum.any?(system_fields, &elem(&1, 1)), do: touch_table!(table, actor_id)
    title
  end

  def touch_for_block_changes!(workspace_id, actor_id, block_ids) do
    ensure_row_pages_kept!(block_ids)
    table_rows = Blocks.containing_table_rows(workspace_id, block_ids)
    row_ids = table_rows |> Enum.map(&elem(&1, 1)) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    if row_ids != [] do
      from(page in Block, where: page.id in ^row_ids and page.workspace_id == ^workspace_id)
      |> Repo.update_all(set: [updated_by: actor_id, updated_at: DateTime.utc_now()])

      sync_row_pages!(row_ids, actor_id)
    end

    table_rows
    |> Enum.map(&elem(&1, 0))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.each(fn table_id ->
      # A table deleted in this transaction has nothing left to sync.
      table =
        Repo.one(
          from b in Block,
            where:
              b.id == ^table_id and b.workspace_id == ^workspace_id and b.type == :table and
                b.alive == true,
            lock: "FOR UPDATE"
        )

      if table, do: touch_table!(table, actor_id)
    end)

    :ok
  end

  def create_field!(workspace_id, actor_id, field_id, attrs) do
    transact!(fn -> do_create_field!(workspace_id, actor_id, field_id, attrs) end)
  end

  defp do_create_field!(workspace_id, actor_id, field_id, attrs) do
    table_id = Map.fetch!(attrs, "tableId")
    table = get_table_block_for_update!(workspace_id, table_id)
    type = parse_field_type(Map.fetch!(attrs, "type"))

    {config, default_status_option_id} =
      prepare_new_field_config(type, Map.get(attrs, "config", %{}))

    if system_field_type?(type) do
      raise ArgumentError, "system fields are created automatically"
    end

    if Repo.aggregate(
         from(f in Field, where: f.table_id == ^table_id and f.alive == true),
         :count
       ) >= @max_fields_per_table do
      raise ArgumentError, "a table cannot have more than #{@max_fields_per_table} live fields"
    end

    if type == :title and
         Repo.exists?(
           from f in Field,
             where:
               f.workspace_id == ^workspace_id and f.table_id == ^table_id and f.type == :title and
                 f.alive == true
         ) do
      raise ArgumentError, "table already has a title field"
    end

    changeset =
      Field.changeset(%Field{}, %{
        id: field_id,
        workspace_id: workspace_id,
        table_id: table_id,
        name: Map.fetch!(attrs, "name"),
        type: type,
        config: config,
        rank: Map.fetch!(attrs, "rank"),
        alive: true,
        created_by: actor_id,
        updated_by: actor_id
      })

    validate_relation_config!(
      workspace_id,
      table_id,
      field_id,
      type,
      Ecto.Changeset.get_field(changeset, :config)
    )

    Rollups.validate_config!(
      workspace_id,
      table_id,
      field_id,
      type,
      Ecto.Changeset.get_field(changeset, :config)
    )

    validate_person_config!(
      workspace_id,
      table_id,
      field_id,
      type,
      Ecto.Changeset.get_field(changeset, :config)
    )

    field = Repo.insert!(changeset)
    sync_inverse_relation_field!(workspace_id, actor_id, nil, field)

    if type == :status do
      create_default_status_options!(field, actor_id, default_status_option_id)
      ensure_status_values_for_field!(field, actor_id)
    end

    touch_table!(table, actor_id)
    field
  end

  def update_field!(workspace_id, actor_id, field_id, attrs) do
    transact!(fn -> do_update_field!(workspace_id, actor_id, field_id, attrs) end)
  end

  defp do_update_field!(workspace_id, actor_id, field_id, attrs) do
    table_id = Map.fetch!(attrs, "tableId")
    table = get_table_block_for_update!(workspace_id, table_id)

    field =
      Repo.get_by!(Field,
        id: field_id,
        workspace_id: workspace_id,
        table_id: table_id
      )

    attrs =
      attrs
      |> atomize_allowed(~w(name config))
      |> Map.put(:updated_by, actor_id)

    changeset = Field.changeset(field, attrs)

    next_type = Ecto.Changeset.get_field(changeset, :type)
    next_config = Ecto.Changeset.get_field(changeset, :config)
    validate_relation_config!(workspace_id, table_id, field_id, next_type, next_config)
    Rollups.validate_config!(workspace_id, table_id, field_id, next_type, next_config)
    validate_status_config!(workspace_id, table_id, field_id, next_type, next_config)
    validate_person_config!(workspace_id, table_id, field_id, next_type, next_config)

    if field.type == :relation and field.config["targetTableId"] != next_config["targetTableId"] do
      Rollups.ensure_field_not_referenced!(workspace_id, field)
    end

    Tasks.validate_field_config_update!(workspace_id, field, next_type, next_config)

    updated = Repo.update!(changeset)
    sync_inverse_relation_field!(workspace_id, actor_id, field, updated)

    touch_table!(table, actor_id)
    updated
  end

  @doc """
  Runs `fun`, a transaction's operations (`Backend.Operations`), remembering the rows it
  creates and the tables it locks for their cells: nobody could see a row before the
  transaction that creates it, so its cells change no one's access but whom it shows to now,
  and a table locked once stays locked until the commit.
  """
  def tracking_writes(fun) do
    previous =
      Process.put(@writes_key, %{created: MapSet.new(), rows: %{}, locked: %{}, definitions: %{}})

    try do
      fun.()
    after
      if previous, do: Process.put(@writes_key, previous), else: Process.delete(@writes_key)
    end
  end

  # The row of `table_id` as this transaction created it (and holds it), while only its cells
  # have been written since: nil once it's deleted or anything else happened.
  defp created_row(table_id, row_id) do
    case Process.get(@writes_key) do
      %{rows: %{^row_id => %Block{parent_id: ^table_id} = row}} -> row
      _ -> nil
    end
  end

  @doc """
  `fun`'s answer for `key`, a table's definition (a field, its views' filters), looked up once
  while a transaction writes rows and cells (`tracking_writes/1`): `forget_definitions/0`
  before and after anything else it does, which may change them.
  """
  def remembered(key, fun) do
    case Process.get(@writes_key) do
      %{definitions: %{^key => value}} ->
        value

      %{} = writes ->
        # A function's commit writes only rows, at the version it holds: what the call kept.
        value = Backend.Functions.Cache.kept({:definition, key}, fun)
        Process.put(@writes_key, put_in(writes, [:definitions, key], value))
        value

      nil ->
        fun.()
    end
  end

  def forget_definitions do
    note_write(:definitions, fn _definitions -> %{} end)
    note_write(:rows, fn _rows -> %{} end)
  end

  @doc "Whether this transaction locked the table already (`tracking_writes/1`)."
  def table_locked?(table_id), do: not is_nil(locked_table(table_id))

  defp note_write(key, fun) do
    case Process.get(@writes_key) do
      nil -> :ok
      writes -> Process.put(@writes_key, Map.update!(writes, key, fun))
    end
  end

  defp locked_table(table_id) do
    case Process.get(@writes_key) do
      %{locked: %{^table_id => table}} -> table
      _ -> nil
    end
  end

  def create_row!(workspace_id, actor_id, row_id, attrs) do
    table_id = Map.fetch!(attrs, "tableId")
    table = get_table_block_for_row_change!(workspace_id, table_id)
    # Held to the commit: its cells don't lock it again (`do_set_cell!/3`).
    note_write(:locked, &Map.put(&1, table_id, table))

    statuses =
      Repo.all(
        from field in Field,
          where:
            field.workspace_id == ^workspace_id and field.table_id == ^table_id and
              field.type == :status and field.alive == true
      )

    defaults =
      for field <- statuses, do: {field, status_default_option!(workspace_id, table_id, field).id}

    [row] = insert_rows!(workspace_id, actor_id, table, [{row_id, nil, defaults}])

    touch_table!(table, actor_id)
    note_write(:created, &MapSet.put(&1, row.id))
    note_write(:rows, &Map.put(&1, row.id, row))
    row
  end

  # New rows of `table`, `{row_id, title or nil, [{field, normalized value}]}`, after its last
  # row in that order: their pages (blocks) and records (`table_rows`) in one insert each, their
  # unique IDs and the table's room for them in one statement. Returns the page blocks.
  defp insert_rows!(workspace_id, actor_id, table, rows) do
    first_number = reserve_rows!(table.id, length(rows))
    base = next_base_row_rank(workspace_id, table.id)
    now = DateTime.utc_now()
    times = Process.get({__MODULE__, :creation_times}, %{})

    settings =
      Backend.Functions.Cache.fetch({:history_settings, workspace_id}, fn ->
        HistorySettings.for_workspace(workspace_id)
      end)

    edit = %{"at" => DateTime.to_iso8601(DateTime.truncate(now, :microsecond)), "by" => actor_id}

    {pages, records} =
      rows
      |> Enum.with_index()
      |> Enum.map(fn {{row_id, title, cells}, index} ->
        text =
          if title in [nil, ""],
            do: %{text: "", text_spans: []},
            else: TextCrdt.put_plain_text(nil, title, settings)

        created_at = creation_time(times, row_id, now)

        stored =
          for {field, value} <- cells,
              value not in [nil, []],
              RowValues.stored_type?(field.type),
              do: {field, value}

        page =
          Map.merge(
            %{
              id: row_id,
              workspace_id: workspace_id,
              space_id: table.space_id,
              type: :page,
              alive: true,
              parent_id: table.id,
              table_row: true,
              children: [],
              properties: %{},
              permission_mode: "inherit",
              created_by: actor_id,
              updated_by: actor_id,
              inserted_at: created_at,
              updated_at: now
            },
            text
          )

        record = %{
          id: row_id,
          workspace_id: workspace_id,
          table_id: table.id,
          rank: base + index * @row_rank_gap,
          number: first_number + index,
          title: text.text,
          cell_values:
            Map.new(stored, fn {field, value} ->
              {field.id, Jason.Fragment.new(RowValues.encode(field.type, value))}
            end),
          cell_edits: Map.new(stored, fn {field, _} -> {field.id, edit} end),
          positions: %{},
          restricted: false,
          alive: true,
          created_at: created_at,
          created_by: actor_id,
          updated_at: now,
          updated_by: actor_id,
          version: 1
        }

        {page, record}
      end)
      |> Enum.unzip()

    if pages_enabled?(table) do
      pages |> Enum.chunk_every(1_000) |> Enum.each(&Repo.insert_all(Block, &1))
    end

    records |> Enum.chunk_every(1_000) |> Enum.each(&Repo.insert_all(Row, &1))

    Enum.map(pages, &struct(Block, &1))
  end

  # Room for `count` more rows in the table, and the first of their unique IDs.
  defp reserve_rows!(table_id, count) do
    %{rows: [[first, rows]]} =
      Repo.query!(
        """
        INSERT INTO table_row_counts AS counts (table_id, row_count, next_number)
        VALUES ($1, 0, $2 + 1)
        ON CONFLICT (table_id) DO UPDATE SET next_number = counts.next_number + $2
        RETURNING next_number - $2, row_count
        """,
        [Ecto.UUID.dump!(table_id), count]
      )

    if rows + count > @max_rows_per_table,
      do: raise(ArgumentError, "a table cannot have more than #{@max_rows_per_table} rows")

    first
  end

  @doc """
  Runs `fun` with the creation times (`%{row_id => DateTime}`) of rows it creates in runs of row
  writes (`apply_row_batch!/3`): a mutation's rows keep the time it read them with
  (`Backend.Functions.Database`).
  """
  def with_creation_times(times, fun) do
    previous = Process.put({__MODULE__, :creation_times}, times)

    try do
      fun.()
    after
      if previous,
        do: Process.put({__MODULE__, :creation_times}, previous),
        else: Process.delete({__MODULE__, :creation_times})
    end
  end

  @doc """
  Applies a run of row operations (`createTableRow`, `setTableCell`, `deleteTableRow`) as
  `create_row!/4`, `set_cell!/3` and `delete_row!/4` would one after another, in a few
  statements per table however many rows: rows created first, then cells set, then rows
  deleted. A row may not be written after it's deleted in the run (`Backend.Operations` ends a
  run there). Relation cells and deletions are written one by one.
  """
  def apply_row_batch!(workspace_id, actor_id, operations) do
    # Consecutive operations on one table at a time, in order: a later one can depend on an
    # earlier one of another table (a link to a row it created).
    operations
    |> Enum.chunk_by(&(&1["args"]["tableId"] || raise(ArgumentError, "tableId is required")))
    |> Enum.each(fn [first | _] = operations ->
      apply_table_batch!(workspace_id, actor_id, first["args"]["tableId"], operations)
    end)
  end

  defp apply_table_batch!(workspace_id, actor_id, table_id, operations) do
    created =
      for %{"command" => "createTableRow", "pointer" => %{"id" => id}} <- operations, do: id

    deleted =
      for %{"command" => "deleteTableRow", "pointer" => %{"id" => id}} <- operations, do: id

    cells =
      for %{"command" => "setTableCell", "args" => args} <- operations,
          do: {Map.fetch!(args, "rowId"), Map.fetch!(args, "fieldId"), Map.fetch!(args, "value")}

    table =
      case {locked_table(table_id), created} do
        {%Block{} = table, _} ->
          table

        {nil, []} ->
          Repo.one!(
            from b in Block,
              where:
                b.id == ^table_id and b.workspace_id == ^workspace_id and b.type == :table and
                  b.alive == true,
              lock: "FOR KEY SHARE"
          )

        {nil, _} ->
          get_table_block_for_row_change!(workspace_id, table_id)
      end

    # Held to the commit (`do_set_cell!/3`).
    note_write(:locked, &Map.put(&1, table_id, table))

    fields =
      remembered({:batch_fields, workspace_id, table_id}, fn ->
        Repo.all(
          from field in Field,
            where:
              field.workspace_id == ^workspace_id and field.table_id == ^table_id and
                field.alive == true
        )
        |> Map.new(&{&1.id, &1})
      end)

    {relations, scalars} =
      Enum.split_with(cells, fn {_row, field_id, _value} ->
        match?(%Field{type: :relation}, fields[field_id])
      end)

    scalars = normalize_batch_cells!(workspace_id, table_id, fields, scalars)

    bases =
      CellConflicts.bases(
        for %{"command" => "setTableCell", "args" => args} <- operations, do: args
      )

    if created != [],
      do: create_batch_rows!(workspace_id, actor_id, table, fields, created, scalars)

    set_batch_cells!(workspace_id, actor_id, table, created, scalars, bases)

    for {row_id, field_id, value} <- relations,
        do:
          do_set_cell!(workspace_id, actor_id, %{
            "tableId" => table_id,
            "rowId" => row_id,
            "fieldId" => field_id,
            "value" => value
          })

    for row_id <- deleted,
        do: do_delete_row!(workspace_id, actor_id, row_id, %{"tableId" => table_id})

    touch_table!(table, actor_id)
  end

  # Each cell's value as `do_set_cell!/3` checks it: `{row_id, field, normalized}`, the last of
  # several to one cell.
  defp normalize_batch_cells!(workspace_id, table_id, fields, cells) do
    options =
      if Enum.any?(cells, fn {_, id, _} -> fields[id] && fields[id].type in @option_types end),
        do:
          remembered({:batch_options, workspace_id, table_id}, fn ->
            Repo.all(
              from option in FieldOption,
                where:
                  option.workspace_id == ^workspace_id and option.table_id == ^table_id and
                    option.alive == true
            )
            |> Map.new(&{&1.id, &1})
          end),
        else: %{}

    people =
      if Enum.any?(cells, fn {_, id, _} -> fields[id] && fields[id].type == :person end),
        do:
          Backend.Functions.Cache.fetch({:people, workspace_id}, fn ->
            workspace_id
            |> Workspaces.get_workspace!()
            |> Workspaces.list_effective_users()
            |> MapSet.new(& &1.id)
          end)

    file_ids =
      for {_, id, value} <- cells,
          fields[id] && fields[id].type == :file,
          is_list(value),
          file_id <- value,
          is_binary(file_id),
          match?({:ok, _}, Ecto.UUID.cast(file_id)),
          do: file_id

    files =
      if file_ids == [] do
        MapSet.new()
      else
        unique_ids = Enum.uniq(file_ids)

        Repo.all(
          from asset in Backend.Files.FileAsset,
            where:
              asset.workspace_id == ^workspace_id and asset.status == "ready" and
                asset.id in ^unique_ids,
            select: asset.id
        )
        |> MapSet.new()
      end

    cells
    |> Enum.map(fn {row_id, field_id, value} ->
      field =
        fields[field_id] ||
          raise Ecto.NoResultsError,
            queryable: from(f in Field, where: f.id == ^field_id and f.table_id == ^table_id)

      if system_field_type?(field.type),
        do: raise(ArgumentError, "system field values are generated and cannot be written")

      normalized =
        case CellValue.normalize(field.type, value, field.config) do
          {:ok, normalized} -> normalized
          {:error, message} -> raise ArgumentError, message
        end

      check_batch_value!(field, normalized, options, people, files)
      {row_id, field, normalized}
    end)
    |> Enum.reverse()
    |> Enum.uniq_by(fn {row_id, field, _} -> {row_id, field.id} end)
    |> Enum.reverse()
  end

  defp check_batch_value!(_field, nil, _options, _people, _files), do: :ok

  defp check_batch_value!(%Field{type: type} = field, option_id, options, _people, _files)
       when type in [:select, :status] do
    option = batch_option!(field, option_id, options)

    if type == :status and is_nil(option.group),
      do: raise(ArgumentError, "status option must belong to a group")
  end

  defp check_batch_value!(
         %Field{type: :multi_select} = field,
         option_ids,
         options,
         _people,
         _files
       ),
       do: Enum.each(option_ids, &batch_option!(field, &1, options))

  defp check_batch_value!(%Field{type: :person} = field, user_ids, _options, people, _files) do
    if field.config["cardinality"] == "one" and length(user_ids) > 1,
      do: raise(ArgumentError, "person field accepts at most one user")

    unless Enum.all?(user_ids, &MapSet.member?(people, &1)),
      do: raise(ArgumentError, "person must have access to the workspace")
  end

  defp check_batch_value!(%Field{type: :file} = field, file_ids, _options, _people, files) do
    if field.config["cardinality"] == "one" and length(file_ids) > 1,
      do: raise(ArgumentError, "file field accepts at most one file")

    unless Enum.all?(file_ids, &MapSet.member?(files, &1)),
      do: raise(ArgumentError, "file asset is unavailable in this workspace")
  end

  defp check_batch_value!(_field, _value, _options, _people, _files), do: :ok

  defp batch_option!(field, option_id, options) do
    case options[option_id] do
      %FieldOption{field_id: field_id} = option when field_id == field.id ->
        option

      _ ->
        raise Ecto.NoResultsError,
          queryable: from(o in FieldOption, where: o.id == ^option_id and o.field_id == ^field.id)
    end
  end

  # New rows in one insert, with the run's cells for them and their statuses' defaults
  # (`insert_rows!/4`).
  defp create_batch_rows!(workspace_id, actor_id, table, fields, row_ids, cells) do
    titles = for {row_id, %Field{type: :title}, value} <- cells, into: %{}, do: {row_id, value}
    given = Enum.group_by(cells, &elem(&1, 0), fn {_row, field, value} -> {field, value} end)

    statuses =
      for {_id, %Field{type: :status} = field} <- fields,
          do: {field, status_default_option!(workspace_id, table.id, field).id}

    rows =
      for row_id <- row_ids do
        own = Enum.reject(Map.get(given, row_id, []), fn {field, _} -> field.type == :title end)
        own_ids = MapSet.new(own, fn {field, _} -> field.id end)

        defaults =
          for {field, id} <- statuses, not MapSet.member?(own_ids, field.id), do: {field, id}

        {row_id, titles[row_id], defaults ++ own}
      end

    insert_rows!(workspace_id, actor_id, table, rows)
    note_write(:created, &MapSet.union(&1, MapSet.new(row_ids)))
  end

  defp creation_time(times, row_id, now) do
    case times do
      %{^row_id => %DateTime{microsecond: {micros, _}} = at} -> %{at | microsecond: {micros, 6}}
      _ -> now
    end
  end

  # The cells of the run's rows that were there (new rows got theirs when created): titles,
  # then every other value in one write for all rows (`RowValues.put_rows!/4`). Who a view
  # shows a row to can depend on its cells.
  defp set_batch_cells!(workspace_id, actor_id, table, created, cells, bases) do
    created_set = MapSet.new(created)
    cells = Enum.reject(cells, fn {row_id, _, _} -> MapSet.member?(created_set, row_id) end)
    existing = cells |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

    # Pages before rows, as edits of the pages lock them (`touch_for_block_changes!/3`).
    lock_row_pages!(for {row_id, %Field{type: :title}, _} <- cells, uniq: true, do: row_id)

    rows =
      if existing == [],
        do: %{},
        else:
          Repo.all(
            from row in Row,
              where:
                row.id in ^existing and row.workspace_id == ^workspace_id and
                  row.table_id == ^table.id and row.alive == true,
              lock: "FOR UPDATE"
          )
          |> Map.new(&{&1.id, &1})

    case Enum.find(existing, &(not Map.has_key?(rows, &1))) do
      nil ->
        :ok

      missing ->
        raise Ecto.NoResultsError,
          queryable: from(r in Row, where: r.id == ^missing and r.table_id == ^table.id)
    end

    titles = Map.new(rows, fn {id, row} -> {id, row.title} end)
    cells = CellConflicts.settle!(workspace_id, actor_id, table.id, cells, bases, titles)

    for {row_id, %Field{type: :title}, value} <- cells,
        do: set_row_title!(workspace_id, row_id, actor_id, value)

    stored =
      for {row_id, %Field{type: type} = field, value} <- cells,
          RowValues.stored_type?(type),
          do: {row_id, field, value}

    by_row =
      stored
      |> Enum.group_by(&elem(&1, 0), fn {_row, field, value} -> {field, value} end)
      |> Enum.to_list()

    RowValues.put_rows!(workspace_id, actor_id, table.id, by_row)

    :ok
  end

  def delete_row!(workspace_id, actor_id, row_id, attrs) do
    transact!(fn -> do_delete_row!(workspace_id, actor_id, row_id, attrs) end)
  end

  defp do_delete_row!(workspace_id, actor_id, row_id, attrs) do
    table_id = Map.fetch!(attrs, "tableId")
    # A row this transaction created is no longer one to write cells to.
    note_write(:rows, &Map.delete(&1, row_id))
    table = get_table_block_for_row_change!(workspace_id, table_id)
    row!(workspace_id, table_id, row_id)

    now = DateTime.utc_now()
    remove_relations_for_row!(workspace_id, actor_id, table_id, row_id)

    update_row_page!(workspace_id, row_id, actor_id,
      alive: false,
      deleted_at: now,
      deleted_by: actor_id
    )

    update_row!(row_id, actor_id,
      alive: false,
      deleted_at: now,
      deleted_by: actor_id,
      positions: %{}
    )

    touch_table!(table, actor_id)
  end

  def restore_row!(workspace_id, actor_id, row_id, attrs) do
    table_id = Map.fetch!(attrs, "tableId")
    table = get_table_block_for_row_change!(workspace_id, table_id)
    ensure_row_capacity!(table_id, 1)
    row!(workspace_id, table_id, row_id, alive: false)
    before_row_id = Map.get(attrs, "beforeRowId")
    validate_before_row!(workspace_id, table_id, before_row_id, row_id)

    rank = base_rank_before(workspace_id, table_id, row_id, before_row_id)

    restored =
      update_row_page!(workspace_id, row_id, actor_id,
        alive: true,
        deleted_at: nil,
        deleted_by: nil
      )

    update_row!(row_id, actor_id, alive: true, deleted_at: nil, deleted_by: nil, rank: rank)
    ensure_status_values_for_row!(workspace_id, actor_id, table.id, row_id)
    touch_table!(table, actor_id)
    restored || row!(workspace_id, table_id, row_id)
  end

  def duplicate_row!(workspace_id, actor_id, new_row_id, attrs) do
    table_id = Map.fetch!(attrs, "tableId")
    source_row_id = Map.fetch!(attrs, "sourceRowId")
    table = get_table_block_for_row_change!(workspace_id, table_id)
    source = row!(workspace_id, table_id, source_row_id)
    source_page = row_page(workspace_id, source_row_id)
    before_row_id = Map.get(attrs, "beforeRowId")
    validate_before_row!(workspace_id, table_id, before_row_id, new_row_id)
    if source_page, do: reject_unsupported_duplicate_subtree!(workspace_id, source_page)

    [page] = insert_rows!(workspace_id, actor_id, table, [{new_row_id, source.title, []}])
    rank = base_rank_before(workspace_id, table_id, new_row_id, before_row_id)

    duplicate =
      if source_page && pages_enabled?(table),
        do: clone_page_children!(workspace_id, actor_id, source_page, page),
        else: page

    update_row!(new_row_id, actor_id, rank: rank)
    copy_row_values!(workspace_id, actor_id, table_id, source_row_id, new_row_id)
    ensure_status_values_for_row!(workspace_id, actor_id, table_id, new_row_id)
    touch_table!(table, actor_id)
    duplicate
  end

  def reorder_row!(workspace_id, actor_id, row_id, attrs) do
    table_id = Map.fetch!(attrs, "tableId")
    table = get_table_block_for_row_change!(workspace_id, table_id)
    row!(workspace_id, table_id, row_id)
    view_id = Map.fetch!(attrs, "viewId")
    before_row_id = Map.get(attrs, "beforeRowId")
    validate_before_row!(workspace_id, table_id, before_row_id, row_id)
    validate_table_view!(workspace_id, table_id, view_id)

    put_view_row_before!(workspace_id, actor_id, table_id, view_id, row_id, before_row_id)
    touch_table!(table, actor_id)
  end

  def move_row!(workspace_id, actor_id, row_id, attrs) do
    source_table_id = Map.fetch!(attrs, "sourceTableId")
    target_table_id = Map.fetch!(attrs, "targetTableId")

    if source_table_id == target_table_id do
      raise ArgumentError, "use reorderTableRow with a viewId to reorder within a table"
    else
      tables = lock_tables!(workspace_id, [source_table_id, target_table_id])
      source_table = Map.fetch!(tables, source_table_id)
      target_table = Map.fetch!(tables, target_table_id)
      number = reserve_rows!(target_table_id, 1)
      row!(workspace_id, source_table_id, row_id)
      before_row_id = Map.get(attrs, "beforeRowId")
      validate_before_row!(workspace_id, target_table_id, before_row_id, row_id)

      remove_relations_for_row!(workspace_id, actor_id, source_table_id, row_id)
      clear_row_values!(workspace_id, source_table_id, row_id)
      rank = base_rank_before(workspace_id, target_table_id, row_id, before_row_id)
      source_page = row_page(workspace_id, row_id)
      target_pages? = pages_enabled?(target_table)

      row_changes =
        [table_id: target_table_id, rank: rank, number: number] ++
          if(target_pages?, do: [], else: [restricted: false])

      move = fn ->
        cond do
          source_page && target_pages? ->
            update_row_page!(workspace_id, row_id, actor_id, parent_id: target_table_id)

          source_page ->
            delete_block_subtree!(workspace_id, source_page)

          true ->
            :ok
        end

        update_row!(row_id, actor_id, row_changes)
      end

      # The target table can have other viewers.
      if source_page do
        Backend.PageSync.changing_access(workspace_id, [{:resource, row_id}], move)
      else
        move.()
      end

      touch_table!(source_table, actor_id)
      touch_table!(target_table, actor_id)
      ensure_status_values_for_row!(workspace_id, actor_id, target_table_id, row_id)
    end
  end

  def permanently_delete_row!(workspace_id, actor_id, row_id, attrs) do
    table_id = Map.fetch!(attrs, "tableId")
    table = get_table_block_for_row_change!(workspace_id, table_id)
    row = row!(workspace_id, table_id, row_id, alive: false)

    case row_page(workspace_id, row_id) do
      %Block{} = page ->
        # Who could see it learn it's gone; only they get its id (`Backend.TableSync`).
        Backend.PageSync.changing_access(workspace_id, [{:resource, page.id}], fn ->
          delete_block_subtree!(workspace_id, page)
        end)

      nil ->
        :ok
    end

    Repo.delete!(row)
    touch_table!(table, actor_id)
  end

  def reorder_field!(workspace_id, actor_id, field_id, attrs) do
    table_id = Map.fetch!(attrs, "tableId")
    table = get_table_block_for_update!(workspace_id, table_id)
    field = field!(workspace_id, table_id, field_id, true)

    if field.type == :title do
      raise ArgumentError, "the title field must remain first"
    end

    fields = ordered_fields(workspace_id, table_id)
    before_field_id = Map.get(attrs, "beforeFieldId")

    if before_field_id do
      before_field = field!(workspace_id, table_id, before_field_id, true)

      if before_field.type == :title,
        do: raise(ArgumentError, "the title field must remain first")
    end

    reordered = insert_before_id(Enum.map(fields, & &1.id), field_id, before_field_id)
    title_id = fields |> Enum.find(&(&1.type == :title)) |> then(&if(&1, do: &1.id, else: nil))

    reordered =
      if title_id, do: [title_id | Enum.reject(reordered, &(&1 == title_id))], else: reordered

    reordered
    |> Enum.with_index(1)
    |> Enum.each(fn {id, index} ->
      from(f in Field, where: f.id == ^id and f.workspace_id == ^workspace_id)
      |> Repo.update_all(
        set: [rank: normalized_rank(index), updated_by: actor_id, updated_at: DateTime.utc_now()]
      )
    end)

    touch_table!(table, actor_id)
    field
  end

  def delete_field!(workspace_id, actor_id, field_id, attrs) do
    transact!(fn -> do_delete_field!(workspace_id, actor_id, field_id, attrs) end)
  end

  defp do_delete_field!(workspace_id, actor_id, field_id, attrs) do
    table_id = Map.fetch!(attrs, "tableId")
    table = get_table_block_for_update!(workspace_id, table_id)
    field = field!(workspace_id, table_id, field_id, true)
    if field.type == :title, do: raise(ArgumentError, "the title field cannot be deleted")
    if system_field_type?(field.type), do: raise(ArgumentError, "system fields cannot be deleted")
    Tasks.ensure_field_not_used!(workspace_id, field.id)
    Rollups.ensure_field_not_referenced!(workspace_id, field)
    if field.type == :relation, do: detach_relation_field!(workspace_id, actor_id, field)
    delete_field_values!(workspace_id, table_id, field_id)

    deleted =
      field
      |> Field.changeset(%{
        alive: false,
        deleted_at: DateTime.utc_now(),
        deleted_by: actor_id,
        updated_by: actor_id
      })
      |> Repo.update!()

    # Rollups over its two-way field are no longer stored.
    touch_table!(table, actor_id)
    deleted
  end

  def restore_field!(workspace_id, actor_id, field_id, attrs) do
    table_id = Map.fetch!(attrs, "tableId")
    table = get_table_block_for_update!(workspace_id, table_id)
    field = field!(workspace_id, table_id, field_id, false)

    if field.type == :title and
         Repo.exists?(
           from f in Field,
             where: f.table_id == ^table_id and f.type == :title and f.alive == true
         ) do
      raise ArgumentError, "table already has a title field"
    end

    restored =
      field
      |> Field.changeset(%{
        alive: true,
        deleted_at: nil,
        deleted_by: nil,
        updated_by: actor_id
      })
      |> Repo.update!()

    if restored.type == :status, do: ensure_status_values_for_field!(restored, actor_id)
    touch_table!(table, actor_id)
    restored
  end

  def permanently_delete_field!(workspace_id, actor_id, field_id, attrs) do
    table_id = Map.fetch!(attrs, "tableId")
    table = get_table_block_for_update!(workspace_id, table_id)
    field = field!(workspace_id, table_id, field_id, false)
    if field.type == :title, do: raise(ArgumentError, "the title field cannot be deleted")
    if system_field_type?(field.type), do: raise(ArgumentError, "system fields cannot be deleted")
    Tasks.ensure_field_not_used!(workspace_id, field.id)
    Tasks.delete_inactive_sources_for_field!(workspace_id, field.id)
    Repo.delete!(field)
    touch_table!(table, actor_id)
    field
  end

  def convert_field!(workspace_id, actor_id, field_id, attrs) do
    transact!(fn -> do_convert_field!(workspace_id, actor_id, field_id, attrs) end)
  end

  defp do_convert_field!(workspace_id, actor_id, field_id, attrs) do
    table_id = Map.fetch!(attrs, "tableId")
    target_type = attrs |> Map.fetch!("type") |> parse_field_type()
    table = get_table_block_for_update!(workspace_id, table_id)
    field = field!(workspace_id, table_id, field_id, true)

    if field.type == :title or target_type == :title do
      raise ArgumentError, "the title field type cannot be converted"
    end

    if system_field_type?(field.type) or system_field_type?(target_type) do
      raise ArgumentError, "system field types cannot be converted"
    end

    Tasks.ensure_field_not_used!(workspace_id, field.id)

    Rollups.ensure_field_not_referenced!(workspace_id, field)

    changeset =
      field
      |> Field.changeset(%{
        type: target_type,
        config: Map.get(attrs, "config", %{}),
        updated_by: actor_id
      })

    Rollups.validate_config!(
      workspace_id,
      table_id,
      field_id,
      target_type,
      Ecto.Changeset.get_field(changeset, :config)
    )

    changeset =
      if target_type == :rollup do
        Ecto.Changeset.put_change(changeset, :config_version, field.config_version + 1)
      else
        changeset
      end

    if not changeset.valid?,
      do: raise(Ecto.InvalidChangesetError, action: :update, changeset: changeset)

    if field.type != target_type do
      convert_field_values!(workspace_id, actor_id, table_id, field, target_type)
    end

    updated = Repo.update!(changeset)

    touch_table!(table, actor_id)
    updated
  end

  def create_field_option!(workspace_id, actor_id, option_id, attrs) do
    table_id = Map.fetch!(attrs, "tableId")
    field_id = Map.fetch!(attrs, "fieldId")
    table = get_table_block_for_update!(workspace_id, table_id)
    field = field!(workspace_id, table_id, field_id, true)
    validate_option_field!(field)

    if Repo.aggregate(
         from(option in FieldOption,
           where: option.field_id == ^field_id and option.alive == true
         ),
         :count
       ) >= @max_options_per_field do
      raise ArgumentError,
            "a field cannot have more than #{@max_options_per_field} live options"
    end

    option =
      Repo.insert!(
        FieldOption.changeset(%FieldOption{}, %{
          id: option_id,
          workspace_id: workspace_id,
          table_id: table_id,
          field_id: field_id,
          name: Map.fetch!(attrs, "name"),
          color: Map.get(attrs, "color", "gray"),
          rank: Map.fetch!(attrs, "rank"),
          group: option_group(field.type, Map.get(attrs, "group")),
          alive: true,
          created_by: actor_id,
          updated_by: actor_id
        })
      )

    touch_table!(table, actor_id)
    option
  end

  def update_field_option!(workspace_id, actor_id, option_id, attrs) do
    table_id = Map.fetch!(attrs, "tableId")
    field_id = Map.fetch!(attrs, "fieldId")
    table = get_table_block_for_update!(workspace_id, table_id)
    field = field!(workspace_id, table_id, field_id, true)
    validate_option_field!(field)

    option = field_option!(workspace_id, table_id, field_id, option_id)

    changes =
      attrs
      |> atomize_allowed(~w(name color group))
      |> normalize_option_group(field.type)
      |> Map.put(:updated_by, actor_id)

    updated = option |> FieldOption.changeset(changes) |> Repo.update!()
    touch_table!(table, actor_id)
    updated
  end

  def reorder_field_option!(workspace_id, actor_id, option_id, attrs) do
    table_id = Map.fetch!(attrs, "tableId")
    field_id = Map.fetch!(attrs, "fieldId")
    table = get_table_block_for_update!(workspace_id, table_id)
    field = field!(workspace_id, table_id, field_id, true)
    validate_option_field!(field)
    field_option!(workspace_id, table_id, field_id, option_id)

    before_option_id = Map.get(attrs, "beforeOptionId")
    if before_option_id, do: field_option!(workspace_id, table_id, field_id, before_option_id)

    option_ids =
      Repo.all(
        from option in FieldOption,
          where:
            option.workspace_id == ^workspace_id and option.table_id == ^table_id and
              option.field_id == ^field_id and option.alive == true,
          order_by: [asc: option.rank, asc: option.id],
          select: option.id
      )
      |> insert_before_id(option_id, before_option_id)

    option_ids
    |> Enum.with_index(1)
    |> Enum.each(fn {id, index} ->
      from(option in FieldOption,
        where: option.id == ^id and option.workspace_id == ^workspace_id
      )
      |> Repo.update_all(
        set: [
          rank: normalized_rank(index),
          updated_by: actor_id,
          updated_at: DateTime.utc_now()
        ]
      )
    end)

    touch_table!(table, actor_id)
    field_option!(workspace_id, table_id, field_id, option_id)
  end

  def delete_field_option!(workspace_id, actor_id, option_id, attrs) do
    set_field_option_alive!(workspace_id, actor_id, option_id, attrs, true, false)
  end

  def restore_field_option!(workspace_id, actor_id, option_id, attrs) do
    set_field_option_alive!(workspace_id, actor_id, option_id, attrs, false, true)
  end

  def set_cell!(workspace_id, actor_id, attrs) do
    transact!(fn -> do_set_cell!(workspace_id, actor_id, attrs) end)
  end

  def add_relation!(workspace_id, actor_id, attrs) do
    transact!(fn ->
      field = relation_field_from_attrs!(workspace_id, attrs)
      target_table_id = field.config["targetTableId"]
      if is_nil(target_table_id), do: raise(ArgumentError, "relation field has no target table")
      lock_tables!(workspace_id, [field.table_id, target_table_id])
      row_id = Map.fetch!(attrs, "rowId")
      target_row_id = Map.fetch!(attrs, "targetRowId")
      current = relation_target_ids(workspace_id, field.table_id, row_id, field.id)

      desired =
        if field.config["cardinality"] == "one",
          do: [target_row_id],
          else: current ++ [target_row_id]

      do_set_cell!(workspace_id, actor_id, Map.put(attrs, "value", Enum.uniq(desired)))
    end)
  end

  def remove_relation!(workspace_id, actor_id, attrs) do
    transact!(fn ->
      field = relation_field_from_attrs!(workspace_id, attrs)
      target_table_id = field.config["targetTableId"]
      if is_nil(target_table_id), do: raise(ArgumentError, "relation field has no target table")
      lock_tables!(workspace_id, [field.table_id, target_table_id])
      row_id = Map.fetch!(attrs, "rowId")
      target_row_id = Map.fetch!(attrs, "targetRowId")

      desired =
        workspace_id
        |> relation_target_ids(field.table_id, row_id, field.id)
        |> Enum.reject(&(&1 == target_row_id))

      do_set_cell!(workspace_id, actor_id, Map.put(attrs, "value", desired))
    end)
  end

  @doc """
  The tables whose values depend on writes to `fields`, `[{table_id, field_id}]`, besides the
  tables themselves: a two-way relation's target, and the tables rolling up a written field
  (or a table's last edited time) through a relation to it. One lookup for them all.
  """
  def relation_affected_table_ids(workspace_id, fields) do
    fields =
      for {table_id, field_id} <- fields,
          is_binary(table_id) and is_binary(field_id),
          do: {table_id, field_id}

    found =
      Repo.all(
        from field in Field,
          where:
            field.workspace_id == ^workspace_id and
              field.id in ^Enum.map(fields, &elem(&1, 1))
      )
      |> Map.new(&{{&1.table_id, &1.id}, &1})

    {two_way, others} =
      Enum.split_with(fields, fn key ->
        match?(
          %Field{
            type: :relation,
            config: %{"targetTableId" => target, "twoWayFieldId" => inverse}
          }
          when is_binary(target) and is_binary(inverse),
          found[key]
        )
      end)

    Enum.map(fields, &elem(&1, 0)) ++
      Enum.map(two_way, &found[&1].config["targetTableId"]) ++
      rollup_source_table_ids(workspace_id, others)
  end

  # Tables with a rollup through a relation to one of `fields`' tables, of one of the fields or
  # of the table's last edited time.
  defp rollup_source_table_ids(_workspace_id, []), do: []

  defp rollup_source_table_ids(workspace_id, fields) do
    table_ids = fields |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

    relation_ids =
      Repo.all(
        from field in Field,
          where:
            field.workspace_id == ^workspace_id and field.type == :relation and
              field.alive == true and
              fragment("?->>'targetTableId'", field.config) in ^table_ids,
          select: field.id
      )

    if relation_ids == [] do
      []
    else
      target_field_ids =
        Repo.all(
          from field in Field,
            where:
              field.workspace_id == ^workspace_id and field.table_id in ^table_ids and
                field.alive == true and field.type == :last_edited_time,
            select: field.id
        ) ++ Enum.map(fields, &elem(&1, 1))

      Repo.all(
        from rollup in Field,
          where:
            rollup.workspace_id == ^workspace_id and rollup.type == :rollup and
              rollup.alive == true and
              fragment("?->>'relationFieldId'", rollup.config) in ^relation_ids and
              fragment("?->>'targetFieldId'", rollup.config) in ^target_field_ids,
          select: rollup.table_id,
          distinct: true
      )
    end
  end

  def changed_table_ids_in_current_transaction(workspace_id) do
    Repo.all(
      from table in Block,
        where:
          table.workspace_id == ^workspace_id and table.type == :table and
            fragment("xmin = (pg_current_xact_id()::text)::xid"),
        select: table.id
    )
  end

  defp do_set_cell!(workspace_id, actor_id, attrs) do
    table_id = Map.fetch!(attrs, "tableId")
    row_id = Map.fetch!(attrs, "rowId")
    field_id = Map.fetch!(attrs, "fieldId")
    value = Map.fetch!(attrs, "value")

    field = field!(workspace_id, table_id, field_id, true)

    if system_field_type?(field.type) do
      raise ArgumentError, "system field values are generated and cannot be written"
    end

    normalized_value =
      case CellValue.normalize(field.type, value, field.config) do
        {:ok, normalized} -> normalized
        {:error, message} -> raise ArgumentError, message
      end

    if field.type == :relation do
      set_relation_cell!(
        workspace_id,
        actor_id,
        table_id,
        row_id,
        field_id,
        normalized_value || []
      )
    else
      # Scalar cell writes do not mutate table structure. Taking FOR UPDATE here
      # serialized every write to a table behind the same block row. `FOR KEY SHARE`, taken
      # before the row's lock, waits for field changes and index creation as the value
      # writes and index triggers do, in the same order.
      # Locked already in this transaction: the field read above is read under the lock.
      {table, field} =
        case locked_table(table_id) do
          nil ->
            table =
              Repo.one!(
                from b in Block,
                  where:
                    b.id == ^table_id and b.workspace_id == ^workspace_id and b.type == :table and
                      b.alive == true,
                  lock: "FOR KEY SHARE"
              )

            note_write(:locked, &Map.put(&1, table_id, table))
            {table, field!(workspace_id, table_id, field_id, true)}

          table ->
            {table, field}
        end

      # Multi-value cells are rewritten by deleting and inserting their values; locking the
      # row serializes concurrent writes to it, which would otherwise insert the same value
      # twice. Writes to other rows are not affected.
      if field.type == :title, do: lock_row_pages!([row_id])
      created_row(table_id, row_id) || row!(workspace_id, table_id, row_id, lock: true)
      cells = [{row_id, field, normalized_value}]
      bases = CellConflicts.bases([attrs])

      # A row created in this transaction is known as it was then, without its title.
      titles =
        if field.type == :title and bases != %{},
          do: %{row_id => Repo.one(from r in Row, where: r.id == ^row_id, select: r.title)},
          else: %{}

      result =
        case CellConflicts.settle!(
               workspace_id,
               actor_id,
               table_id,
               cells,
               bases,
               titles
             ) do
          [] ->
            :ok

          [{_row_id, %Field{type: :title}, value}] ->
            set_row_title!(workspace_id, row_id, actor_id, value)

          [{_row_id, %Field{type: type}, nil}] ->
            clear_cell!(workspace_id, table_id, row_id, field_id, type)

          [{_row_id, %Field{type: type}, value}] ->
            upsert_cell!(workspace_id, actor_id, table_id, row_id, field, type, value)
        end

      touch_table!(table, actor_id)
      result
    end
  end

  def serialize_table(workspace_id, table_id, view_id \\ nil) do
    serialize_table_for_user(workspace_id, table_id, view_id, nil)
  end

  def serialize_table_for_user(workspace_id, table_id, view_id, user) do
    Backend.Authz.with_cache(fn ->
      serialize_table_with_permissions(workspace_id, table_id, view_id, user)
    end)
  end

  def serialize_table_metadata_for_user(workspace_id, table_id, view_id, user) do
    workspace_id
    |> get_table_block!(table_id)
    |> serialize_table_metadata_for_user(view_id, user)
  end

  def serialize_table_metadata_for_user(%Block{} = table, view_id, _user) do
    Backend.Authz.with_cache(fn ->
      view =
        if view_id,
          do: validate_table_view!(table.workspace_id, table.id, view_id)

      fields = live_fields(table.workspace_id, table.id, view)

      %{
        tableId: table.id,
        viewId: view_id,
        syncedAt: DateTime.utc_now(),
        schemaOwnedByApp: Backend.Apps.owning_app_id(table.workspace_id, table.id) != nil,
        pagesEnabled: pages_enabled?(table),
        taskSource: Tasks.serialize_source_for_table(table.workspace_id, table, fields),
        fields: Enum.map(fields, &serialize_field/1),
        viewQuery: %{
          filter: RowQuery.view_filter(view),
          orderBy: if(view, do: Map.get(view.properties, "sort", []), else: []),
          securityFilter: nil
        }
      }
    end)
  end

  @doc "A rows payload as clients get it: without what only the server reads of it."
  def client_payload(payload), do: Map.delete(payload, :index_range)

  def serialize_table_rows_for_user(workspace_id, table_id, view_id, params, user) do
    {payload, _resources} =
      serialize_table_rows_with_resources_for_user(
        workspace_id,
        table_id,
        view_id,
        params,
        user
      )

    client_payload(payload)
  end

  def serialize_table_rows_with_resources_for_user(
        workspace_id,
        table_id,
        view_id,
        params,
        user
      ) do
    workspace_id
    |> get_table_block!(table_id)
    |> serialize_table_rows_with_resources_for_user(view_id, params, user)
  end

  def serialize_table_rows_with_resources_for_user(%Block{} = table, view_id, params, user) do
    Backend.Authz.with_cache(fn ->
      workspace_id = table.workspace_id
      table_id = table.id
      view = if view_id, do: validate_table_view!(workspace_id, table_id, view_id)
      fields = live_fields(workspace_id, table_id, view)
      result = RowQuery.query(workspace_id, table, view, user, params)
      rows = RowQuery.with_pages(result.rows)
      row_ids = Enum.map(rows, & &1.id)

      payload = %{
        tableId: table_id,
        viewId: view_id,
        syncedAt: DateTime.utc_now(),
        actors: serialize_row_actors(rows),
        people: serialize_people_if_needed(workspace_id, table_id, row_ids, fields, user),
        rows: Enum.map(rows, &serialize_row/1),
        values:
          serialize_system_values(workspace_id, table_id, rows, fields) ++
            serialize_title_values(rows, fields) ++
            serialize_values(workspace_id, table_id, rows, fields, user),
        page: result.page,
        # For the live query's read set (`Backend.LiveQueries`), not sent: `client_payload/1`.
        index_range: result.index_range,
        query: result.query,
        fields: Enum.map(fields, &serialize_field/1)
      }

      {payload, [table | Enum.flat_map(rows, &if(&1.page, do: [&1.page], else: []))]}
    end)
  end

  @doc """
  A page of a table's rows for `user` (`params` as `Backend.Tables.RowQuery.query/5` takes
  them, with `viewId`), with their values and the user's access to them: `{:ok, payload}`, or
  `:forbidden` when the user can't read the table or the view.
  """
  def query_rows_for_user(%Block{} = table, params, user) do
    ReadCache.with_cache(fn ->
      Backend.Authz.with_cache(fn -> do_query_rows_for_user(table, params, user) end)
    end)
  end

  @doc """
  Grouped row buckets and accurate per-group counts for a table view (`RowQuery.query_groups/5`).
  """
  def query_groups_for_user(%Block{} = table, params, user) do
    ReadCache.with_cache(fn ->
      Backend.Authz.with_cache(fn ->
        view_id = Map.get(params, "viewId")

        if can_read_table_view?(user, table, view_id) do
          workspace_id = table.workspace_id
          table_id = table.id
          view = if view_id, do: validate_table_view!(workspace_id, table_id, view_id)
          fields = live_fields(workspace_id, table_id, view)
          result = RowQuery.query_groups(workspace_id, table, view, user, params)

          all_rows =
            result.groups
            |> Enum.flat_map(& &1.rows)
            |> Enum.uniq_by(& &1.id)
            |> RowQuery.with_pages()

          rows_by_id = Map.new(all_rows, &{&1.id, &1})
          row_ids = Enum.map(all_rows, & &1.id)

          values =
            serialize_system_values(workspace_id, table_id, all_rows, fields) ++
              serialize_title_values(all_rows, fields) ++
              serialize_values(workspace_id, table_id, all_rows, fields, user)

          groups =
            Enum.map(result.groups, fn group ->
              serialized_rows =
                group.rows
                |> Enum.map(&Map.get(rows_by_id, &1.id, &1))
                |> Enum.map(&serialize_row/1)

              %{
                key: group.key,
                label: group.label,
                color: group.color,
                statusGroup: group.statusGroup,
                cellValue: group.cellValue,
                isEmptyGroup: group.isEmptyGroup,
                filter: group.filter,
                totalCount: group.totalCount,
                rows: serialized_rows,
                page: group.page
              }
            end)

          resources = [table | Enum.flat_map(all_rows, &if(&1.page, do: [&1.page], else: []))]
          workspace = Backend.Workspaces.get_workspace!(workspace_id)
          access = Backend.Authz.access_snapshot(user, workspace, resources: resources)

          {:ok,
           %{
             tableId: table_id,
             viewId: view_id,
             syncedAt: DateTime.utc_now(),
             groupByFieldId: result.groupByFieldId,
             groups: groups,
             actors: serialize_row_actors(all_rows),
             people: serialize_people_if_needed(workspace_id, table_id, row_ids, fields, user),
             values: values,
             query: result.query,
             fields: Enum.map(fields, &serialize_field/1),
             access: access
           }}
        else
          :forbidden
        end
      end)
    end)
  end

  @doc """
  A page of a table's rows through `view` for a function (`Backend.Functions.Database`): the
  rows, their values and `page`, without what a client shows of them besides (the people to
  pick, who changed them, the reader's access): `{:ok, %{rows, values, fields, page, query}}`
  with `fields` serialized, or `:forbidden`.
  """
  def query_rows_for_function(%Block{} = table, params, user) do
    ReadCache.with_cache(fn ->
      Backend.Authz.with_cache(fn ->
        if Backend.Authz.can?(user, :view, table) do
          workspace_id = table.workspace_id
          fields = table_fields(workspace_id, table.id)
          result = RowQuery.query(workspace_id, table, nil, user, params)
          rows = result.rows

          {:ok,
           %{
             rows: rows,
             values:
               serialize_system_values(workspace_id, table.id, rows, fields) ++
                 serialize_title_values(rows, fields) ++
                 serialize_values(workspace_id, table.id, rows, fields),
             fields: Enum.map(fields, &serialize_field/1),
             page: result.page,
             index_range: result.index_range,
             query: result.query
           }}
        else
          :forbidden
        end
      end)
    end)
  end

  defp do_query_rows_for_user(table, params, user) do
    view_id = Map.get(params, "viewId")

    if can_read_table_view?(user, table, view_id) do
      {payload, resources} =
        serialize_table_rows_with_resources_for_user(table, view_id, params, user)

      workspace = Backend.Workspaces.get_workspace!(table.workspace_id)
      access = Backend.Authz.access_snapshot(user, workspace, resources: resources)

      {:ok, Map.put(payload, :access, access)}
    else
      :forbidden
    end
  end

  @doc """
  Checks a table's structure after a transaction that touched `block_ids`: a table holds only
  its views (in `children`) and its rows (`table_row = true`), and each live view among them,
  or showing a table among them, sits directly inside the live table it shows,
  so deleting a table deletes its views with it. Indexes of
  tables deleted go too.
  """
  def ensure_database_structure!(_workspace_id, []), do: :ok

  def ensure_database_structure!(workspace_id, block_ids) do
    ids = Enum.map(block_ids, &Ecto.UUID.dump!/1)

    foreign =
      Repo.exists?(
        from block in Block,
          join: table in Block,
          on: table.id == block.parent_id and table.workspace_id == block.workspace_id,
          where:
            block.workspace_id == ^workspace_id and block.id in ^block_ids and
              block.alive == true and block.table_row == false and table.type == :table and
              block.type != :table_view
      )

    if foreign, do: raise(ArgumentError, "a table holds only its views and rows")

    misplaced =
      Repo.all(
        from view in Block,
          left_join: table in Block,
          on:
            fragment("?::text", table.id) == fragment("?->>'tableBlockId'", view.properties) and
              table.workspace_id == view.workspace_id,
          where:
            view.workspace_id == ^workspace_id and view.type == :table_view and
              view.alive == true,
          where:
            view.id in ^block_ids or
              fragment("(?->>'tableBlockId')::uuid = ANY(?)", view.properties, ^ids),
          where:
            is_nil(table.id) or table.type != :table or table.alive != true or
              view.parent_id != table.id,
          select: view.id
      )

    if misplaced != [],
      do: raise(ArgumentError, "a view must be inside the live table it shows")

    for table_id <-
          Repo.all(
            from table in Block,
              where:
                table.workspace_id == ^workspace_id and table.id in ^block_ids and
                  table.type == :table and table.alive == false,
              select: table.id
          ),
        index <- Backend.Tables.RowIndexes.list(table_id),
        do: Backend.Tables.RowIndexes.drop!(table_id, index.name)

    :ok
  end

  @doc "Whether `user` can read rows of `table`."
  def can_read_table_view?(nil, _table, _view_id), do: true
  def can_read_table_view?(user, table, _view_id), do: Backend.Authz.can?(user, :view, table)

  def serialize_available_tables_for_user(workspace_id, user) do
    Backend.Authz.with_cache(fn -> serialize_available_tables(workspace_id, user) end)
  end

  defp serialize_table_with_permissions(workspace_id, table_id, view_id, user) do
    table = get_table_block!(workspace_id, table_id)
    view = if view_id, do: validate_table_view!(workspace_id, table_id, view_id)
    fields = live_fields(workspace_id, table_id, view)

    rows =
      table
      |> ordered_row_blocks(view_id)
      |> then(fn rows ->
        if user do
          table_viewable? = Backend.Authz.can?(user, :view, table)

          Enum.filter(rows, fn row ->
            if row.page,
              do: Backend.Authz.can?(user, :view, row.page),
              else: table_viewable? and not row.restricted
          end)
        else
          rows
        end
      end)

    %{
      tableId: table_id,
      viewId: view_id,
      syncedAt: DateTime.utc_now(),
      availableTables: serialize_available_tables(workspace_id, user),
      actors: serialize_row_actors(rows),
      people:
        serialize_people_if_needed(
          workspace_id,
          table_id,
          Enum.map(rows, & &1.id),
          fields,
          user
        ),
      taskSource: Tasks.serialize_source_for_table(workspace_id, table, fields),
      fields: Enum.map(fields, &serialize_field/1),
      rows: Enum.map(rows, &serialize_row/1),
      values:
        serialize_system_values(workspace_id, table_id, rows, fields) ++
          serialize_title_values(rows, fields) ++
          serialize_values(workspace_id, table_id, Enum.map(rows, & &1.id), fields, user)
    }
  end

  def serialize_row_properties(workspace_id, row_id, user \\ nil) do
    row = Repo.get_by(Row, id: row_id, workspace_id: workspace_id, alive: true)

    with %Row{table_id: table_id} <- row,
         %Block{type: :table, alive: true} = table <-
           Repo.get_by(Block, id: table_id, workspace_id: workspace_id) do
      fields = live_fields(workspace_id, table_id)
      rows = [%{row | page: Repo.get(Block, row.id)}]

      %{
        tableId: table_id,
        viewId: nil,
        syncedAt: DateTime.utc_now(),
        actors: serialize_row_actors(rows),
        people: serialize_people_if_needed(workspace_id, table_id, [row.id], fields, user),
        fields: Enum.map(fields, &serialize_field/1),
        taskSource: Tasks.serialize_source_for_table(workspace_id, table, fields),
        rows: Enum.map(rows, &serialize_row/1),
        values:
          serialize_system_values(workspace_id, table_id, rows, fields) ++
            serialize_title_values(rows, fields) ++
            serialize_values(workspace_id, table_id, [row.id], fields, user)
      }
    else
      _ -> nil
    end
  end

  def set_view_field_visibility!(workspace_id, actor_id, view_id, attrs) do
    table_id = Map.fetch!(attrs, "tableId")
    field_id = Map.fetch!(attrs, "fieldId")
    visible = Map.fetch!(attrs, "visible")

    unless is_boolean(visible), do: raise(ArgumentError, "visible must be a boolean")

    table = get_table_block_for_update!(workspace_id, table_id)
    field!(workspace_id, table_id, field_id, true)
    view = get_table_view_for_update!(workspace_id, table_id, view_id)

    visibility = Map.put(view.properties["fieldVisibility"] || %{}, field_id, visible)

    updated =
      view
      |> Block.system_changeset(%{
        properties: Map.put(view.properties, "fieldVisibility", visibility),
        updated_by: actor_id
      })
      |> Repo.update!()

    touch_table!(table, actor_id)
    updated
  end

  def reorder_view_field!(workspace_id, actor_id, view_id, attrs) do
    table_id = Map.fetch!(attrs, "tableId")
    field_id = Map.fetch!(attrs, "fieldId")
    before_field_id = Map.get(attrs, "beforeFieldId")
    table = get_table_block_for_update!(workspace_id, table_id)
    field!(workspace_id, table_id, field_id, true)
    if before_field_id, do: field!(workspace_id, table_id, before_field_id, true)
    view = get_table_view_for_update!(workspace_id, table_id, view_id)

    ordered_ids =
      workspace_id
      |> canonical_fields(table_id)
      |> order_fields_for_view(view)
      |> Enum.map(& &1.id)
      |> insert_before_id(field_id, before_field_id)

    updated =
      view
      |> Block.system_changeset(%{
        properties: Map.put(view.properties, "fieldOrder", ordered_ids),
        updated_by: actor_id
      })
      |> Repo.update!()

    touch_table!(table, actor_id)
    updated
  end

  defp serialize_field(field) do
    %{
      id: field.id,
      tableId: field.table_id,
      n: field.number,
      name: field.name,
      type: field.type,
      system: system_field_type?(field.type),
      defaultVisible: not system_field_type?(field.type),
      config: field.config,
      # Stored rollups sort and filter; the others are computed for the rows read.
      options:
        Enum.map(field.options, fn option ->
          %{
            id: option.id,
            name: option.name,
            color: option.color,
            group: option.group,
            rank: option.rank
          }
        end),
      rank: field.rank,
      alive: field.alive,
      updatedAt: field.updated_at,
      updatedBy: field.updated_by
    }
  end

  defp live_fields(workspace_id, table_id, view \\ nil) do
    workspace_id |> table_fields(table_id) |> order_fields_for_view(view)
  end

  @doc """
  The table's live fields with their options, title first, then in their order: once per read
  (`Backend.Tables.ReadCache`).
  """
  def table_fields(workspace_id, table_id) do
    ReadCache.fetch({:fields, workspace_id, table_id}, fn ->
      Repo.all(
        from f in Field,
          where: f.workspace_id == ^workspace_id and f.table_id == ^table_id and f.alive == true,
          order_by: [asc: f.rank, asc: f.id]
      )
      |> Enum.sort_by(fn field ->
        {if(field.type == :title, do: 0, else: 1), field.rank, field.id}
      end)
      |> Repo.preload(
        options:
          from(option in FieldOption,
            where: option.alive == true,
            order_by: [asc: option.rank, asc: option.id]
          )
      )
    end)
  end

  # A row as clients keep it: its page as a block, with the row's title, last edit and table.
  defp serialize_row(%Row{} = row) do
    page = row.page || %Block{}

    %{
      id: row.id,
      workspaceId: row.workspace_id,
      spaceId: page.space_id,
      permissionMode: if(row.restricted, do: "restricted", else: "inherit"),
      type: "page",
      alive: row.alive,
      parentId: row.table_id,
      children: page.children || [],
      properties: page.properties || %{},
      text: row.title,
      textSpans: if(page.text == row.title, do: page.text_spans || [], else: []),
      updatedBy: row.updated_by,
      updatedAt: row.updated_at,
      tableId: row.table_id
    }
  end

  @doc "The table's live fields as they are, and serialized (`Backend.TableSync`)."
  def sync_fields(workspace_id, table_id) do
    fields = live_fields(workspace_id, table_id)
    {fields, Enum.map(fields, &serialize_field/1)}
  end

  defp serialize_row_actors(rows) do
    actor_ids =
      rows
      |> Enum.flat_map(&[&1.created_by, &1.updated_by])
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    Repo.all(
      from user in Backend.Accounts.WorkspaceUser,
        where: user.id in ^actor_ids,
        order_by: [asc: user.name, asc: user.email, asc: user.id],
        select: %{id: user.id, name: user.name, avatar: user.avatar}
    )
  end

  defp serialize_people(workspace_id, table_id, row_ids, fields, user) do
    workspace = Workspaces.get_workspace!(workspace_id)

    assigned_ids =
      RowValues.person_ids(
        table_id,
        row_ids,
        for(field <- fields, field.type == :person, do: field.id)
      )

    table = Repo.get_by!(Block, id: table_id, workspace_id: workspace_id)

    active_users =
      workspace
      |> Workspaces.list_effective_users()
      |> then(fn users ->
        if user && user.account_type == "guest" do
          Enum.filter(users, &(&1.id == user.id or &1.id in assigned_ids))
        else
          users
        end
      end)
      |> then(fn users ->
        if user do
          Backend.Authz.with_cache(fn ->
            Backend.Authz.preload_users(Enum.map(users, & &1.id), workspace_id)
            Enum.filter(users, &Backend.Authz.can?(&1, :view, table))
          end)
        else
          users
        end
      end)

    active_ids = MapSet.new(active_users, & &1.id)

    users_by_id =
      if assigned_ids == [] do
        %{}
      else
        Repo.all(from user in WorkspaceUser, where: user.id in ^assigned_ids)
        |> Map.new(&{&1.id, &1})
      end

    active_users
    |> Enum.concat(Enum.map(assigned_ids, &Map.get(users_by_id, &1)))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq_by(& &1.id)
    |> Enum.sort_by(&{String.downcase(&1.name), String.downcase(&1.email), &1.id})
    |> Enum.map(fn user ->
      %{
        id: user.id,
        name: user.name,
        avatar: user.avatar,
        active: MapSet.member?(active_ids, user.id)
      }
    end)
  end

  defp serialize_people_if_needed(workspace_id, table_id, row_ids, fields, user) do
    if Enum.any?(fields, &(&1.type == :person)) do
      serialize_people(workspace_id, table_id, row_ids, fields, user)
    else
      []
    end
  end

  defp serialize_available_tables(workspace_id, user) do
    Repo.all(
      from table in Block,
        where:
          table.workspace_id == ^workspace_id and table.type == :table and table.alive == true,
        order_by: [asc: table.text, asc: table.id]
    )
    |> then(fn tables ->
      if user,
        do: Enum.filter(tables, &Backend.Authz.can?(user, :view, &1)),
        else: tables
    end)
    |> Enum.map(fn table ->
      %{
        id: table.id,
        name: table.text
      }
    end)
  end

  defp serialize_title_values(rows, fields) do
    case Enum.find(fields, &(&1.type == :title)) do
      nil ->
        []

      field ->
        Enum.map(rows, fn row ->
          %{
            tableId: row.table_id,
            rowId: row.id,
            fieldId: field.id,
            type: :title,
            value: row.title,
            updatedAt: row.updated_at,
            updatedBy: row.updated_by
          }
        end)
    end
  end

  defp serialize_system_values(_workspace_id, table_id, rows, fields) do
    system_fields = Enum.filter(fields, &system_field_type?(&1.type))

    for row <- rows,
        field <- system_fields do
      {value, changed_at, changed_by} = system_value(row, field)

      %{
        tableId: table_id,
        rowId: row.id,
        fieldId: field.id,
        type: field.type,
        value: value,
        updatedAt: changed_at,
        updatedBy: changed_by
      }
    end
  end

  defp system_value(row, %{type: :created_time}),
    do: {DateTime.to_iso8601(row.created_at), row.created_at, row.created_by}

  defp system_value(row, %{type: :created_by}),
    do: {row.created_by, row.created_at, row.created_by}

  defp system_value(row, %{type: :last_edited_time}),
    do: {DateTime.to_iso8601(row.updated_at), row.updated_at, row.updated_by}

  defp system_value(row, %{type: :unique_id, config: config}),
    do:
      {%{prefix: Map.get(config, "prefix", ""), number: Integer.to_string(row.number)},
       row.created_at, row.created_by}

  # Row changes exclude each other and wait for field changes and index creation (`FOR
  # UPDATE`), but not for writers holding the table `FOR KEY SHARE` (cell writes and the
  # triggers keeping `Backend.Tables.RowIndexes` entries), which lock it after a row: a
  # stronger lock here would wait for them while they wait for the row.
  defp get_table_block_for_row_change!(workspace_id, table_id) do
    Repo.one!(
      from b in Block,
        where:
          b.id == ^table_id and b.workspace_id == ^workspace_id and b.type == :table and
            b.alive == true,
        lock: "FOR NO KEY UPDATE"
    )
  end

  defp get_table_block_for_update!(workspace_id, table_id) do
    Repo.one!(
      from b in Block,
        where:
          b.id == ^table_id and b.workspace_id == ^workspace_id and b.type == :table and
            b.alive == true,
        lock: "FOR UPDATE"
    )
  end

  defp row!(workspace_id, table_id, row_id, opts \\ []) do
    alive = Keyword.get(opts, :alive, true)

    query =
      from row in Row,
        where:
          row.id == ^row_id and row.workspace_id == ^workspace_id and
            row.table_id == ^table_id and row.alive == ^alive

    query = if Keyword.get(opts, :lock, false), do: lock(query, "FOR UPDATE"), else: query
    Repo.one!(query)
  end

  # Locks rows' pages, in id order: before their rows, wherever both are written.
  defp lock_row_pages!([]), do: :ok

  defp lock_row_pages!(row_ids) do
    Repo.query!("SELECT 1 FROM blocks WHERE id = ANY($1) ORDER BY id FOR UPDATE", [
      Enum.map(row_ids, &Ecto.UUID.dump!/1)
    ])

    :ok
  end

  # The block of a row's page, if the row has one.
  defp row_page(workspace_id, row_id),
    do: Repo.get_by(Block, id: row_id, workspace_id: workspace_id, table_row: true)

  # Sets a row's own columns, as edited by `actor_id`.
  defp update_row!(row_id, actor_id, changes) do
    {1, _} =
      from(row in Row, where: row.id == ^row_id)
      |> Repo.update_all(
        set: changes ++ [updated_by: actor_id, updated_at: DateTime.utc_now()],
        inc: [version: 1]
      )

    :ok
  end

  # Keeps a row's page as the row is: where it is and whether it's alive.
  defp update_row_page!(workspace_id, row_id, actor_id, changes) do
    case row_page(workspace_id, row_id) do
      %Block{} = page ->
        page
        |> Block.system_changeset(Map.new(changes) |> Map.put(:updated_by, actor_id))
        |> Repo.update!()

      nil ->
        nil
    end
  end

  # The table's live rows in its order or the view's, with their pages when present.
  defp ordered_row_blocks(table, view_id) do
    query =
      from row in Row,
        left_join: page in Block,
        on: page.id == row.id,
        where:
          row.workspace_id == ^table.workspace_id and row.table_id == ^table.id and
            row.alive == true,
        select: %{row | page: page}

    query =
      if view_id,
        do:
          order_by(query, [row],
            asc: fragment("COALESCE((?->>?)::bigint, ?)", row.positions, ^view_id, row.rank),
            asc: row.id
          ),
        else: order_by(query, [row], asc: row.rank, asc: row.id)

    Repo.all(query)
  end

  # `rows` read by `RowQuery` (their cells decoded exactly), or row ids to read the cells of.
  # Relations show only the rows `user` can see (`visible_row_ids/3`).
  defp serialize_values(workspace_id, table_id, rows_or_ids, fields, user \\ nil) do
    {row_ids, cells} =
      case rows_or_ids do
        [%Row{} | _] = rows ->
          stored =
            for field <- fields,
                RowValues.stored_type?(field.type),
                into: %{},
                do: {field.id, field}

          {Enum.map(rows, & &1.id),
           Enum.flat_map(rows, &RowValues.cells_of(&1.id, &1.cell_values, &1.cell_edits, stored))}

        row_ids ->
          {row_ids, RowValues.cells(table_id, row_ids, fields)}
      end

    cell_values =
      cells
      |> without_hidden_targets(workspace_id, user)
      |> Enum.map(fn cell ->
        %{
          tableId: table_id,
          rowId: cell.row_id,
          fieldId: cell.field_id,
          type: cell.type,
          value: cell.value,
          updatedAt: cell.updated_at,
          updatedBy: cell.updated_by
        }
      end)

    computed_at = DateTime.utc_now()

    rollup_values =
      Rollups.values(workspace_id, table_id, Enum.filter(fields, &(&1.type == :rollup)), row_ids)
      |> Enum.map(fn value ->
        %{
          tableId: table_id,
          rowId: value.row_id,
          fieldId: value.field_id,
          type: :rollup,
          value: %{valueType: value.value_type, value: value.value},
          # Computed now, or kept up to date by every write.
          updatedAt: computed_at,
          updatedBy: nil
        }
      end)

    cell_values ++ rollup_values
  end

  defp without_hidden_targets(cells, _workspace_id, nil), do: cells

  defp without_hidden_targets(cells, workspace_id, user) do
    targets = for %{type: :relation, value: ids} <- cells, is_list(ids), id <- ids, do: id
    visible = visible_row_ids(workspace_id, targets, user)

    Enum.flat_map(cells, fn
      %{type: :relation, value: ids} = cell when is_list(ids) ->
        case Enum.filter(ids, &MapSet.member?(visible, &1)) do
          [] -> []
          ids -> [%{cell | value: ids}]
        end

      cell ->
        [cell]
    end)
  end

  @doc """
  Of the rows `ids`, those `user` can see (all for `nil`): a relation shows only those, so it
  doesn't reveal rows the user can't open.
  """
  def visible_row_ids(_workspace_id, ids, nil), do: MapSet.new(ids)
  def visible_row_ids(_workspace_id, [], _user), do: MapSet.new()

  def visible_row_ids(workspace_id, ids, user) do
    ids = Enum.uniq(ids)

    rows =
      Repo.all(
        from row in Row,
          where: row.workspace_id == ^workspace_id and row.id in ^ids and row.alive == true,
          select: {row.id, row.table_id, row.restricted}
      )

    {restricted, inherited} = Enum.split_with(rows, &elem(&1, 2))

    visible_inherited =
      inherited
      |> Enum.map(&elem(&1, 1))
      |> Enum.uniq()
      |> then(fn table_ids ->
        if table_ids == [] do
          MapSet.new()
        else
          Repo.all(
            from b in Block,
              where: b.workspace_id == ^workspace_id and b.id in ^table_ids and b.alive == true
          )
          |> Backend.Authz.filter_viewable_blocks(user)
          |> MapSet.new(& &1.id)
        end
      end)
      |> then(fn tables ->
        for {id, table_id, false} <- inherited, MapSet.member?(tables, table_id), do: id
      end)

    visible_restricted =
      if restricted == [] do
        []
      else
        restricted_ids = Enum.map(restricted, &elem(&1, 0))

        Repo.all(
          from b in Block,
            where: b.workspace_id == ^workspace_id and b.id in ^restricted_ids and b.alive == true
        )
        |> Backend.Authz.filter_viewable_blocks(user)
        |> Enum.map(& &1.id)
      end

    MapSet.new(visible_inherited ++ visible_restricted)
  end

  # A row's title: its page's text (when the row has a page) and the row's own copy.
  defp set_row_title!(workspace_id, row_id, actor_id, value) do
    case row_page(workspace_id, row_id) do
      %Block{} = page ->
        text_fields =
          page.id
          |> Blocks.stored_text()
          |> TextCrdt.put_plain_text(value || "", HistorySettings.for_workspace(workspace_id))

        page
        |> Block.system_changeset(Map.put(text_fields, :updated_by, actor_id))
        |> Repo.update!()

        update_row!(row_id, actor_id, title: text_fields.text)

      nil ->
        update_row!(row_id, actor_id, title: value || "")
    end
  end

  # A row's page is deleted, restored or moved only with its row (`delete_row!/4`,
  # `restore_row!/4`, `move_row!/4`), never by an edit of the page alone.
  defp ensure_row_pages_kept!([]), do: :ok

  defp ensure_row_pages_kept!(block_ids) do
    %{rows: changed} =
      Repo.query!(
        """
        SELECT 1 FROM table_rows AS row JOIN blocks AS page ON page.id = row.id
        WHERE row.id = ANY($1)
          AND (page.alive <> row.alive OR page.parent_id IS DISTINCT FROM row.table_id
               OR NOT page.table_row OR page.type <> 'page')
        LIMIT 1
        """,
        [Enum.map(block_ids, &Ecto.UUID.dump!/1)]
      )

    if changed != [],
      do: raise(ArgumentError, "a row's page is deleted, restored or moved with its row")

    :ok
  end

  @doc """
  Keeps rows as their pages are, after their pages changed: their title (the page's text) and
  whether they're restricted on their own. With `actor_id`, as edited by them.
  """
  def sync_row_pages!(row_ids, actor_id \\ nil) do
    Repo.query!(
      """
      UPDATE table_rows AS row
      SET title = page.text, restricted = page.permission_mode = 'restricted',
          updated_at = CASE WHEN $2::uuid IS NULL THEN row.updated_at ELSE now() AT TIME ZONE 'UTC' END,
          updated_by = coalesce($2::uuid, row.updated_by), version = row.version + 1
      FROM blocks AS page
      WHERE page.id = row.id AND row.id = ANY($1)
      """,
      [Enum.map(row_ids, &Ecto.UUID.dump!/1), actor_id && Ecto.UUID.dump!(actor_id)]
    )

    :ok
  end

  defp touch_table!(table, _actor_id) do
    Backend.Operations.track_table_change(table.id)
  end

  defp upsert_cell!(workspace_id, actor_id, table_id, row_id, field, type, value)
       when type in [:text, :number, :boolean, :datetime] do
    RowValues.put!(workspace_id, actor_id, table_id, row_id, field, value)
    value
  end

  defp upsert_cell!(workspace_id, actor_id, table_id, row_id, field, :select, option_id) do
    option_for_field!(workspace_id, table_id, field.id, option_id)
    RowValues.put!(workspace_id, actor_id, table_id, row_id, field, option_id)
    option_id
  end

  defp upsert_cell!(workspace_id, actor_id, table_id, row_id, field, :status, option_id) do
    option = option_for_field!(workspace_id, table_id, field.id, option_id)
    if is_nil(option.group), do: raise(ArgumentError, "status option must belong to a group")
    RowValues.put!(workspace_id, actor_id, table_id, row_id, field, option_id)
    option_id
  end

  defp upsert_cell!(workspace_id, actor_id, table_id, row_id, field, :multi_select, option_ids) do
    Enum.each(option_ids, &option_for_field!(workspace_id, table_id, field.id, &1))
    RowValues.put!(workspace_id, actor_id, table_id, row_id, field, option_ids)
    option_ids
  end

  defp upsert_cell!(workspace_id, actor_id, table_id, row_id, field, :person, user_ids) do
    if field.config["cardinality"] == "one" and length(user_ids) > 1 do
      raise ArgumentError, "person field accepts at most one user"
    end

    selectable_ids =
      workspace_id
      |> Workspaces.get_workspace!()
      |> Workspaces.list_effective_users()
      |> MapSet.new(& &1.id)

    case Enum.find(user_ids, &(not MapSet.member?(selectable_ids, &1))) do
      nil -> :ok
      _user_id -> raise ArgumentError, "person must have access to the workspace"
    end

    RowValues.put!(workspace_id, actor_id, table_id, row_id, field, user_ids)
    user_ids
  end

  defp upsert_cell!(workspace_id, actor_id, table_id, row_id, field, :file, file_ids) do
    if field.config["cardinality"] == "one" and length(file_ids) > 1 do
      raise ArgumentError, "file field accepts at most one file"
    end

    if file_ids != [] do
      found =
        Repo.all(
          from asset in Backend.Files.FileAsset,
            where:
              asset.workspace_id == ^workspace_id and asset.status == "ready" and
                asset.id in ^file_ids,
            select: asset.id
        )
        |> MapSet.new()

      unless Enum.all?(file_ids, &MapSet.member?(found, &1)) do
        raise ArgumentError, "file asset is unavailable in this workspace"
      end
    end

    RowValues.put!(workspace_id, actor_id, table_id, row_id, field, file_ids)
    file_ids
  end

  defp upsert_cell!(workspace_id, actor_id, table_id, row_id, field, :relation, target_row_ids) do
    target_table_id = Map.get(field.config, "targetTableId")

    if is_nil(target_table_id), do: raise(ArgumentError, "relation field has no target table")

    if Map.get(field.config, "cardinality", "many") == "one" and length(target_row_ids) > 1 do
      raise ArgumentError, "relation field accepts at most one row"
    end

    get_table_block!(workspace_id, target_table_id)
    ensure_rows!(workspace_id, target_table_id, target_row_ids)
    put_relation_ids!(workspace_id, actor_id, table_id, row_id, field.id, target_row_ids)
    target_row_ids
  end

  # Raises unless every one of `row_ids` is a live row of the table.
  defp ensure_rows!(_workspace_id, _table_id, []), do: :ok

  defp ensure_rows!(workspace_id, table_id, row_ids) do
    found =
      Repo.all(
        from row in live_rows_query(workspace_id, table_id),
          where: row.id in ^row_ids,
          select: row.id
      )

    case Enum.uniq(row_ids) -- found do
      [] ->
        :ok

      [missing | _] ->
        raise Ecto.NoResultsError,
          queryable: from(r in Row, where: r.id == ^missing and r.table_id == ^table_id)
    end
  end

  defp set_relation_cell!(workspace_id, actor_id, table_id, row_id, field_id, target_row_ids) do
    initial_field = field!(workspace_id, table_id, field_id, true)
    target_table_id = initial_field.config["targetTableId"]
    if is_nil(target_table_id), do: raise(ArgumentError, "relation field has no target table")

    tables = lock_tables!(workspace_id, [table_id, target_table_id])
    field = field!(workspace_id, table_id, field_id, true)
    validate_relation_config!(workspace_id, table_id, field.id, field.type, field.config)

    if field.config["targetTableId"] != target_table_id do
      raise ArgumentError, "relation target changed while the value was being written"
    end

    if field.config["cardinality"] == "one" and length(target_row_ids) > 1 do
      raise ArgumentError, "relation field accepts at most one row"
    end

    row!(workspace_id, table_id, row_id)
    ensure_rows!(workspace_id, target_table_id, target_row_ids)

    previous_target_ids = relation_target_ids(workspace_id, table_id, row_id, field.id)
    inverse = inverse_relation_field(workspace_id, field)

    if target_table_id == table_id do
      Tasks.validate_parent_relation_write!(
        workspace_id,
        table_id,
        field,
        inverse,
        row_id,
        target_row_ids
      )
    end

    if inverse do
      Enum.each(previous_target_ids -- target_row_ids, fn target_row_id ->
        delete_relation_edge!(workspace_id, target_table_id, target_row_id, inverse.id, row_id)
      end)

      Enum.each(target_row_ids, fn target_row_id ->
        enforce_inverse_cardinality!(workspace_id, field, inverse, row_id, target_row_id)
      end)
    end

    put_relation_ids!(workspace_id, actor_id, table_id, row_id, field.id, target_row_ids)

    target_row_ids
    |> Enum.each(fn target_row_id ->
      if inverse do
        insert_relation_edge!(
          workspace_id,
          actor_id,
          target_table_id,
          target_row_id,
          inverse.id,
          table_id,
          row_id,
          relation_count(workspace_id, target_table_id, target_row_id, inverse.id) + 1
        )
      end
    end)

    touch_table!(Map.fetch!(tables, table_id), actor_id)
    if inverse, do: touch_table!(Map.fetch!(tables, target_table_id), actor_id)
    target_row_ids
  end

  defp enforce_inverse_cardinality!(workspace_id, field, inverse, row_id, target_row_id) do
    if inverse.config["cardinality"] == "one" do
      existing_source_row_ids =
        relation_target_ids(workspace_id, inverse.table_id, target_row_id, inverse.id)
        |> Enum.reject(&(&1 == row_id))

      Enum.each(existing_source_row_ids, fn existing_source_row_id ->
        delete_relation_edge!(
          workspace_id,
          field.table_id,
          existing_source_row_id,
          field.id,
          target_row_id
        )
      end)

      clear_relation_source!(workspace_id, inverse.table_id, target_row_id, inverse.id)
      existing_source_row_ids
    else
      []
    end
  end

  # Relations are cells: a row's linked rows, in order, under the relation field
  # (`Backend.Tables.RowValues`). Rows linking to a row are found by containment.
  defp relation_target_ids(_workspace_id, table_id, row_id, field_id) do
    %{rows: rows} =
      Repo.query!(
        "SELECT cell_values -> $3::text FROM table_rows WHERE id = $1 AND table_id = $2",
        [Ecto.UUID.dump!(row_id), Ecto.UUID.dump!(table_id), field_id]
      )

    case rows do
      [[ids]] when is_list(ids) -> ids
      _ -> []
    end
  end

  defp put_relation_ids!(workspace_id, actor_id, table_id, row_id, field_id, ids) do
    RowValues.put!(
      workspace_id,
      actor_id,
      table_id,
      row_id,
      %Field{id: field_id, table_id: table_id, type: :relation},
      Enum.uniq(ids)
    )
  end

  defp relation_count(workspace_id, table_id, row_id, field_id),
    do: length(relation_target_ids(workspace_id, table_id, row_id, field_id))

  defp clear_relation_source!(workspace_id, table_id, row_id, field_id),
    do: put_relation_ids!(workspace_id, nil, table_id, row_id, field_id, [])

  defp delete_relation_edge!(workspace_id, table_id, row_id, field_id, target_row_id) do
    current = relation_target_ids(workspace_id, table_id, row_id, field_id)

    if target_row_id in current,
      do:
        put_relation_ids!(
          workspace_id,
          nil,
          table_id,
          row_id,
          field_id,
          List.delete(current, target_row_id)
        )
  end

  # Links `source_row_id` to `target_row_id` at `position` (from 1) of its links.
  defp insert_relation_edge!(
         workspace_id,
         actor_id,
         source_table_id,
         source_row_id,
         source_field_id,
         _target_table_id,
         target_row_id,
         position
       ) do
    current =
      workspace_id
      |> relation_target_ids(source_table_id, source_row_id, source_field_id)
      |> List.delete(target_row_id)

    ids = List.insert_at(current, min(position - 1, length(current)), target_row_id)

    put_relation_ids!(
      workspace_id,
      actor_id,
      source_table_id,
      source_row_id,
      source_field_id,
      ids
    )
  end

  defp clear_cell!(workspace_id, table_id, row_id, field_id, :relation),
    do: clear_relation_source!(workspace_id, table_id, row_id, field_id)

  defp clear_cell!(workspace_id, table_id, row_id, field_id, type) do
    if not RowValues.stored_type?(type),
      do: raise(ArgumentError, "unsupported editable field type #{type}")

    field = field!(workspace_id, table_id, field_id, true)
    RowValues.put!(workspace_id, nil, table_id, row_id, field, nil)
  end

  # Remembered only once read under the table's lock, which keeps others from changing it.
  defp field!(workspace_id, table_id, field_id, true) do
    load = fn ->
      Repo.get_by!(Field,
        id: field_id,
        workspace_id: workspace_id,
        table_id: table_id,
        alive: true
      )
    end

    if table_locked?(table_id),
      do: remembered({:field, workspace_id, table_id, field_id}, load),
      else: load.()
  end

  defp field!(workspace_id, table_id, field_id, alive) do
    Repo.get_by!(Field,
      id: field_id,
      workspace_id: workspace_id,
      table_id: table_id,
      alive: alive
    )
  end

  defp field_option!(workspace_id, table_id, field_id, option_id) do
    Repo.get_by!(FieldOption,
      id: option_id,
      workspace_id: workspace_id,
      table_id: table_id,
      field_id: field_id
    )
  end

  defp set_field_option_alive!(
         workspace_id,
         actor_id,
         option_id,
         attrs,
         current_alive,
         next_alive
       ) do
    table_id = Map.fetch!(attrs, "tableId")
    field_id = Map.fetch!(attrs, "fieldId")
    table = get_table_block_for_update!(workspace_id, table_id)
    field = field!(workspace_id, table_id, field_id, true)
    validate_option_field!(field)

    option =
      Repo.get_by!(FieldOption,
        id: option_id,
        workspace_id: workspace_id,
        table_id: table_id,
        field_id: field_id,
        alive: current_alive
      )

    if field.type == :status and next_alive == false do
      default_option = status_default_option!(workspace_id, table_id, field)

      if option.id == default_option.id do
        raise ArgumentError, "the default status option cannot be deleted"
      end

      RowValues.replace_option!(actor_id, field, option_id, default_option.id)
    end

    updated =
      option
      |> FieldOption.changeset(%{alive: next_alive, updated_by: actor_id})
      |> Repo.update!()

    if next_alive == false do
      if field.type in [:select, :multi_select], do: RowValues.remove_option!(field, option_id)
    end

    touch_table!(table, actor_id)
    updated
  end

  defp ordered_fields(workspace_id, table_id) do
    Repo.all(
      from f in Field,
        where: f.workspace_id == ^workspace_id and f.table_id == ^table_id and f.alive == true,
        order_by: [asc: f.rank, asc: f.id]
    )
  end

  defp canonical_fields(workspace_id, table_id) do
    Repo.all(
      from field in Field,
        where:
          field.workspace_id == ^workspace_id and field.table_id == ^table_id and
            field.alive == true,
        order_by: [asc: field.rank, asc: field.id]
    )
    |> Enum.sort_by(fn field ->
      {if(field.type == :title, do: 0, else: 1), field.rank, field.id}
    end)
  end

  defp order_fields_for_view(fields, nil), do: fields

  defp order_fields_for_view(fields, view) do
    by_id = Map.new(fields, &{&1.id, &1})

    ordered =
      view.properties["fieldOrder"]
      |> List.wrap()
      |> Enum.uniq()
      |> Enum.map(&Map.get(by_id, &1))
      |> Enum.reject(&is_nil/1)

    ordered_ids = MapSet.new(ordered, & &1.id)
    ordered ++ Enum.reject(fields, &MapSet.member?(ordered_ids, &1.id))
  end

  defp validate_before_row!(_workspace_id, _table_id, nil, _row_id), do: :ok
  defp validate_before_row!(_workspace_id, _table_id, row_id, row_id), do: :ok

  defp validate_before_row!(workspace_id, table_id, before_row_id, _row_id) do
    row!(workspace_id, table_id, before_row_id)
    :ok
  end

  defp live_rows_query(workspace_id, table_id) do
    from row in Row,
      where: row.workspace_id == ^workspace_id and row.table_id == ^table_id and row.alive == true
  end

  # Row counts are kept by the trigger on `table_rows` (`table_row_counts`); counting the rows
  # of a large table here took a second.
  defp ensure_row_capacity!(table_id, adding) do
    count =
      Repo.one(
        from counts in "table_row_counts",
          where: counts.table_id == type(^table_id, :binary_id),
          select: counts.row_count
      ) || 0

    if count + adding > @max_rows_per_table do
      raise ArgumentError, "a table cannot have more than #{@max_rows_per_table} rows"
    end
  end

  defp next_base_row_rank(workspace_id, table_id) do
    Repo.one(from row in live_rows_query(workspace_id, table_id), select: max(row.rank))
    |> case do
      nil -> @row_rank_gap
      rank -> rank + @row_rank_gap
    end
  end

  defp base_rank_before(workspace_id, table_id, row_id, before_row_id) do
    ranked =
      from row in live_rows_query(workspace_id, table_id),
        where: row.id != ^row_id,
        select: %{id: row.id, rank: row.rank}

    case insertion_rank(ranked, before_row_id) do
      {:ok, rank} ->
        rank

      :rebalance ->
        rebalance_base_rows!(ordered_row_ids(ranked))
        {:ok, rank} = insertion_rank(ranked, before_row_id)
        rank
    end
  end

  defp put_view_row_before!(workspace_id, actor_id, table_id, view_id, row_id, before_row_id) do
    ranked =
      from row in live_rows_query(workspace_id, table_id),
        where: row.id != ^row_id,
        select: %{
          id: row.id,
          rank: fragment("COALESCE((?->>?)::bigint, ?)", row.positions, ^view_id, row.rank)
        }

    rank =
      case insertion_rank(ranked, before_row_id) do
        {:ok, value} ->
          value

        :rebalance ->
          rebalance_view_rows!(table_id, view_id, ordered_row_ids(ranked))
          {:ok, value} = insertion_rank(ranked, before_row_id)
          value
      end

    row = row!(workspace_id, table_id, row_id)

    positions =
      if rank == row.rank,
        do: Map.delete(row.positions, view_id),
        else: Map.put(row.positions, view_id, rank)

    update_row!(row_id, actor_id, positions: positions)
  end

  # The rank that places a row before `before_id`, or last when it's nil, among `ranked`, a query
  # of the other rows' `id` and `rank`. Only the rows it goes between are read: a table can have
  # a million.
  defp insertion_rank(ranked, nil) do
    case Repo.one(from row in subquery(ranked), select: max(row.rank)) do
      nil -> {:ok, @row_rank_gap}
      last_rank -> {:ok, last_rank + @row_rank_gap}
    end
  end

  defp insertion_rank(ranked, before_id) do
    next_rank =
      Repo.one(from row in subquery(ranked), where: row.id == ^before_id, select: row.rank) ||
        raise ArgumentError, "target is not in the ordered collection"

    previous_rank =
      Repo.one(
        from row in subquery(ranked),
          where:
            fragment(
              "(?, ?) < (?, ?)",
              row.rank,
              row.id,
              type(^next_rank, :integer),
              type(^before_id, Ecto.UUID)
            ),
          order_by: [desc: row.rank, desc: row.id],
          limit: 1,
          select: row.rank
      )

    cond do
      previous_rank == nil -> {:ok, next_rank - @row_rank_gap}
      next_rank - previous_rank > 1 -> {:ok, div(previous_rank + next_rank, 2)}
      true -> :rebalance
    end
  end

  defp ordered_row_ids(ranked) do
    Repo.all(from row in subquery(ranked), order_by: [asc: row.rank, asc: row.id], select: row.id)
  end

  defp rebalance_base_rows!(ordered_ids) do
    Repo.query!(
      """
      UPDATE table_rows AS row SET rank = ranked.position * $2, version = row.version + 1
      FROM unnest($1::uuid[]) WITH ORDINALITY AS ranked(id, position)
      WHERE row.id = ranked.id
      """,
      [Enum.map(ordered_ids, &Ecto.UUID.dump!/1), @row_rank_gap]
    )
  end

  defp rebalance_view_rows!(table_id, view_id, ordered_ids) do
    Repo.query!(
      """
      UPDATE table_rows AS row
      SET positions = row.positions || jsonb_build_object($2::text, ranked.position * $3),
          version = row.version + 1
      FROM unnest($1::uuid[]) WITH ORDINALITY AS ranked(id, position)
      WHERE row.id = ranked.id AND row.table_id = $4
      """,
      [
        Enum.map(ordered_ids, &Ecto.UUID.dump!/1),
        view_id,
        @row_rank_gap,
        Ecto.UUID.dump!(table_id)
      ]
    )
  end

  defp validate_table_view!(workspace_id, table_id, view_id) do
    view =
      Repo.get_by!(Block,
        id: view_id,
        workspace_id: workspace_id,
        type: :table_view,
        alive: true
      )

    if view.properties["tableBlockId"] != table_id do
      raise ArgumentError, "table view does not reference the supplied table"
    end

    view
  end

  defp get_table_view_for_update!(workspace_id, table_id, view_id) do
    view =
      Repo.one!(
        from block in Block,
          where:
            block.id == ^view_id and block.workspace_id == ^workspace_id and
              block.type == :table_view and block.alive == true,
          lock: "FOR UPDATE"
      )

    if view.properties["tableBlockId"] != table_id do
      raise ArgumentError, "table view does not reference the supplied table"
    end

    view
  end

  defp insert_before_id(ids, id, nil), do: Enum.reject(ids, &(&1 == id)) ++ [id]

  defp insert_before_id(ids, id, id), do: ids

  defp insert_before_id(ids, id, before_id) do
    ids = Enum.reject(ids, &(&1 == id))

    case Enum.split_while(ids, &(&1 != before_id)) do
      {before, [^before_id | after_ids]} -> before ++ [id, before_id | after_ids]
      _ -> raise ArgumentError, "target is not in the ordered collection"
    end
  end

  defp normalized_rank(index),
    do: "a" <> String.pad_leading(Integer.to_string(index * 1000), 12, "0")

  # For row writes across tables (moves, relations): as `get_table_block_for_row_change!/2`.
  defp lock_tables!(workspace_id, table_ids) do
    table_ids
    |> Enum.uniq()
    |> Enum.sort()
    |> then(fn ids ->
      Repo.all(
        from b in Block,
          where:
            b.workspace_id == ^workspace_id and b.id in ^ids and b.type == :table and
              b.alive == true,
          order_by: [asc: b.id],
          lock: "FOR NO KEY UPDATE"
      )
    end)
    |> Map.new(&{&1.id, &1})
    |> tap(fn tables ->
      if map_size(tables) != table_ids |> Enum.uniq() |> length() do
        raise Ecto.NoResultsError, queryable: Block
      end
    end)
  end

  defp clear_row_values!(_workspace_id, table_id, row_id),
    do: RowValues.clear_row!(table_id, row_id)

  defp delete_block_subtree!(workspace_id, block) do
    children =
      Repo.all(
        from b in Block, where: b.workspace_id == ^workspace_id and b.parent_id == ^block.id
      )

    Enum.each(children, &delete_block_subtree!(workspace_id, &1))
    Repo.delete!(block)
  end

  defp reject_unsupported_duplicate_subtree!(workspace_id, root) do
    descendants = descendant_blocks(workspace_id, root)

    case Enum.find(descendants, &(&1.type == :table)) do
      nil ->
        :ok

      block ->
        raise ArgumentError, "cannot duplicate row containing #{block.type} block #{block.id}"
    end
  end

  defp descendant_blocks(workspace_id, root) do
    children =
      Repo.all(
        from block in Block,
          where: block.workspace_id == ^workspace_id and block.parent_id == ^root.id
      )

    children ++ Enum.flat_map(children, &descendant_blocks(workspace_id, &1))
  end

  # A row's duplicate (`page`) gets copies of the source page's blocks and properties.
  defp clone_page_children!(workspace_id, actor_id, source, page) do
    page = Repo.get!(Block, page.id)

    page
    |> Block.system_changeset(%{properties: source.properties})
    |> Repo.update!()
    |> clone_children!(workspace_id, actor_id, source)
  end

  defp clone_block_subtree!(workspace_id, actor_id, source, parent_id, clone_id) do
    clone =
      Repo.insert!(
        Block.system_changeset(%Block{}, %{
          id: clone_id,
          workspace_id: workspace_id,
          space_id: source.space_id,
          type: source.type,
          alive: true,
          parent_id: parent_id,
          children: [],
          properties: source.properties,
          text_state: Map.get(Blocks.text_states([source.id]), source.id),
          text: source.text,
          text_spans: source.text_spans,
          created_by: actor_id,
          updated_by: actor_id
        })
      )

    clone_children!(clone, workspace_id, actor_id, source)
  end

  defp clone_children!(clone, workspace_id, actor_id, source) do
    source_children =
      Repo.all(
        from block in Block,
          where:
            block.workspace_id == ^workspace_id and block.id in ^source.children and
              block.parent_id == ^source.id and block.alive == true
      )
      |> Map.new(&{&1.id, &1})

    cloned_child_ids =
      source.children
      |> Enum.map(&Map.get(source_children, &1))
      |> Enum.reject(&is_nil/1)
      |> Enum.map(fn child ->
        child_id = Ecto.UUID.generate()
        clone_block_subtree!(workspace_id, actor_id, child, clone.id, child_id)
        child_id
      end)

    clone
    |> Block.system_changeset(%{children: cloned_child_ids, updated_by: actor_id})
    |> Repo.update!()
  end

  # The duplicate gets the source's cells, and its relations their other sides.
  defp copy_row_values!(workspace_id, actor_id, table_id, source_row_id, target_row_id) do
    RowValues.copy_row!(actor_id, table_id, source_row_id, target_row_id)

    for %Field{type: :relation, config: %{"twoWayFieldId" => inverse}} = field
        when is_binary(inverse) <- live_fields(workspace_id, table_id),
        ids = relation_target_ids(workspace_id, table_id, source_row_id, field.id),
        ids != [] do
      set_relation_cell!(workspace_id, actor_id, table_id, target_row_id, field.id, ids)
    end
  end

  defp convert_field_values!(_workspace_id, actor_id, _table_id, field, target_type) do
    convertible_type!(field.type)
    convertible_type!(target_type)

    RowValues.convert_field!(
      actor_id,
      field,
      target_type,
      &convert_value!(&1, field.type, target_type),
      @convert_chunk
    )
  end

  defp delete_field_values!(_workspace_id, table_id, field_id),
    do: RowValues.delete_fields!(table_id, [field_id])

  defp validate_relation_config!(_workspace_id, _table_id, _field_id, type, _config)
       when type != :relation,
       do: :ok

  defp validate_relation_config!(_workspace_id, _table_id, _field_id, :relation, config)
       when not is_map(config),
       do: :ok

  defp validate_relation_config!(workspace_id, table_id, field_id, :relation, config) do
    target_table_id = config["targetTableId"]
    inverse_field_id = config["twoWayFieldId"]

    if inverse_field_id && is_nil(target_table_id) do
      raise ArgumentError, "two-way relation requires a target table"
    end

    if target_table_id do
      get_table_block!(workspace_id, target_table_id)
    end

    if config["cardinality"] == "one" and
         RowValues.any_multiple?(%Field{id: field_id, table_id: table_id}) do
      raise ArgumentError, "relation field already contains rows with multiple targets"
    end

    if inverse_field_id do
      if inverse_field_id == field_id,
        do: raise(ArgumentError, "relation field cannot be its own inverse")

      inverse = field!(workspace_id, target_table_id, inverse_field_id, true)
      if inverse.type != :relation, do: raise(ArgumentError, "inverse field must be a relation")

      if inverse.config["targetTableId"] != table_id do
        raise ArgumentError, "inverse relation field must target the source table"
      end

      case inverse.config["twoWayFieldId"] do
        nil -> :ok
        ^field_id -> :ok
        _other -> raise ArgumentError, "inverse relation field is already paired"
      end

      validate_relation_pair_cardinality!(workspace_id, table_id, field_id, config, inverse)
    end

    :ok
  end

  defp sync_inverse_relation_field!(workspace_id, actor_id, previous, updated) do
    previous_inverse_id = relation_inverse_id(previous)
    next_inverse_id = relation_inverse_id(updated)

    relation_target_changed? =
      not is_nil(previous) and previous.type == :relation and
        previous.config["targetTableId"] != updated.config["targetTableId"]

    inverse_changed? = previous_inverse_id != next_inverse_id

    if previous_inverse_id && inverse_changed? do
      unlink_inverse_relation_field!(workspace_id, actor_id, previous_inverse_id, updated.id)
    end

    if relation_target_changed? do
      delete_relation_field_edges!(workspace_id, updated.id)
    end

    if next_inverse_id do
      inverse = Repo.get!(Field, next_inverse_id)
      inverse_needs_link? = inverse.config["twoWayFieldId"] != updated.id

      inverse =
        if inverse_needs_link? do
          inverse
          |> Field.changeset(%{
            config: Map.put(inverse.config, "twoWayFieldId", updated.id),
            updated_by: actor_id
          })
          |> Repo.update!()
        else
          inverse
        end

      if inverse_changed? do
        merge_relation_pair_edges!(workspace_id, actor_id, updated, inverse)
      end

      if inverse_changed? or inverse_needs_link? do
        get_table_block_for_update!(workspace_id, inverse.table_id)
        |> touch_table!(actor_id)
      end
    end

    :ok
  end

  defp validate_relation_pair_cardinality!(workspace_id, table_id, field_id, config, inverse) do
    current = Repo.get_by(Field, id: field_id, workspace_id: workspace_id, table_id: table_id)

    if is_nil(current) or current.config["twoWayFieldId"] != inverse.id do
      source_pairs =
        if current && current.config["targetTableId"] != config["targetTableId"],
          do: MapSet.new(),
          else: relation_pairs(workspace_id, field_id, :forward)

      pairs = MapSet.union(source_pairs, relation_pairs(workspace_id, inverse.id, :inverse))

      source_conflict? =
        config["cardinality"] == "one" and cardinality_conflict?(pairs, 0)

      inverse_conflict? =
        inverse.config["cardinality"] == "one" and cardinality_conflict?(pairs, 1)

      if source_conflict? or inverse_conflict? do
        raise ArgumentError, "pairing relation fields would violate cardinality"
      end
    end

    :ok
  end

  # `{source_row_id, target_row_id}` of every link of a relation field (`:forward`), or
  # `{target, source}` (`:inverse`).
  defp relation_pairs(workspace_id, field_id, direction) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT row.id::text, target
        FROM table_rows AS row, jsonb_array_elements_text(row.cell_values -> $2::text) AS target
        WHERE row.workspace_id = $1 AND row.cell_values ? $2::text
          AND jsonb_typeof(row.cell_values -> $2::text) = 'array'
        """,
        [Ecto.UUID.dump!(workspace_id), field_id]
      )

    MapSet.new(rows, fn [source, target] ->
      if direction == :forward, do: {source, target}, else: {target, source}
    end)
  end

  defp cardinality_conflict?(pairs, tuple_index) do
    pairs
    |> Enum.group_by(&elem(&1, tuple_index))
    |> Enum.any?(fn {_row_id, row_pairs} -> length(row_pairs) > 1 end)
  end

  defp merge_relation_pair_edges!(workspace_id, actor_id, field, inverse) do
    pairs =
      MapSet.union(
        relation_pairs(workspace_id, field.id, :forward),
        relation_pairs(workspace_id, inverse.id, :inverse)
      )

    Enum.each(pairs, fn {source_row_id, target_row_id} ->
      ensure_relation_edge!(
        workspace_id,
        actor_id,
        field.table_id,
        source_row_id,
        field.id,
        inverse.table_id,
        target_row_id
      )

      ensure_relation_edge!(
        workspace_id,
        actor_id,
        inverse.table_id,
        target_row_id,
        inverse.id,
        field.table_id,
        source_row_id
      )
    end)
  end

  defp ensure_relation_edge!(
         workspace_id,
         actor_id,
         source_table_id,
         source_row_id,
         source_field_id,
         target_table_id,
         target_row_id
       ) do
    exists? =
      target_row_id in relation_target_ids(
        workspace_id,
        source_table_id,
        source_row_id,
        source_field_id
      )

    unless exists? do
      insert_relation_edge!(
        workspace_id,
        actor_id,
        source_table_id,
        source_row_id,
        source_field_id,
        target_table_id,
        target_row_id,
        relation_count(workspace_id, source_table_id, source_row_id, source_field_id) + 1
      )
    end
  end

  defp relation_inverse_id(%Field{type: :relation, config: config}), do: config["twoWayFieldId"]
  defp relation_inverse_id(_field), do: nil

  defp inverse_relation_field(workspace_id, field) do
    case relation_inverse_id(field) do
      nil -> nil
      inverse_id -> field!(workspace_id, field.config["targetTableId"], inverse_id, true)
    end
  end

  defp unlink_inverse_relation_field!(workspace_id, actor_id, inverse_field_id, source_field_id) do
    case Repo.get_by(Field, id: inverse_field_id, workspace_id: workspace_id, alive: true) do
      %Field{type: :relation} = inverse ->
        if inverse.config["twoWayFieldId"] == source_field_id do
          inverse
          |> Field.changeset(%{
            config: Map.delete(inverse.config, "twoWayFieldId"),
            updated_by: actor_id
          })
          |> Repo.update!()

          get_table_block_for_update!(workspace_id, inverse.table_id)
          |> touch_table!(actor_id)
        end

      _ ->
        :ok
    end
  end

  defp detach_relation_field!(workspace_id, actor_id, field) do
    inverse_id = relation_inverse_id(field)
    delete_relation_field_edges!(workspace_id, field.id)

    if inverse_id do
      delete_relation_field_edges!(workspace_id, inverse_id)
      unlink_inverse_relation_field!(workspace_id, actor_id, inverse_id, field.id)
    end
  end

  defp delete_relation_field_edges!(workspace_id, field_id) do
    Repo.query!(
      """
      UPDATE table_rows
      SET cell_values = cell_values - $2::text, cell_edits = cell_edits - $2::text,
          version = version + 1
      WHERE workspace_id = $1 AND cell_values ? $2::text
      """,
      [Ecto.UUID.dump!(workspace_id), field_id]
    )
  end

  # A row leaving its table (deleted or moved): its links and the links to it go.
  defp remove_relations_for_row!(workspace_id, actor_id, current_table_id, row_id) do
    fields = live_fields(workspace_id, current_table_id)

    for %Field{type: :relation} = field <- fields do
      inverse = inverse_relation_field(workspace_id, field)

      if inverse do
        for target <- relation_target_ids(workspace_id, current_table_id, row_id, field.id),
            do: delete_relation_edge!(workspace_id, inverse.table_id, target, inverse.id, row_id)
      end

      clear_relation_source!(workspace_id, current_table_id, row_id, field.id)
    end

    # Links to it from relations to its table, found through the cells' index.
    linking =
      Repo.all(
        from field in Field,
          where:
            field.workspace_id == ^workspace_id and field.type == :relation and
              field.alive == true and
              fragment("?->>'targetTableId'", field.config) == ^current_table_id
      )

    for field <- linking do
      %{num_rows: changed} =
        Repo.query!(
          """
          UPDATE table_rows
          SET cell_values = CASE WHEN jsonb_array_length(cell_values -> $2::text) = 1
                THEN cell_values - $2::text
                ELSE jsonb_set(cell_values, ARRAY[$2::text], (cell_values -> $2::text) - $3::text) END,
              cell_edits = CASE WHEN jsonb_array_length(cell_values -> $2::text) = 1
                THEN cell_edits - $2::text ELSE cell_edits END,
              version = version + 1
          WHERE table_id = $1 AND cell_values @> $4::text::jsonb
          """,
          [
            Ecto.UUID.dump!(field.table_id),
            field.id,
            row_id,
            Jason.encode!(%{field.id => [row_id]})
          ]
        )

      if changed > 0 and field.table_id != current_table_id,
        do: get_table_block_for_update!(workspace_id, field.table_id) |> touch_table!(actor_id)
    end

    :ok
  end

  defp relation_field_from_attrs!(workspace_id, attrs) do
    table_id = Map.fetch!(attrs, "tableId")
    field_id = Map.fetch!(attrs, "fieldId")
    field = field!(workspace_id, table_id, field_id, true)
    if field.type != :relation, do: raise(ArgumentError, "field is not a relation")
    field
  end

  # Without a limit for the whole transaction, like `Backend.Events.transaction/1`.
  defp transact!(fun) do
    case Repo.transaction(fun, timeout: :infinity) do
      {:ok, result} -> result
      {:error, reason} when is_exception(reason) -> raise reason
      {:error, reason} -> raise RuntimeError, inspect(reason)
    end
  end

  defp convertible_type!(type) when type in [:text, :number, :boolean, :datetime], do: :ok

  defp convertible_type!(type),
    do: raise(ArgumentError, "field type #{type} cannot be converted yet")

  defp convert_value!(value, type, type), do: value

  defp convert_value!(value, :datetime, :text) when is_integer(value),
    do: value |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  defp convert_value!(value, _source, :text), do: stringify_converted_value(value)
  defp convert_value!(%Decimal{} = value, :number, :boolean), do: Decimal.compare(value, 0) != :eq
  defp convert_value!(true, :boolean, :number), do: Decimal.new(1)
  defp convert_value!(false, :boolean, :number), do: Decimal.new(0)

  defp convert_value!(value, :text, :number) do
    case CellValue.normalize(:number, String.trim(value)) do
      {:ok, decimal} -> decimal
      {:error, _message} -> raise ArgumentError, "cannot convert #{inspect(value)} to number"
    end
  end

  defp convert_value!(value, :text, :boolean) do
    case value |> String.trim() |> String.downcase() do
      truthy when truthy in ["true", "1", "yes"] -> true
      falsy when falsy in ["false", "0", "no"] -> false
      _ -> raise ArgumentError, "cannot convert #{inspect(value)} to boolean"
    end
  end

  defp convert_value!(value, :text, :datetime) do
    trimmed = String.trim(value)

    case DateTime.from_iso8601(trimmed) do
      {:ok, datetime, _offset} ->
        ms = DateTime.to_unix(datetime, :millisecond)

        case CellValue.normalize(:datetime, ms) do
          {:ok, normalized} -> normalized
          {:error, _} -> raise ArgumentError, "invalid datetime #{inspect(value)}"
        end

      _ ->
        case Date.from_iso8601(trimmed) do
          {:ok, date} ->
            date |> DateTime.new!(~T[00:00:00], "Etc/UTC") |> DateTime.to_unix(:millisecond)

          _ ->
            case Integer.parse(trimmed) do
              {ms, ""} ->
                case CellValue.normalize(:datetime, ms) do
                  {:ok, normalized} -> normalized
                  {:error, _} -> raise ArgumentError, "invalid datetime #{inspect(value)}"
                end

              _ ->
                raise ArgumentError, "invalid datetime #{inspect(value)}"
            end
        end
    end
  end

  defp convert_value!(value, source, target) do
    raise ArgumentError, "cannot convert #{inspect(value)} from #{source} to #{target}"
  end

  defp stringify_converted_value(%Decimal{} = value), do: Decimal.to_string(value)
  defp stringify_converted_value(value), do: to_string(value)

  defp parse_field_type(type) when is_binary(type), do: String.to_existing_atom(type)
  defp parse_field_type(type) when is_atom(type), do: type

  defp atomize_allowed(attrs, allowed) do
    attrs
    |> Map.take(allowed)
    |> Map.new(fn {key, value} -> {String.to_existing_atom(key), value} end)
  end

  defp validate_option_field!(%Field{type: type}) when type in [:select, :multi_select, :status],
    do: :ok

  defp validate_option_field!(_field), do: raise(ArgumentError, "field does not support options")

  defp option_for_field!(workspace_id, table_id, field_id, option_id) do
    Repo.get_by!(FieldOption,
      id: option_id,
      workspace_id: workspace_id,
      table_id: table_id,
      field_id: field_id,
      alive: true
    )
  end

  defp option_group(:status, nil), do: "to_do"
  defp option_group(:status, group), do: group
  defp option_group(_type, nil), do: nil

  defp option_group(_type, _group),
    do: raise(ArgumentError, "option group is only valid for status fields")

  defp normalize_option_group(changes, :status) do
    if Map.has_key?(changes, :group) and is_nil(changes.group),
      do: raise(ArgumentError, "status option group cannot be null")

    changes
  end

  defp normalize_option_group(changes, _type) do
    if Map.has_key?(changes, :group),
      do: raise(ArgumentError, "option group is only valid for status fields")

    changes
  end

  defp prepare_new_field_config(:status, config) when is_map(config) do
    default_option_id = Ecto.UUID.generate()
    {Map.put(config, "defaultOptionId", default_option_id), default_option_id}
  end

  defp prepare_new_field_config(_type, config), do: {config, nil}

  defp create_default_status_options!(field, actor_id, default_option_id) do
    [
      {default_option_id, "Not started", "gray", "to_do"},
      {Ecto.UUID.generate(), "In progress", "blue", "in_progress"},
      {Ecto.UUID.generate(), "Done", "green", "complete"}
    ]
    |> Enum.with_index(1)
    |> Enum.each(fn {{id, name, color, group}, index} ->
      FieldOption.changeset(%FieldOption{}, %{
        id: id,
        workspace_id: field.workspace_id,
        table_id: field.table_id,
        field_id: field.id,
        name: name,
        color: color,
        group: group,
        rank: normalized_rank(index),
        alive: true,
        created_by: actor_id,
        updated_by: actor_id
      })
      |> Repo.insert!()
    end)
  end

  defp validate_status_config!(_workspace_id, _table_id, _field_id, type, _config)
       when type != :status,
       do: :ok

  defp validate_status_config!(workspace_id, table_id, field_id, :status, config) do
    option_for_field!(workspace_id, table_id, field_id, Map.fetch!(config, "defaultOptionId"))
    :ok
  end

  defp validate_person_config!(_workspace_id, _table_id, _field_id, type, _config)
       when type not in [:person, :file],
       do: :ok

  defp validate_person_config!(workspace_id, table_id, field_id, type, config)
       when type in [:person, :file] do
    if config["cardinality"] == "one" and
         RowValues.any_multiple?(%Field{
           id: field_id,
           table_id: table_id,
           workspace_id: workspace_id
         }) do
      label = if type == :file, do: "files", else: "people"
      raise ArgumentError, "#{type} field already contains rows with multiple #{label}"
    end

    :ok
  end

  defp status_default_option!(workspace_id, table_id, field) do
    option =
      option_for_field!(
        workspace_id,
        table_id,
        field.id,
        Map.fetch!(field.config, "defaultOptionId")
      )

    if is_nil(option.group),
      do: raise(ArgumentError, "default status option must belong to a group")

    option
  end

  defp ensure_status_values_for_row!(workspace_id, actor_id, table_id, row_id) do
    Repo.all(
      from field in Field,
        where:
          field.workspace_id == ^workspace_id and field.table_id == ^table_id and
            field.type == :status and field.alive == true
    )
    |> Enum.each(fn field -> ensure_status_value!(field, actor_id, row_id) end)
  end

  defp ensure_status_values_for_field!(field, actor_id) do
    Repo.all(
      from row in live_rows_query(field.workspace_id, field.table_id),
        select: row.id
    )
    |> Enum.each(&ensure_status_value!(field, actor_id, &1))
  end

  defp ensure_status_value!(field, actor_id, row_id) do
    unless RowValues.present?(field, row_id) do
      default_option = status_default_option!(field.workspace_id, field.table_id, field)

      RowValues.put!(
        field.workspace_id,
        actor_id,
        field.table_id,
        row_id,
        field,
        default_option.id
      )
    end
  end

  defp ensure_required_field!(workspace_id, actor_id, table_id, type, name, config, rank) do
    case Repo.get_by(Field,
           workspace_id: workspace_id,
           table_id: table_id,
           type: type,
           alive: true
         ) do
      nil ->
        field =
          %Field{}
          |> Field.changeset(%{
            id: Ecto.UUID.generate(),
            workspace_id: workspace_id,
            table_id: table_id,
            name: name,
            type: type,
            config: config,
            rank: rank,
            alive: true,
            created_by: actor_id,
            updated_by: actor_id
          })
          |> Repo.insert!()

        {field, true}

      field ->
        {field, false}
    end
  end

  defp system_field_type?(type),
    do: type in [:created_time, :created_by, :last_edited_time, :unique_id]
end
