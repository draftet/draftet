defmodule Backend.Tables.Integrity do
  alias Backend.Repo

  @checks [
    {:duplicate_children,
     """
     SELECT block.id AS id, NULL::uuid AS related_id
     FROM blocks AS block
     WHERE cardinality(block.children) !=
       (SELECT count(DISTINCT child_id) FROM unnest(block.children) AS child_id)
     """},
    {:invalid_table_parent,
     """
     SELECT table_block.id AS id, table_block.parent_id AS related_id
     FROM blocks AS table_block
     LEFT JOIN blocks AS parent_block ON parent_block.id = table_block.parent_id
     WHERE table_block.type = 'table' AND table_block.alive = true
       AND table_block.parent_id IS NOT NULL
       AND (parent_block.id IS NULL OR parent_block.type NOT IN ('page', 'app')
         OR parent_block.alive != true OR parent_block.workspace_id != table_block.workspace_id
         OR NOT table_block.id = ANY(parent_block.children))
     """},
    {:invalid_table_child,
     """
     SELECT table_block.id AS id, child_id AS related_id
     FROM blocks AS table_block
     CROSS JOIN LATERAL unnest(table_block.children) AS child_id
     LEFT JOIN blocks AS view_block ON view_block.id = child_id
     WHERE table_block.type = 'table' AND table_block.alive = true
       AND (view_block.id IS NULL OR view_block.type != 'table_view'
         OR view_block.alive != true OR view_block.workspace_id != table_block.workspace_id
         OR view_block.parent_id != table_block.id
         OR view_block.properties->>'tableBlockId' IS DISTINCT FROM table_block.id::text)
     """},
    {:row_page_mismatch,
     """
     SELECT row.table_id AS id, row.id AS related_id
     FROM table_rows AS row
     LEFT JOIN blocks AS table_block ON table_block.id = row.table_id
     LEFT JOIN blocks AS page ON page.id = row.id
     WHERE table_block.id IS NULL OR table_block.type != 'table'
       OR table_block.workspace_id != row.workspace_id
       OR (page.id IS NULL AND row.restricted)
       OR (page.id IS NOT NULL AND (
         coalesce((table_block.properties->>'pagesEnabled')::boolean, true) = false
         OR NOT page.table_row OR page.type != 'page'
         OR page.parent_id != row.table_id OR page.alive != row.alive
         OR page.workspace_id != row.workspace_id
       ))
     """},
    {:orphan_row_page,
     """
     SELECT page.parent_id AS id, page.id AS related_id
     FROM blocks AS page
     LEFT JOIN table_rows AS row ON row.id = page.id
     WHERE page.table_row AND row.id IS NULL
     """},
    {:invalid_view_row_position,
     """
     SELECT row.table_id AS id, row.id AS related_id
     FROM table_rows AS row
     CROSS JOIN LATERAL jsonb_object_keys(row.positions) AS view_id
     LEFT JOIN blocks AS view_block ON view_block.id::text = view_id
     WHERE view_block.id IS NULL OR view_block.type != 'table_view' OR view_block.alive != true
       OR view_block.workspace_id != row.workspace_id
       OR view_block.properties->>'tableBlockId' IS DISTINCT FROM row.table_id::text
     """},
    {:invalid_title_field_count,
     """
     SELECT table_block.id AS id, NULL::uuid AS related_id
     FROM blocks AS table_block
     WHERE table_block.type = 'table' AND table_block.alive = true
       AND (SELECT count(*) FROM table_fields AS field
         WHERE field.table_id = table_block.id AND field.workspace_id = table_block.workspace_id
           AND field.type = 'title' AND field.alive = true) != 1
     """},
    {:invalid_system_field_count,
     """
     SELECT table_block.id AS id, NULL::uuid AS related_id
     FROM blocks AS table_block
     WHERE table_block.type = 'table' AND table_block.alive = true
       AND EXISTS (
         SELECT 1
         FROM (VALUES
           ('created_time'::table_field_type),
           ('created_by'::table_field_type),
           ('last_edited_time'::table_field_type),
           ('unique_id'::table_field_type)
         ) AS required(type)
         WHERE (SELECT count(*) FROM table_fields AS field
           WHERE field.table_id = table_block.id
             AND field.workspace_id = table_block.workspace_id
             AND field.type = required.type AND field.alive = true) != 1
       )
     """},
    {:field_table_mismatch,
     """
     SELECT field.table_id AS id, field.id AS related_id
     FROM table_fields AS field
     LEFT JOIN blocks AS table_block ON table_block.id = field.table_id
     WHERE table_block.id IS NULL OR table_block.type != 'table'
       OR table_block.workspace_id != field.workspace_id
     """},
    {:field_option_mismatch,
     """
     SELECT option.table_id AS id, option.id AS related_id
     FROM table_field_options AS option
     LEFT JOIN table_fields AS field ON field.id = option.field_id
     WHERE field.id IS NULL OR field.table_id != option.table_id
       OR field.workspace_id != option.workspace_id
       OR field.type NOT IN ('select', 'multi_select', 'status')
       OR (field.type = 'status' AND option.\"group\" IS NULL)
       OR (field.type != 'status' AND option.\"group\" IS NOT NULL)
     """},
    {:cell_field_mismatch,
     """
     SELECT value.table_id AS id, value.id AS related_id
     FROM table_rows AS value
     CROSS JOIN LATERAL jsonb_object_keys(value.cell_values) AS key
     LEFT JOIN table_fields AS field ON field.id::text = key
     WHERE field.id IS NULL OR field.alive != true OR field.table_id != value.table_id
       OR field.workspace_id != value.workspace_id
       OR field.type NOT IN ('text', 'number', 'boolean', 'datetime', 'select', 'status',
         'multi_select', 'person', 'file', 'relation')
       OR jsonb_typeof(value.cell_values -> key) IS DISTINCT FROM CASE field.type
         WHEN 'text' THEN 'string' WHEN 'number' THEN 'number' WHEN 'boolean' THEN 'boolean'
         WHEN 'datetime' THEN 'number' WHEN 'select' THEN 'string' WHEN 'status' THEN 'string'
         ELSE 'array' END
     """},
    {:option_value_mismatch,
     """
     SELECT value.table_id AS id, value.id AS related_id
     FROM table_rows AS value
     JOIN table_fields AS field
       ON field.table_id = value.table_id AND field.type IN ('select', 'status', 'multi_select')
       AND value.cell_values ? field.id::text
     CROSS JOIN LATERAL jsonb_array_elements_text(
       CASE WHEN jsonb_typeof(value.cell_values -> field.id::text) = 'array'
         THEN value.cell_values -> field.id::text
         ELSE jsonb_build_array(value.cell_values -> field.id::text) END
     ) AS option_id
     LEFT JOIN table_field_options AS option ON option.id::text = option_id
     WHERE option.id IS NULL OR option.alive != true
       OR option.workspace_id != value.workspace_id OR option.table_id != value.table_id
       OR option.field_id != field.id
       OR (field.type = 'status' AND option.\"group\" IS NULL)
     """},
    {:status_default_option_mismatch,
     """
     SELECT field.table_id AS id, field.id AS related_id
     FROM table_fields AS field
     LEFT JOIN table_field_options AS option
       ON option.id::text = field.config->>'defaultOptionId'
     WHERE field.type = 'status' AND field.alive = true
       AND (option.id IS NULL OR option.alive != true OR option."group" IS NULL
         OR option.workspace_id != field.workspace_id OR option.table_id != field.table_id
         OR option.field_id != field.id)
     """},
    {:missing_status_value,
     """
     SELECT field.table_id AS id, row.id AS related_id
     FROM table_fields AS field
     JOIN blocks AS table_block
       ON table_block.id = field.table_id AND table_block.workspace_id = field.workspace_id
     JOIN table_rows AS row
       ON row.table_id = field.table_id AND row.workspace_id = field.workspace_id
     WHERE field.type = 'status' AND field.alive = true
       AND table_block.type = 'table' AND table_block.alive = true
       AND row.alive = true
       AND NOT row.cell_values ? field.id::text
     """},
    {:invalid_row_number,
     """
     SELECT row.table_id AS id, NULL::uuid AS related_id
     FROM table_rows AS row
     LEFT JOIN table_row_counts AS counts ON counts.table_id = row.table_id
     GROUP BY row.table_id, counts.next_number
     HAVING counts.next_number IS NULL OR counts.next_number <= max(row.number)
     """},
    # Relations are cells of the source row: a list of the target table's live rows.
    {:relation_ownership_mismatch,
     """
     SELECT row.table_id AS id, row.id AS related_id
     FROM table_rows AS row
     JOIN table_fields AS field
       ON field.table_id = row.table_id AND field.type = 'relation' AND field.alive = true
       AND row.cell_values ? field.id::text
     CROSS JOIN LATERAL jsonb_array_elements_text(row.cell_values -> field.id::text) AS target_id
     LEFT JOIN table_rows AS target ON target.id::text = target_id
     WHERE target.id IS NULL
       OR target.table_id::text IS DISTINCT FROM field.config->>'targetTableId'
       OR target.workspace_id != row.workspace_id
     """},
    {:relation_pair_config_mismatch,
     """
     SELECT source_field.table_id AS id, source_field.id AS related_id
     FROM table_fields AS source_field
     LEFT JOIN table_fields AS inverse_field
       ON inverse_field.id = (source_field.config->>'twoWayFieldId')::uuid
     WHERE source_field.type = 'relation' AND source_field.alive = true
       AND source_field.config ? 'twoWayFieldId'
       AND (
         inverse_field.id IS NULL OR inverse_field.type != 'relation' OR inverse_field.alive != true
         OR inverse_field.workspace_id != source_field.workspace_id
         OR inverse_field.table_id != (source_field.config->>'targetTableId')::uuid
         OR inverse_field.config->>'targetTableId' IS DISTINCT FROM source_field.table_id::text
         OR inverse_field.config->>'twoWayFieldId' IS DISTINCT FROM source_field.id::text
       )
     """},
    {:relation_inverse_edge_missing,
     """
     SELECT row.table_id AS id, row.id AS related_id
     FROM table_rows AS row
     JOIN table_fields AS source_field
       ON source_field.table_id = row.table_id AND source_field.type = 'relation'
       AND source_field.alive = true AND row.cell_values ? source_field.id::text
     JOIN table_fields AS inverse_field
       ON inverse_field.id = (source_field.config->>'twoWayFieldId')::uuid
     CROSS JOIN LATERAL jsonb_array_elements_text(row.cell_values -> source_field.id::text) AS target_id
     LEFT JOIN table_rows AS target ON target.id::text = target_id
     WHERE inverse_field.type = 'relation' AND inverse_field.alive = true
       AND inverse_field.config->>'twoWayFieldId' = source_field.id::text
       AND row.alive AND target.alive
       AND NOT COALESCE(target.cell_values -> inverse_field.id::text ? row.id::text, FALSE)
     """},
    {:relation_cardinality_mismatch,
     """
     SELECT row.table_id AS id, row.id AS related_id
     FROM table_rows AS row
     JOIN table_fields AS field
       ON field.table_id = row.table_id AND field.type = 'relation' AND field.alive = true
     WHERE field.config->>'cardinality' = 'one'
       AND jsonb_array_length(COALESCE(row.cell_values -> field.id::text, '[]')) > 1
     """}
  ]

  def audit(workspace_id \\ nil) do
    Enum.flat_map(@checks, fn {kind, sql} ->
      {sql, params} = scope_to_workspace(sql, workspace_id)

      sql
      |> Repo.query!(params)
      |> Map.fetch!(:rows)
      |> Enum.map(fn [table_or_block_id, related_id] ->
        %{kind: kind, id: load_uuid(table_or_block_id), related_id: load_uuid(related_id)}
      end)
    end)
  end

  defp load_uuid(<<_::128>> = value) do
    case Ecto.UUID.load(value) do
      {:ok, uuid} -> uuid
      :error -> value
    end
  end

  defp load_uuid(value), do: value

  defp scope_to_workspace(sql, nil), do: {sql, []}

  defp scope_to_workspace(sql, workspace_id) do
    {:ok, dumped_workspace_id} = Ecto.UUID.dump(workspace_id)

    {"SELECT audit.* FROM (#{sql}) AS audit JOIN blocks AS scoped ON scoped.id = audit.id WHERE scoped.workspace_id = $1::uuid",
     [dumped_workspace_id]}
  end
end
