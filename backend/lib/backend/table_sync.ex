defmodule Backend.TableSync do
  @moduledoc """
  Keeping a copy of a table on a device (`BackendWeb.TableSyncController`).

  The device loads the table in parts, by row id (`load/4`). The first part comes with the
  schema and a cursor into the table change log (`Backend.Tables.Changes`), taken before
  any row is read, so the changes after it cover what later parts missed. From then on the
  device asks for the changes since its cursor (`changes/3`): the log names whole rows, rows
  whose block changed, rows whose values of one field changed, or the schema, and the device
  gets the current state of just that. Rows come as compact tuples whose values are keyed by
  field number, read in one query, so a table of a million rows loads in reasonable parts. Rollups
  come only where they are stored (`Backend.Tables.Rollups`); the others are computed from the
  related table, on the device when it keeps that too.

  A cursor older than the log keeps its entries, or changes too large to send at once, load the
  table again (`reload`). Users who can view the table keep all rows they are permitted to read
  (excluding per-row restricted pages they cannot access). Rows the user can't see aren't sent,
  nor their ids.
  """

  import Ecto.Query

  alias Backend.{Authz, Repo, Tables}
  alias Backend.Blocks.Block
  alias Backend.Tables.Changes

  @default_limit 5_000
  @max_limit 10_000
  # A part stops at about this many bytes of row data.
  @part_bytes 1_000_000
  # More changed rows than this load the table again.
  @reload_rows 10_000

  @doc """
  A part of the table after row `after_id` (`nil`: the first), up to `limit` rows. Rows are
  tuples, `[id, rank, title, createdAt, createdBy, updatedAt, updatedBy, uniqueNumber, cells]`,
  with `cells` the row's values keyed by field number (`Backend.Tables.Field`); system fields
  and the title are the row's columns.
  """
  def load(user, table_id, after_id, limit \\ @default_limit) do
    with {:ok, table, scope} <- table(user, table_id),
         {:ok, after_id} <- optional_uuid(after_id) do
      limit = limit |> min(@max_limit) |> max(1)
      {fields, serialized} = Tables.sync_fields(table.workspace_id, table.id)

      first =
        if after_id,
          do: %{},
          else: Map.merge(first_part(scope), settings(user, table, scope, fields))

      read = read_rows(table, scope, numbers(fields), {:after, after_id, limit})
      {part, rest} = within_bytes(read)
      rows = table |> visible(part, user) |> without_hidden_targets(table, fields, user)

      {:ok,
       Map.merge(first, %{
         tableId: table.id,
         fields: if(after_id, do: nil, else: serialized),
         rows: Enum.map(rows, &tuple/1),
         # The rows' places in views ordered by hand: `[view id, row id, rank]`.
         positions:
           for(
             {view_id, row_id, rank} <- positions(table, Enum.map(rows, & &1.id)),
             do: [view_id, row_id, rank]
           ),
         people: people(table, rows, fields),
         hasMore: rest != [] or length(read) == limit,
         after: part |> List.last() |> then(&(&1 && &1.id))
       })}
    end
  end

  @doc "The table's changes since `cursor`, with the cursor to continue from."
  def changes(user, table_id, cursor) do
    with {:ok, table, scope} <- table(user, table_id),
         {:ok, position, key} <- decode_cursor(cursor) do
      if position == :expired or key != scope.key,
        do: {:ok, %{tableId: table.id, reload: true}},
        else: {:ok, changes_since(user, table, scope, position)}
    end
  end

  defp changes_since(user, table, scope, position) do
    {next, _xmin, changes} = Changes.since(table.id, position)
    load_ids = fn ids -> Enum.map(ids, &Ecto.UUID.load!/1) end
    whole = Enum.uniq(load_ids.(changes.rows ++ changes.meta))

    cells =
      Map.new(changes.cells, fn {field, ids} -> {Ecto.UUID.load!(field), load_ids.(ids)} end)

    changed = Enum.uniq(whole ++ Enum.flat_map(cells, &elem(&1, 1)))

    moved = changes.positions |> Map.values() |> Enum.map(&length/1) |> Enum.sum()

    if length(changed) + moved > @reload_rows do
      %{tableId: table.id, reload: true}
    else
      {fields, serialized} = Tables.sync_fields(table.workspace_id, table.id)
      numbers = numbers(fields)

      rows =
        table
        |> visible(read_rows(table, scope, numbers, {:ids, whole}), user)
        |> without_hidden_targets(table, fields, user)

      field_cells =
        for field <- fields,
            ids = Map.get(cells, field.id, []),
            n = numbers[field.id],
            ids != [] and n != nil,
            field_rows =
              table
              |> visible(read_rows(table, scope, %{field.id => n}, {:ids, ids}), user)
              |> without_hidden_targets(table, [field], user),
            field_rows != [] do
          {n, field_rows}
        end

      seen_ids = MapSet.new(rows ++ Enum.flat_map(field_cells, &elem(&1, 1)), & &1.id)

      settings(user, table, scope, fields)
      |> Map.merge(%{
        tableId: table.id,
        cursor: encode_cursor(next, scope),
        fields: if(changes.schema?, do: serialized),
        # Whole rows, as in `load/4`.
        rows: Enum.map(rows, &tuple/1),
        # Rows whose values of one field changed: `[row id, value]`, `nil` when it's empty now.
        cells:
          Enum.map(field_cells, fn {n, field_rows} ->
            %{
              n: n,
              rows:
                Enum.map(field_rows, fn row ->
                  [row.id, row.cells |> Jason.decode!() |> Map.get(Integer.to_string(n))]
                end)
            }
          end),
        # Rows whose place in a view's manual order changed: `[row id, rank]`, `nil` when they
        # follow the table's order there again.
        positions: changed_positions(user, table, scope, changes.positions),
        people: people(table, rows ++ Enum.flat_map(field_cells, &elem(&1, 1)), fields),
        removed: seen(user, Enum.reject(changed, &MapSet.member?(seen_ids, &1))),
        reload: false
      })
    end
  end

  # What views of the table need besides its fields and rows
  # (`Backend.Tables.serialize_table_metadata_for_user/3`): for users who read it through views,
  # the filters of those views, by view, which whatever else filters a view keeps to; and the
  # table's task source. Their changes aren't logged, so they come with every answer.
  defp settings(_user, table, _scope, fields) do
    %{
      viewFilters: %{},
      taskSource: Backend.Tasks.serialize_source_for_table(table.workspace_id, table, fields)
    }
  end

  defp positions(_table, []), do: []

  defp positions(table, row_ids) do
    for {row_id, positions} <-
          Repo.all(
            from row in Backend.Tables.Row,
              where:
                row.workspace_id == ^table.workspace_id and row.table_id == ^table.id and
                  row.id in ^row_ids and row.positions != ^%{},
              select: {row.id, row.positions}
          ),
        {view_id, rank} <- positions,
        do: {view_id, row_id, rank}
  end

  defp changed_positions(user, table, scope, by_view) do
    ids = by_view |> Map.values() |> List.flatten() |> Enum.uniq() |> Enum.map(&Ecto.UUID.load!/1)

    visible =
      table
      |> read_rows(scope, %{}, {:ids, ids})
      |> then(&visible(table, &1, user))
      |> MapSet.new(& &1.id)

    current =
      table
      |> positions(MapSet.to_list(visible))
      |> Map.new(fn {view_id, row_id, rank} -> {{view_id, row_id}, rank} end)

    for {view, row_ids} <- by_view,
        view_id = Ecto.UUID.load!(view),
        rows =
          for(
            row_id <- Enum.map(row_ids, &Ecto.UUID.load!/1),
            MapSet.member?(visible, row_id),
            do: [row_id, Map.get(current, {view_id, row_id})]
          ),
        rows != [] do
      %{view: view_id, rows: rows}
    end
  end

  # `%{field_id => number}` of the fields whose values are cells: the title and system fields
  # are row columns.
  defp numbers(fields) do
    for field <- fields,
        field.type not in [:title, :created_time, :created_by, :last_edited_time, :unique_id],
        into: %{},
        do: {field.id, field.number}
  end

  # The table's live rows, either after a row id (`{:after, id, limit}`) or by id, in id order,
  # each with its cells as JSON keyed by field number: stored values (numbers as strings, so
  # they keep their precision) and relations.
  # Only the rows in the user's `scope`: those matching their views' filters, and those
  # restricted on their own, which `visible/3` checks.
  defp read_rows(_table, _scope, _numbers, {:ids, []}), do: []

  defp read_rows(table, scope, numbers, which) do
    {condition, params, limit} =
      case which do
        {:after, nil, limit} -> {"TRUE", [], limit}
        {:after, id, limit} -> {"row.id > $4", [Ecto.UUID.dump!(id)], limit}
        {:ids, ids} -> {"row.id = ANY($4)", [Enum.map(ids, &Ecto.UUID.dump!/1)], length(ids)}
      end

    {condition, params} = in_scope(table, scope, condition, params, 3)

    Repo.query!(
      """
      SELECT row.id, row.rank, row.title, row.created_at, row.created_by, row.updated_at,
             row.updated_by, row.restricted, row.number,
             (COALESCE((
                SELECT jsonb_object_agg($3::jsonb ->> c.key,
                         CASE WHEN jsonb_typeof(c.value) = 'number' THEN to_jsonb(c.value #>> '{}')
                         ELSE c.value END)
                FROM jsonb_each(row.cell_values) AS c WHERE $3::jsonb ? c.key
              ), '{}'::jsonb))::text
      FROM table_rows AS row
      WHERE row.workspace_id = $1 AND row.table_id = $2 AND row.alive AND #{condition}
      ORDER BY row.id
      LIMIT #{limit}
      """,
      [
        Ecto.UUID.dump!(table.workspace_id),
        Ecto.UUID.dump!(table.id),
        Map.new(numbers, fn {id, n} -> {id, Integer.to_string(n)} end)
        | params
      ],
      timeout: :infinity
    ).rows
    |> Enum.map(fn [
                     id,
                     rank,
                     title,
                     created_at,
                     created_by,
                     updated_at,
                     updated_by,
                     restricted,
                     unique,
                     cells
                   ] ->
      %{
        id: Ecto.UUID.load!(id),
        rank: rank,
        title: title,
        created_at: created_at,
        created_by: created_by && Ecto.UUID.load!(created_by),
        updated_at: updated_at,
        updated_by: updated_by && Ecto.UUID.load!(updated_by),
        restricted?: restricted,
        unique: unique,
        cells: cells
      }
    end)
  end

  # The rows up to about `@part_bytes`, and those after.
  defp within_bytes(rows) do
    {part, _bytes} =
      Enum.reduce_while(rows, {[], 0}, fn row, {part, bytes} ->
        bytes = bytes + byte_size(row.cells) + byte_size(row.title || "") + 160

        if part != [] and bytes > @part_bytes,
          do: {:halt, {part, bytes}},
          else: {:cont, {[row | part], bytes}}
      end)

    part = Enum.reverse(part)
    {part, Enum.drop(rows, length(part))}
  end

  # Rows inherit who can see them from the table or match the user's views
  # (`read_rows/4`); only those restricted on their own need checking.
  defp visible(table, rows, user) do
    restricted = for row <- rows, row.restricted?, do: row.id

    hidden =
      if restricted == [] do
        MapSet.new()
      else
        blocks =
          Repo.all(
            from b in Block, where: b.workspace_id == ^table.workspace_id and b.id in ^restricted
          )

        viewable = blocks |> Authz.filter_viewable_blocks(user) |> MapSet.new(& &1.id)
        MapSet.new(Enum.reject(restricted, &MapSet.member?(viewable, &1)))
      end

    Enum.reject(rows, &MapSet.member?(hidden, &1.id))
  end

  # Relations show only the rows the user can see (`Backend.Tables.visible_row_ids/3`).
  defp without_hidden_targets(rows, table, fields, user) do
    relations = for field <- fields, field.type == :relation, do: Integer.to_string(field.number)

    if relations == [] or rows == [] do
      rows
    else
      decoded = Enum.map(rows, &{&1, Jason.decode!(&1.cells)})

      targets =
        for {_row, cells} <- decoded,
            key <- relations,
            ids = cells[key],
            is_list(ids),
            id <- ids,
            do: id

      visible = Tables.visible_row_ids(table.workspace_id, targets, user)

      Enum.map(decoded, fn {row, cells} ->
        if Enum.any?(
             relations,
             &(is_list(cells[&1]) and
                 not Enum.all?(cells[&1], fn id -> MapSet.member?(visible, id) end))
           ) do
          cells =
            Enum.reduce(relations, cells, fn key, cells ->
              case cells[key] do
                ids when is_list(ids) ->
                  case Enum.filter(ids, &MapSet.member?(visible, &1)) do
                    [] -> Map.delete(cells, key)
                    ids -> Map.put(cells, key, ids)
                  end

                _ ->
                  cells
              end
            end)

          %{row | cells: Jason.encode!(cells)}
        else
          row
        end
      end)
    end
  end

  defp tuple(row) do
    [
      row.id,
      row.rank,
      row.title,
      iso8601(row.created_at),
      row.created_by,
      iso8601(row.updated_at),
      row.updated_by,
      row.unique,
      Jason.Fragment.new(row.cells)
    ]
  end

  defp iso8601(nil), do: nil
  defp iso8601(%DateTime{} = time), do: DateTime.to_iso8601(time)
  defp iso8601(%NaiveDateTime{} = time), do: NaiveDateTime.to_iso8601(time) <> "Z"

  # Who the rows name: their creators and editors and the people in their person cells.
  defp people(_table, [], _fields), do: []

  defp people(table, rows, fields) do
    person_fields = for field <- fields, field.type == :person, do: field.id

    assigned =
      if person_fields == [] do
        []
      else
        Repo.query!(
          """
          SELECT DISTINCT p.id FROM table_rows v, unnest($2::text[]) AS f(id),
            jsonb_array_elements_text(CASE WHEN jsonb_typeof(v.cell_values -> f.id) = 'array'
                                      THEN v.cell_values -> f.id ELSE '[]'::jsonb END) AS p(id)
          WHERE v.table_id = $1 AND v.id = ANY($3)
          """,
          [
            Ecto.UUID.dump!(table.id),
            person_fields,
            Enum.map(rows, &Ecto.UUID.dump!(&1.id))
          ]
        ).rows
        |> Enum.flat_map(fn [id] ->
          case Ecto.UUID.cast(id) do
            {:ok, id} -> [id]
            :error -> []
          end
        end)
      end

    ids =
      rows
      |> Enum.flat_map(&[&1.created_by, &1.updated_by])
      |> Enum.concat(assigned)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    Repo.all(
      from u in Backend.Accounts.WorkspaceUser,
        where: u.workspace_id == ^table.workspace_id and u.id in ^ids,
        select: %{id: u.id, name: u.name, avatar: u.avatar}
    )
  end

  # Of the rows the user can't see (now, here), those they could have: rows they lost
  # (`Backend.PageSync.changing_access/3`), and deleted or moved rows they can still view.
  # Others they never saw, so they don't learn their ids.
  defp seen(_user, []), do: []

  defp seen(user, ids) do
    lost =
      Repo.all(
        from l in "page_access_losses",
          where:
            l.user_id == type(^user.id, Ecto.UUID) and
              l.page_id in type(^ids, {:array, Ecto.UUID}),
          distinct: true,
          select: type(l.page_id, Ecto.UUID)
      )

    viewable_blocks =
      Repo.all(from b in Block, where: b.workspace_id == ^user.workspace_id and b.id in ^ids)
      |> Authz.filter_viewable_blocks(user)
      |> Enum.map(& &1.id)

    pageless_rows =
      Repo.all(
        from row in Backend.Tables.Row,
          where:
            row.workspace_id == ^user.workspace_id and row.id in ^ids and row.restricted == false,
          select: {row.id, row.table_id}
      )

    viewable_tables =
      pageless_rows
      |> Enum.map(&elem(&1, 1))
      |> Enum.uniq()
      |> then(fn table_ids ->
        if table_ids == [] do
          MapSet.new()
        else
          Repo.all(
            from b in Block, where: b.workspace_id == ^user.workspace_id and b.id in ^table_ids
          )
          |> Authz.filter_viewable_blocks(user)
          |> MapSet.new(& &1.id)
        end
      end)

    viewable_pageless =
      for {row_id, table_id} <- pageless_rows,
          MapSet.member?(viewable_tables, table_id),
          do: row_id

    seen = MapSet.new(lost ++ viewable_blocks ++ viewable_pageless)
    Enum.filter(ids, &MapSet.member?(seen, &1))
  end

  defp first_part(scope) do
    %{rows: [[xmin]]} =
      Repo.query!("SELECT pg_snapshot_xmin(pg_current_snapshot())::text::bigint")

    %{cursor: encode_cursor({:xmin, xmin}, scope)}
  end

  defp in_scope(_table, _scope, condition, params, _offset), do: {condition, params}

  # The table if `user` can view it: whole-table sync (individually restricted rows are filtered
  # by `visible/3`). Embeds the user's `page_reset_sequence` in the scope key so any bulk access
  # reset (SCIM/OIDC group sync, role/space revocation fallback) forces kept tables to reload.
  defp table(user, table_id) do
    with {:ok, id} <- Ecto.UUID.cast(table_id || ""),
         %Block{type: :table, alive: true} = table <-
           Repo.get_by(Block, id: id, workspace_id: user.workspace_id),
         true <- Authz.can?(user, :view, table) do
      reset_seq = user_page_reset_sequence(user.id)
      {:ok, table, %{key: "all:#{reset_seq}"}}
    else
      _ -> {:error, :not_found}
    end
  end

  defp user_page_reset_sequence(user_id) do
    Repo.one(
      from u in "workspace_users",
        where: u.id == type(^user_id, Ecto.UUID),
        select: u.page_reset_sequence
    ) || 0
  end

  defp optional_uuid(nil), do: {:ok, nil}
  defp optional_uuid(""), do: {:ok, nil}

  defp optional_uuid(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, :invalid_cursor}
    end
  end

  # Cursors carry when they were made, as the log keeps its entries for
  # `:change_retention_hours`, and the scope of rows they follow.
  defp encode_cursor(position, scope) do
    made = System.os_time(:second)

    case position do
      {:xmin, xmin} ->
        "x.#{xmin}.#{made}.#{scope.key}"

      {:after, last_id, running, xmax} ->
        "a.#{last_id}.#{Enum.join(running, "-")}.#{xmax}.#{made}.#{scope.key}"
    end
  end

  defp decode_cursor(cursor) when is_binary(cursor) do
    {parts, [key]} = cursor |> String.split(".") |> Enum.split(-1)

    with {:ok, position, made} <- parse_cursor(parts) do
      retention = Changes.retention_hours() * 3600

      if System.os_time(:second) - made > retention,
        do: {:ok, :expired, key},
        else: {:ok, position, key}
    end
  end

  defp decode_cursor(_cursor), do: {:error, :invalid_cursor}

  defp parse_cursor(["x", xmin, made]) do
    with {xmin, ""} <- Integer.parse(xmin), {made, ""} <- Integer.parse(made) do
      {:ok, {:xmin, xmin}, made}
    else
      _ -> {:error, :invalid_cursor}
    end
  end

  defp parse_cursor(["a", last_id, running, xmax, made]) do
    with {last_id, ""} <- Integer.parse(last_id),
         {:ok, running} <- parse_running(running),
         {xmax, ""} <- Integer.parse(xmax),
         {made, ""} <- Integer.parse(made) do
      {:ok, {:after, last_id, running, xmax}, made}
    else
      _ -> {:error, :invalid_cursor}
    end
  end

  defp parse_cursor(_parts), do: {:error, :invalid_cursor}

  defp parse_running(""), do: {:ok, []}

  defp parse_running(running) do
    running
    |> String.split("-")
    |> Enum.reduce_while({:ok, []}, fn value, {:ok, acc} ->
      case Integer.parse(value) do
        {xid, ""} -> {:cont, {:ok, [xid | acc]}}
        _ -> {:halt, {:error, :invalid_cursor}}
      end
    end)
    |> then(fn
      {:ok, list} -> {:ok, Enum.reverse(list)}
      error -> error
    end)
  end
end
