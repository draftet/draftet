defmodule Backend.Tables.RowValues do
  @moduledoc """
  Cell values of table rows, relations (the linked rows' ids, in order) among them, except rollups
  and system fields: the `cell_values`
  of the row's record (`table_rows`), mapping field ids to values in the API's wire format
  (numbers as JSON numbers), and its `cell_edits`, mapping them to the cell's last edit
  (`%{"at" => iso8601, "by" => user_id}`). An empty cell has no key. A write to a row's cells
  also sets its last edit and version. Sorts and filters read the cells
  (`Backend.Tables.RowQuery`); indexes (`Backend.Tables.RowIndexes`) follow the rows through a
  trigger on `table_rows`.

  Values come in and go out in `Backend.Tables.CellValue`'s normalized form (`normalize/3`):
  strings, `Decimal`s, booleans, date maps, option and user ids.
  """

  alias Backend.Repo
  alias Backend.Tables.{CellValue, Field, RowIndexes}

  @stored_types [
    :text,
    :number,
    :boolean,
    :datetime,
    :select,
    :status,
    :multi_select,
    :person,
    :file,
    :relation
  ]

  @doc "Whether a field type's values are stored here."
  def stored_type?(type), do: type in @stored_types

  ## Writes

  @doc "Sets one cell to a normalized value; `nil` or `[]` empties it."
  def put!(_workspace_id, actor_id, table_id, row_id, %Field{} = field, value)
      when value in [nil, []] do
    clear!(actor_id, table_id, row_id, field)
  end

  def put!(_workspace_id, actor_id, table_id, row_id, %Field{} = field, value) do
    lock_table!(table_id)

    query!(
      """
      UPDATE table_rows
      SET cell_values = cell_values || jsonb_build_object($3::text, $4::text::jsonb),
          cell_edits = cell_edits || jsonb_build_object($3::text, $5::text::jsonb),
          updated_at = now() AT TIME ZONE 'UTC', updated_by = $6, version = version + 1
      WHERE id = $1 AND table_id = $2
      """,
      [
        uuid(row_id),
        uuid(table_id),
        field.id,
        encode(field.type, value),
        edit_json(actor_id),
        actor(actor_id)
      ]
    )

    :ok
  end

  @doc """
  Sets the cells of many rows of a table at once, as `put!/6` sets each: `rows` are
  `{row_id, %{%Field{} => normalized value}}`, `nil` or `[]` emptying the cell. One statement
  however many rows.
  """
  def put_rows!(_workspace_id, _actor_id, _table_id, []), do: :ok

  def put_rows!(_workspace_id, actor_id, table_id, rows) do
    lock_table!(table_id)
    edit = edit_json(actor_id)

    # Objects written as JSON text, so numbers keep every digit (`encode/2`).
    object = fn pairs ->
      IO.iodata_to_binary([
        "{",
        Enum.map_intersperse(pairs, ",", fn {key, json} -> [Jason.encode!(key), ":", json] end),
        "}"
      ])
    end

    records =
      for {row_id, cells} <- rows do
        {set, cleared} = Enum.split_with(cells, fn {_field, value} -> value not in [nil, []] end)

        {uuid(row_id), object.(Enum.map(set, fn {f, value} -> {f.id, encode(f.type, value)} end)),
         object.(Enum.map(set, fn {field, _} -> {field.id, edit} end)),
         Jason.encode!(Enum.map(cleared, fn {field, _} -> field.id end))}
      end

    query!(
      """
      UPDATE table_rows AS row
      SET cell_values = (row.cell_values - ARRAY(SELECT jsonb_array_elements_text(input.cleared::jsonb))) || input.set_values::jsonb,
          cell_edits = (row.cell_edits - ARRAY(SELECT jsonb_array_elements_text(input.cleared::jsonb))) || input.set_edits::jsonb,
          updated_at = now() AT TIME ZONE 'UTC', updated_by = $2, version = row.version + 1
      FROM unnest($3::uuid[], $4::text[], $5::text[], $6::text[])
        AS input(row_id, set_values, set_edits, cleared)
      WHERE row.id = input.row_id AND row.table_id = $1
      """,
      [
        uuid(table_id),
        actor(actor_id),
        Enum.map(records, &elem(&1, 0)),
        Enum.map(records, &elem(&1, 1)),
        Enum.map(records, &elem(&1, 2)),
        Enum.map(records, &elem(&1, 3))
      ]
    )

    :ok
  end

  defp clear!(actor_id, table_id, row_id, field) do
    lock_table!(table_id)

    query!(
      """
      UPDATE table_rows
      SET cell_values = cell_values - $3::text, cell_edits = cell_edits - $3::text,
          updated_at = now() AT TIME ZONE 'UTC', updated_by = coalesce($4, updated_by),
          version = version + 1
      WHERE id = $1 AND table_id = $2 AND cell_values ? $3::text
      """,
      [uuid(row_id), uuid(table_id), field.id, actor(actor_id)]
    )

    :ok
  end

  @doc "Removes every value of a row, e.g. before it moves to another table."
  def clear_row!(table_id, row_id) do
    lock_table!(table_id)

    query!(
      """
      UPDATE table_rows
      SET cell_values = '{}', cell_edits = '{}', positions = '{}', version = version + 1
      WHERE id = $1 AND table_id = $2
      """,
      [uuid(row_id), uuid(table_id)]
    )

    :ok
  end

  @doc "Removes every value of the given fields of a table."
  def delete_fields!(table_id, field_ids) do
    lock_table!(table_id)
    RowIndexes.drop_with_fields!(table_id, field_ids)

    query!(
      """
      UPDATE table_rows
      SET cell_values = cell_values - $2::text[], cell_edits = cell_edits - $2::text[],
          version = version + 1
      WHERE table_id = $1 AND cell_values ?| $2::text[]
      """,
      [uuid(table_id), field_ids]
    )

    :ok
  end

  @doc "Copies every value of a row to another row of the same table, as edited by `actor_id`."
  def copy_row!(actor_id, table_id, source_row_id, target_row_id) do
    lock_table!(table_id)

    query!(
      """
      UPDATE table_rows AS target
      SET cell_values = source.cell_values,
          cell_edits = COALESCE((SELECT jsonb_object_agg(key, $4::text::jsonb) FROM jsonb_object_keys(source.cell_values) AS key), '{}'),
          version = target.version + 1
      FROM table_rows AS source
      WHERE target.id = $1 AND target.table_id = $3 AND source.id = $2 AND source.table_id = $3
      """,
      [uuid(target_row_id), uuid(source_row_id), uuid(table_id), edit_json(actor_id)]
    )

    :ok
  end

  @doc "Sets every cell of a select or status field holding `from` to `to`."
  def replace_option!(actor_id, %Field{} = field, from, to) do
    lock_table!(field.table_id)

    query!(
      """
      UPDATE table_rows
      SET cell_values = jsonb_set(cell_values, ARRAY[$2::text], to_jsonb($4::text)),
          cell_edits = jsonb_set(cell_edits, ARRAY[$2::text], $5::text::jsonb),
          version = version + 1
      WHERE table_id = $1 AND cell_values @> $3::text::jsonb
      """,
      [
        uuid(field.table_id),
        field.id,
        Jason.encode!(%{field.id => from}),
        to,
        edit_json(actor_id)
      ]
    )

    :ok
  end

  @doc "Removes an option from every cell of a select or multi-select field."
  def remove_option!(%Field{type: :multi_select} = field, option_id) do
    lock_table!(field.table_id)

    query!(
      """
      UPDATE table_rows
      SET cell_values = CASE
            WHEN jsonb_array_length(cell_values -> $2::text) = 1 THEN cell_values - $2::text
            ELSE jsonb_set(cell_values, ARRAY[$2::text], (cell_values -> $2::text) - $3::text)
          END,
          cell_edits = CASE
            WHEN jsonb_array_length(cell_values -> $2::text) = 1 THEN cell_edits - $2::text
            ELSE cell_edits
          END,
          version = version + 1
      WHERE table_id = $1 AND cell_values @> $4::text::jsonb
      """,
      [uuid(field.table_id), field.id, option_id, Jason.encode!(%{field.id => [option_id]})]
    )

    :ok
  end

  def remove_option!(%Field{} = field, option_id) do
    lock_table!(field.table_id)

    query!(
      """
      UPDATE table_rows
      SET cell_values = cell_values - $2::text, cell_edits = cell_edits - $2::text,
          version = version + 1
      WHERE table_id = $1 AND cell_values @> $3::text::jsonb
      """,
      [uuid(field.table_id), field.id, Jason.encode!(%{field.id => option_id})]
    )

    :ok
  end

  @doc """
  Rewrites every value of a field for its new type, `convert` mapping each normalized value
  of `field.type` to one of `target_type`. Rows are processed in chunks.
  """
  def convert_field!(actor_id, %Field{} = field, target_type, convert, chunk_size \\ 5_000) do
    lock_table!(field.table_id)
    RowIndexes.drop_with_fields!(field.table_id, [field.id])

    %{rows: rows} =
      query!(
        "SELECT id, (cell_values -> $2::text)::text FROM table_rows WHERE table_id = $1 AND cell_values ? $2::text",
        [uuid(field.table_id), field.id]
      )

    rows
    |> Enum.chunk_every(chunk_size)
    |> Enum.each(fn chunk ->
      converted =
        Enum.map(chunk, fn [row_id, json] ->
          {row_id, json |> decode_json() |> decode(field.type) |> convert.()}
        end)

      query!(
        """
        UPDATE table_rows AS row
        SET cell_values = jsonb_set(row.cell_values, ARRAY[$2::text], converted.value::jsonb),
            cell_edits = jsonb_set(row.cell_edits, ARRAY[$2::text], $3::text::jsonb),
            version = row.version + 1
        FROM unnest($4::uuid[], $5::text[]) AS converted(row_id, value)
        WHERE row.id = converted.row_id AND row.table_id = $1
        """,
        [
          uuid(field.table_id),
          field.id,
          edit_json(actor_id),
          Enum.map(converted, &elem(&1, 0)),
          Enum.map(converted, fn {_row, value} -> encode(target_type, value) end)
        ]
      )
    end)

    :ok
  end

  ## Reads

  @doc """
  The non-empty cells of `fields` in `row_ids`, as maps with `:row_id`, `:field_id`,
  `:value` (wire format), `:updated_at` and `:updated_by`.
  """
  def cells(table_id, row_ids, fields) do
    stored = for field <- fields, stored_type?(field.type), into: %{}, do: {field.id, field}

    if row_ids == [] or stored == %{} do
      []
    else
      %{rows: rows} =
        query!(
          """
          SELECT id, cell_values::text, cell_edits::text FROM table_rows
          WHERE table_id = $1 AND id = ANY($2)
          """,
          [uuid(table_id), Enum.map(row_ids, &uuid/1)]
        )

      Enum.flat_map(rows, fn [row_id, values, edits] ->
        cells_of(row_id, values, edits, stored)
      end)
    end
  end

  @doc """
  The non-empty cells of a row read already: `values` and `edits` its `cell_values` and
  `cell_edits` (JSON text), `stored` its fields by id. As `cells/3` returns them.
  """
  def cells_of(row_id, values, edits, stored) do
    edits = if is_binary(edits), do: Jason.decode!(edits), else: edits
    values = if is_binary(values), do: decode_json(values), else: values

    for {field_id, value} <- values, Map.has_key?(stored, field_id) do
      field = Map.fetch!(stored, field_id)
      edit = Map.get(edits, field_id, %{})

      %{
        row_id: if(byte_size(row_id) == 16, do: Ecto.UUID.load!(row_id), else: row_id),
        field_id: field_id,
        type: field.type,
        value: CellValue.to_wire(field.type, decode(value, field.type)),
        updated_at: parse_time(edit["at"]),
        updated_by: edit["by"]
      }
    end
  end

  @doc "`%{row_id => normalized value}` of one field in `row_ids`; empty cells are missing."
  def values_by_row(%Field{} = field, row_ids) do
    %{rows: rows} =
      query!(
        """
        SELECT id, (cell_values -> $2::text)::text FROM table_rows
        WHERE table_id = $1 AND id = ANY($3) AND cell_values ? $2::text
        """,
        [uuid(field.table_id), field.id, Enum.map(row_ids, &uuid/1)]
      )

    Map.new(rows, fn [row_id, json] ->
      {Ecto.UUID.load!(row_id), json |> decode_json() |> decode(field.type)}
    end)
  end

  @doc "Whether a row has a value for a field."
  def present?(%Field{} = field, row_id) do
    %{rows: rows} =
      query!(
        "SELECT 1 FROM table_rows WHERE id = $1 AND table_id = $2 AND cell_values ? $3::text",
        [uuid(row_id), uuid(field.table_id), field.id]
      )

    rows != []
  end

  @doc "Whether any row of a person or multi-select field holds more than one id."
  def any_multiple?(%Field{} = field) do
    %{rows: rows} =
      query!(
        """
        SELECT 1 FROM table_rows
        WHERE table_id = $1 AND jsonb_array_length(cell_values -> $2::text) > 1 LIMIT 1
        """,
        [uuid(field.table_id), field.id]
      )

    rows != []
  end

  @doc "The distinct user ids held by the given person fields in `row_ids`."
  def person_ids(table_id, row_ids, field_ids) do
    %{rows: rows} =
      query!(
        """
        SELECT DISTINCT person.id
        FROM table_rows AS row,
          unnest($3::text[]) AS field(id),
          jsonb_array_elements_text(row.cell_values -> field.id) AS person(id)
        WHERE row.table_id = $1 AND row.id = ANY($2)
          AND jsonb_typeof(row.cell_values -> field.id) = 'array'
        """,
        [uuid(table_id), Enum.map(row_ids, &uuid/1), field_ids]
      )

    Enum.map(rows, &hd/1)
  end

  ## Encoding

  @doc "A normalized value as JSON text in the stored (wire) format."
  def encode(:number, %Decimal{} = value), do: Decimal.to_string(value, :normal)
  def encode(_type, value), do: Jason.encode!(value)

  @doc "A stored (decoded JSON) value in normalized form."
  def decode(value, :number) when is_integer(value), do: Decimal.new(value)
  def decode(%Decimal{} = value, :number), do: value
  def decode(value, :datetime) when is_integer(value), do: value
  def decode(%Decimal{} = value, :datetime), do: Decimal.to_integer(value)
  def decode(value, _type), do: value

  @doc "Stored values as JSON text, decoded: numbers keep their precision as `Decimal`s."
  def decode_json(text), do: Jason.decode!(text, floats: :decimals)

  defp edit_json(actor_id) do
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)
    Jason.encode!(%{"at" => DateTime.to_iso8601(now), "by" => actor_id})
  end

  defp parse_time(nil), do: nil

  defp parse_time(value) do
    {:ok, time, _offset} = DateTime.from_iso8601(value)
    time
  end

  # Every write locks its table's block `FOR KEY SHARE` before it touches any row, so it waits
  # for field changes and index creation (`FOR UPDATE`) without holding a row they need; the
  # trigger on `table_rows` takes the same lock again.
  defp lock_table!(table_id) do
    # Held already until the commit (`Backend.Tables.tracking_writes/1`).
    unless Backend.Tables.table_locked?(table_id),
      do: query!("SELECT 1 FROM blocks WHERE id = $1 FOR KEY SHARE", [uuid(table_id)])

    :ok
  end

  defp uuid(value), do: Ecto.UUID.dump!(value)

  defp actor(nil), do: nil
  defp actor(id), do: uuid(id)

  defp query!(sql, params), do: Ecto.Adapters.SQL.query!(Repo, sql, params)
end
