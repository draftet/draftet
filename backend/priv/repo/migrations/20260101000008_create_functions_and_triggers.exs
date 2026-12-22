defmodule Backend.Repo.Migrations.CreateFunctionsAndTriggers do
  use Ecto.Migration

  def up do
    execute """
    CREATE OR REPLACE FUNCTION public.block_page_id(block_id uuid, block_type text, parent uuid)
     RETURNS uuid
     LANGUAGE sql
     STABLE
    AS $function$
      WITH RECURSIVE up(id, type, parent_id, depth) AS (
        SELECT block_id, block_type, parent, 0
        UNION ALL
        SELECT b.id, b.type::text, b.parent_id, up.depth + 1
        FROM up JOIN blocks b ON b.id = up.parent_id
        WHERE up.type NOT IN ('page', 'table', 'conversation', 'agent', 'app') AND up.depth < 64
      )
      SELECT id FROM up WHERE type IN ('page', 'table', 'conversation', 'agent', 'app') LIMIT 1
    $function$
    """

    execute """
    CREATE OR REPLACE FUNCTION public.bump_workspace_version(workspace uuid)
     RETURNS void
     LANGUAGE sql
    AS $function$
      INSERT INTO workspace_versions (workspace_id, version) VALUES (workspace, 1)
      ON CONFLICT (workspace_id) DO UPDATE SET version = workspace_versions.version + 1
    $function$
    """

    execute """
    CREATE OR REPLACE FUNCTION public.number_table_field()
     RETURNS trigger
     LANGUAGE plpgsql
    AS $function$
    BEGIN
      INSERT INTO table_row_counts AS c (table_id, row_count, last_field_number)
      VALUES (NEW.table_id, 0, 1)
      ON CONFLICT (table_id) DO UPDATE SET last_field_number = c.last_field_number + 1
      RETURNING last_field_number INTO NEW.number;
      RETURN NEW;
    END $function$
    """

    execute """
    CREATE OR REPLACE FUNCTION public.page_tree_ids(root uuid, workspace uuid)
     RETURNS SETOF uuid
     LANGUAGE sql
     STABLE
    AS $function$
      WITH RECURSIVE tree(id, type) AS (
        SELECT b.id, b.type::text FROM blocks b WHERE b.id = root AND b.workspace_id = workspace
        UNION
        SELECT b.id, b.type::text FROM blocks b JOIN tree ON b.parent_id = tree.id
        WHERE b.workspace_id = workspace
          AND NOT b.table_row
          AND b.permission_mode <> 'restricted'
      )
      SELECT id FROM tree WHERE type IN ('page', 'table', 'conversation', 'agent', 'app', 'table_view')
    $function$
    """

    execute """
    CREATE OR REPLACE FUNCTION public.prevent_required_system_field_changes()
     RETURNS trigger
     LANGUAGE plpgsql
    AS $function$
    BEGIN
      IF OLD.type IN ('created_time', 'created_by', 'last_edited_time', 'unique_id')
         AND (NEW.type != OLD.type OR NEW.table_id != OLD.table_id
           OR NEW.workspace_id != OLD.workspace_id OR NEW.alive != true) THEN
        RAISE EXCEPTION 'required system field % cannot be removed or converted', OLD.id USING ERRCODE = '23514';
      END IF;
      RETURN NEW;
    END $function$
    """

    execute """
    CREATE OR REPLACE FUNCTION public.space_page_ids(space uuid, workspace uuid)
     RETURNS SETOF uuid
     LANGUAGE sql
     STABLE
    AS $function$
      SELECT b.id FROM blocks b
      WHERE b.workspace_id = workspace AND b.space_id = space
        AND b.type IN ('page', 'table', 'conversation', 'app', 'table_view')
        AND NOT b.table_row
    $function$
    """

    execute """
    CREATE OR REPLACE FUNCTION public.stamp_page_changes()
     RETURNS trigger
     LANGUAGE plpgsql
    AS $function$
    DECLARE
      workspace uuid;
      next_sequence bigint;
      has_blocks boolean := to_regclass('pg_temp.pending_block_changes') IS NOT NULL;
      has_losses boolean := to_regclass('pg_temp.pending_access_losses') IS NOT NULL;
    BEGIN
      FOR workspace IN
        SELECT DISTINCT p.workspace_id FROM pg_temp.pending_page_changes p
        JOIN workspaces w ON w.id = p.workspace_id
        ORDER BY p.workspace_id
      LOOP
        INSERT INTO workspace_page_sequences AS s (workspace_id, last_sequence)
        VALUES (workspace, 1)
        ON CONFLICT (workspace_id) DO UPDATE SET last_sequence = s.last_sequence + 1
        RETURNING last_sequence INTO next_sequence;

        INSERT INTO page_versions AS v (page_id, workspace_id, sequence)
        SELECT page_id, workspace_id, next_sequence
        FROM pg_temp.pending_page_changes WHERE workspace_id = workspace
        ON CONFLICT (page_id) DO UPDATE SET sequence = excluded.sequence;

        IF has_blocks THEN
          INSERT INTO block_versions AS v (block_id, workspace_id, page_id, sequence)
          SELECT block_id, workspace_id, page_id, next_sequence
          FROM pg_temp.pending_block_changes WHERE workspace_id = workspace
          ON CONFLICT (block_id) DO UPDATE
          SET page_id = excluded.page_id, sequence = excluded.sequence;
        END IF;

        IF has_losses THEN
          INSERT INTO page_access_losses (workspace_id, user_id, page_id, sequence)
          SELECT workspace_id, user_id, page_id, next_sequence
          FROM pg_temp.pending_access_losses WHERE workspace_id = workspace;
        END IF;
      END LOOP;

      DELETE FROM pg_temp.pending_page_changes;
      IF has_blocks THEN
        DELETE FROM pg_temp.pending_block_changes;
      END IF;
      IF has_losses THEN
        DELETE FROM pg_temp.pending_access_losses;
      END IF;
      RETURN NULL;
    END $function$
    """

    execute """
    CREATE OR REPLACE FUNCTION public.table_cell_datetime(value jsonb)
     RETURNS timestamp without time zone
     LANGUAGE sql
     IMMUTABLE PARALLEL SAFE
    AS $function$
      SELECT CASE
        WHEN value IS NULL OR jsonb_typeof(value) = 'null' THEN NULL
        WHEN jsonb_typeof(value) = 'number' THEN
          timestamp '1970-01-01 00:00:00' + ((value #>> '{}')::bigint * interval '1 millisecond')
        ELSE (
          SELECT CASE
            WHEN start IS NULL THEN NULL
            WHEN length(start) = 10 THEN start::date::timestamp
            ELSE (start::timestamptz AT TIME ZONE 'UTC')
          END
          FROM (SELECT CASE WHEN jsonb_typeof(value) = 'object' THEN value ->> 'start'
                            ELSE value #>> '{}' END AS start) AS cell
        )
      END
    $function$
    """

    execute """
    CREATE OR REPLACE FUNCTION public.table_engine_log_schema()
     RETURNS trigger
     LANGUAGE plpgsql
    AS $function$
    DECLARE
      source text := CASE TG_OP
        WHEN 'INSERT' THEN 'SELECT table_id FROM new_rows'
        WHEN 'DELETE' THEN 'SELECT table_id FROM old_rows'
        ELSE 'SELECT table_id FROM new_rows UNION ALL SELECT table_id FROM old_rows'
      END;
    BEGIN
      EXECUTE format(
        'INSERT INTO table_changes (table_id, kind) SELECT DISTINCT table_id, ''schema'' FROM (%s) AS changed',
        source);
      RETURN NULL;
    END
    $function$
    """

    execute """
    CREATE OR REPLACE FUNCTION public.table_row_index_component(kind text, value jsonb, descending boolean)
     RETURNS text
     LANGUAGE plpgsql
     STABLE PARALLEL SAFE
    AS $function$
    DECLARE
      scaled numeric;
      high bigint;
      low bigint;
      start text;
      micros bigint;
    BEGIN
      IF kind = 'boolean' THEN
        RETURN CASE
          WHEN coalesce((CASE WHEN value IS NULL OR jsonb_typeof(value) = 'null'
                              THEN NULL ELSE (value #>> '{}')::boolean END), false) <> descending
          THEN '1' ELSE '0' END;
      END IF;

      IF value IS NULL OR jsonb_typeof(value) = 'null' THEN
        RETURN NULL;
      END IF;

      CASE kind
        WHEN 'number' THEN
          scaled := round((value #>> '{}')::numeric * 1e18) + 170141183460469231731687303715884105728;
          high := (div(scaled, 18446744073709551616) - 9223372036854775808)::bigint # (-9223372036854775808)::bigint;
          low := (mod(scaled, 18446744073709551616) - 9223372036854775808)::bigint # (-9223372036854775808)::bigint;
          IF descending THEN
            high := ~high;
            low := ~low;
          END IF;
          RETURN lpad(to_hex(high), 16, '0') || lpad(to_hex(low), 16, '0');
        WHEN 'unique_id' THEN
          micros := (value #>> '{}')::bigint # (-9223372036854775808)::bigint;
          IF descending THEN
            micros := ~micros;
          END IF;
          RETURN lpad(to_hex(micros), 16, '0');
        WHEN 'datetime', 'created_time', 'last_edited_time' THEN
          IF jsonb_typeof(value) = 'number' THEN
            micros := ((value #>> '{}')::bigint * 1000) # (-9223372036854775808)::bigint;
          ELSE
            start := CASE WHEN jsonb_typeof(value) = 'object' THEN value ->> 'start' ELSE value #>> '{}' END;
            IF start IS NULL THEN
              RETURN NULL;
            END IF;
            micros := (extract(epoch FROM CASE WHEN length(start) = 10 THEN start::date::timestamp
                                               ELSE start::timestamptz AT TIME ZONE 'UTC' END) * 1000000)::bigint
                      # (-9223372036854775808)::bigint;
          END IF;
          IF descending THEN
            micros := ~micros;
          END IF;
          RETURN lpad(to_hex(micros), 16, '0');
        WHEN 'title', 'text' THEN
          RETURN left(lower(value #>> '{}'), 200);
        WHEN 'select', 'status' THEN
          RETURN (SELECT lower(option.rank) FROM table_field_options AS option
                  WHERE option.id = (value #>> '{}')::uuid);
        ELSE
          RETURN value #>> '{}';
      END CASE;
    END
    $function$
    """

    execute """
    CREATE OR REPLACE FUNCTION public.table_row_index_rank(rank bigint)
     RETURNS text
     LANGUAGE sql
     IMMUTABLE PARALLEL SAFE
    AS $function$
      SELECT lpad(to_hex(rank # (-9223372036854775808)::bigint), 16, '0')
    $function$
    """

    execute """
    CREATE OR REPLACE FUNCTION public.table_row_index_row_fields(title text, inserted_at timestamp without time zone, updated_at timestamp without time zone, created_by uuid, row_number bigint)
     RETURNS jsonb
     LANGUAGE sql
     IMMUTABLE PARALLEL SAFE
    AS $function$
      SELECT jsonb_build_object(
        'title', NULLIF(title, ''),
        'created_time', inserted_at::text || 'Z',
        'last_edited_time', updated_at::text || 'Z',
        'created_by', created_by,
        'unique_id', row_number
      )
    $function$
    """

    execute """
    CREATE OR REPLACE FUNCTION public.validate_table_block_structure()
     RETURNS trigger
     LANGUAGE plpgsql
    AS $function$
    DECLARE
      old_id uuid;
      new_id uuid;
      old_parent_id uuid;
      new_parent_id uuid;
      old_children uuid[] := ARRAY[]::uuid[];
      new_children uuid[] := ARRAY[]::uuid[];
      invalid_table_id uuid;
    BEGIN
      IF TG_OP = 'UPDATE'
        AND OLD.id IS NOT DISTINCT FROM NEW.id
        AND OLD.workspace_id IS NOT DISTINCT FROM NEW.workspace_id
        AND OLD.space_id IS NOT DISTINCT FROM NEW.space_id
        AND OLD.type IS NOT DISTINCT FROM NEW.type
        AND OLD.alive IS NOT DISTINCT FROM NEW.alive
        AND OLD.parent_id IS NOT DISTINCT FROM NEW.parent_id
        AND OLD.children IS NOT DISTINCT FROM NEW.children
        AND OLD.table_row IS NOT DISTINCT FROM NEW.table_row
      THEN
        RETURN NULL;
      END IF;

      IF TG_OP = 'INSERT' AND NEW.table_row THEN
        RETURN NULL;
      END IF;

      IF TG_OP <> 'INSERT' THEN
        old_id := OLD.id;
        old_parent_id := OLD.parent_id;
        old_children := OLD.children;
      END IF;
      IF TG_OP <> 'DELETE' THEN
        new_id := NEW.id;
        new_parent_id := NEW.parent_id;
        new_children := NEW.children;
      END IF;

      WITH candidate_ids AS (
        SELECT candidate_id
        FROM unnest(ARRAY[old_id, new_id, old_parent_id, new_parent_id]) AS candidate_id
        WHERE candidate_id IS NOT NULL
        UNION
        SELECT child_id FROM unnest(old_children || new_children) AS child_id
      )
      SELECT table_block.id INTO invalid_table_id
      FROM candidate_ids AS candidate
      JOIN blocks AS table_block ON table_block.id = candidate.candidate_id
      LEFT JOIN blocks AS parent_block ON parent_block.id = table_block.parent_id
      WHERE table_block.type = 'table' AND table_block.alive = true
        AND (
          (
            table_block.parent_id IS NOT NULL AND (
              parent_block.id IS NULL
              OR parent_block.alive <> true
              OR parent_block.workspace_id <> table_block.workspace_id
              OR parent_block.type NOT IN ('page', 'app')
              OR NOT table_block.id = ANY(parent_block.children)
            )
          )
          OR EXISTS (
            SELECT 1
            FROM unnest(table_block.children) AS child_id
            LEFT JOIN blocks AS view_block ON view_block.id = child_id
            WHERE view_block.id IS NULL
              OR view_block.type <> 'table_view'
              OR view_block.alive <> true
              OR view_block.workspace_id <> table_block.workspace_id
              OR view_block.parent_id <> table_block.id
              OR view_block.properties ->> 'tableBlockId' <> table_block.id::text
          )
          OR EXISTS (
            SELECT 1
            FROM blocks AS child_block
            WHERE child_block.parent_id = table_block.id
              AND child_block.alive = true
              AND NOT child_block.table_row
              AND (
                child_block.type <> 'table_view'
                OR NOT child_block.id = ANY(table_block.children)
              )
          )
          OR (SELECT count(*) FROM table_fields AS title_field
              WHERE title_field.table_id = table_block.id
                AND title_field.workspace_id = table_block.workspace_id
                AND title_field.type = 'title' AND title_field.alive = true) <> 1
        )
      LIMIT 1;

      IF invalid_table_id IS NOT NULL THEN
        RAISE EXCEPTION 'invalid table structure for table %', invalid_table_id
          USING ERRCODE = '23514';
      END IF;
      RETURN NULL;
    END
    $function$
    """

    execute """
    CREATE OR REPLACE FUNCTION public.validate_table_field_option_ownership()
     RETURNS trigger
     LANGUAGE plpgsql
    AS $function$
    DECLARE field_type table_field_type;
    BEGIN
      SELECT field.type INTO field_type
      FROM table_fields AS field
      JOIN blocks AS table_block ON table_block.id = field.table_id
      WHERE field.id = NEW.field_id AND field.table_id = NEW.table_id
        AND field.workspace_id = NEW.workspace_id AND field.type IN ('select', 'multi_select', 'status')
        AND table_block.type = 'table' AND table_block.workspace_id = NEW.workspace_id;

      IF field_type IS NULL THEN
        RAISE EXCEPTION 'option % does not belong to an option field %', NEW.id, NEW.field_id USING ERRCODE = '23514';
      END IF;
      IF (field_type = 'status' AND NEW."group" IS NULL)
         OR (field_type != 'status' AND NEW."group" IS NOT NULL) THEN
        RAISE EXCEPTION 'invalid option group for % field %', field_type, NEW.field_id USING ERRCODE = '23514';
      END IF;
      RETURN NULL;
    END $function$
    """

    execute """
    CREATE OR REPLACE FUNCTION public.validate_table_field_structure()
     RETURNS trigger
     LANGUAGE plpgsql
    AS $function$
    DECLARE
      old_table_id uuid;
      new_table_id uuid;
      changed_field_id uuid;
      invalid_field_id uuid;
      invalid_table_id uuid;
    BEGIN
      IF TG_OP <> 'INSERT' THEN
        old_table_id := OLD.table_id;
        changed_field_id := OLD.id;
      END IF;

      IF TG_OP <> 'DELETE' THEN
        new_table_id := NEW.table_id;
        changed_field_id := NEW.id;
      END IF;

      SELECT field.id INTO invalid_field_id
      FROM table_fields AS field
      LEFT JOIN blocks AS table_block ON table_block.id = field.table_id
      WHERE field.id = changed_field_id
        AND (
          table_block.id IS NULL
          OR table_block.type <> 'table'
          OR table_block.workspace_id <> field.workspace_id
        )
      LIMIT 1;

      IF invalid_field_id IS NOT NULL THEN
        RAISE EXCEPTION 'field % does not belong to its table block', invalid_field_id
          USING ERRCODE = '23514';
      END IF;

      SELECT table_block.id INTO invalid_table_id
      FROM blocks AS table_block
      WHERE table_block.id IN (old_table_id, new_table_id)
        AND table_block.type = 'table'
        AND table_block.alive = true
        AND (
          SELECT count(*)
          FROM table_fields AS title_field
          WHERE title_field.table_id = table_block.id
            AND title_field.workspace_id = table_block.workspace_id
            AND title_field.type = 'title'
            AND title_field.alive = true
        ) <> 1
      LIMIT 1;

      IF invalid_table_id IS NOT NULL THEN
        RAISE EXCEPTION 'table % must have exactly one live title field', invalid_table_id
          USING ERRCODE = '23514';
      END IF;

      RETURN NULL;
    END
    $function$
    """

    execute """
    CREATE OR REPLACE FUNCTION public.validate_task_source_ownership()
     RETURNS trigger
     LANGUAGE plpgsql
    AS $function$
    BEGIN
      IF NOT EXISTS (
        SELECT 1 FROM blocks
        WHERE id = NEW.table_id AND workspace_id = NEW.workspace_id
          AND type = 'table' AND alive = true
      ) THEN
        RAISE EXCEPTION 'invalid task source table %', NEW.table_id USING ERRCODE = '23514';
      END IF;

      IF NOT EXISTS (
        SELECT 1 FROM table_fields
        WHERE id = NEW.status_field_id AND workspace_id = NEW.workspace_id
          AND table_id = NEW.table_id AND type = 'status' AND alive = true
      ) THEN
        RAISE EXCEPTION 'invalid task source status field %', NEW.status_field_id USING ERRCODE = '23514';
      END IF;

      IF NOT EXISTS (
        SELECT 1 FROM table_fields
        WHERE id = NEW.assignee_field_id AND workspace_id = NEW.workspace_id
          AND table_id = NEW.table_id AND type = 'person' AND alive = true
      ) THEN
        RAISE EXCEPTION 'invalid task source assignee field %', NEW.assignee_field_id USING ERRCODE = '23514';
      END IF;

      IF NEW.due_date_field_id IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM table_fields
        WHERE id = NEW.due_date_field_id AND workspace_id = NEW.workspace_id
          AND table_id = NEW.table_id AND type = 'datetime' AND alive = true
      ) THEN
        RAISE EXCEPTION 'invalid task source due date field %', NEW.due_date_field_id USING ERRCODE = '23514';
      END IF;

      IF NEW.parent_field_id IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM table_fields
        WHERE id = NEW.parent_field_id AND workspace_id = NEW.workspace_id
          AND table_id = NEW.table_id AND type = 'relation' AND alive = true
          AND config->>'targetTableId' = NEW.table_id::text
          AND config->>'cardinality' = 'one'
      ) THEN
        RAISE EXCEPTION 'invalid task source parent field %', NEW.parent_field_id USING ERRCODE = '23514';
      END IF;

      RETURN NULL;
    END $function$
    """

    execute """
    CREATE OR REPLACE FUNCTION public.note_page_change(page uuid, workspace uuid)
     RETURNS void
     LANGUAGE plpgsql
    AS $function$
    BEGIN
      IF page IS NULL THEN
        RETURN;
      END IF;

      IF to_regclass('pg_temp.pending_page_changes') IS NULL THEN
        CREATE TEMPORARY TABLE pending_page_changes (
          page_id uuid PRIMARY KEY,
          workspace_id uuid NOT NULL
        );

        CREATE CONSTRAINT TRIGGER stamp_page_changes
        AFTER INSERT ON pg_temp.pending_page_changes
        DEFERRABLE INITIALLY DEFERRED
        FOR EACH ROW EXECUTE FUNCTION stamp_page_changes();
      END IF;

      INSERT INTO pg_temp.pending_page_changes (page_id, workspace_id)
      VALUES (page, workspace)
      ON CONFLICT DO NOTHING;
    END $function$
    """

    execute """
    CREATE OR REPLACE FUNCTION public.table_row_index_keys(kinds text[], field_ids uuid[], descending boolean[], cell_values jsonb, row_fields jsonb, rank bigint)
     RETURNS SETOF text[]
     LANGUAGE plpgsql
     STABLE PARALLEL SAFE ROWS 1
    AS $function$
    DECLARE
      head text[] := '{}';
      tail text[] := '{}';
      parts text[];
      value jsonb;
    BEGIN
      FOR i IN 1 .. coalesce(array_length(field_ids, 1), 0) LOOP
        value := CASE WHEN kinds[i] IN ('title', 'created_time', 'last_edited_time', 'created_by', 'unique_id')
                      THEN row_fields -> kinds[i]
                      ELSE cell_values -> field_ids[i]::text END;

        IF jsonb_typeof(value) = 'array' THEN
          parts := ARRAY(
            SELECT DISTINCT table_row_index_component(kinds[i], element, descending[i])
            FROM jsonb_array_elements(value) AS element
          );
          IF cardinality(parts) = 0 THEN
            parts := ARRAY[NULL]::text[];
          END IF;
        ELSIF parts IS NULL THEN
          head := head || table_row_index_component(kinds[i], value, descending[i]);
        ELSE
          tail := tail || table_row_index_component(kinds[i], value, descending[i]);
        END IF;
      END LOOP;

      tail := tail || table_row_index_rank(rank);

      IF parts IS NULL THEN
        RETURN NEXT head || tail;
      ELSE
        RETURN QUERY SELECT head || part || tail FROM unnest(parts) AS part;
      END IF;
    END
    $function$
    """

    execute """
    CREATE OR REPLACE FUNCTION public.workspace_definitions_changed()
     RETURNS trigger
     LANGUAGE plpgsql
    AS $function$
    DECLARE
      changed record := CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
    BEGIN
      IF changed.workspace_id IS NOT NULL THEN
        PERFORM bump_workspace_version(changed.workspace_id);
      END IF;

      RETURN NULL;
    END
    $function$
    """

    execute """
    CREATE OR REPLACE FUNCTION public.workspace_settings_changed()
     RETURNS trigger
     LANGUAGE plpgsql
    AS $function$
    BEGIN
      PERFORM bump_workspace_version(NEW.id);
      RETURN NULL;
    END
    $function$
    """

    execute """
    CREATE OR REPLACE FUNCTION public.blocks_note_view_change()
     RETURNS trigger
     LANGUAGE plpgsql
    AS $function$
    BEGIN
      IF TG_OP = 'DELETE' THEN
        PERFORM note_page_change(OLD.id, OLD.workspace_id);
      ELSE
        PERFORM note_page_change(NEW.id, NEW.workspace_id);
      END IF;

      RETURN NULL;
    END $function$
    """

    execute """
    CREATE OR REPLACE FUNCTION public.note_access_loss(page uuid, lost_by uuid, workspace uuid)
     RETURNS void
     LANGUAGE plpgsql
    AS $function$
    BEGIN
      PERFORM note_page_change(page, workspace);

      IF to_regclass('pg_temp.pending_access_losses') IS NULL THEN
        CREATE TEMPORARY TABLE pending_access_losses (
          page_id uuid NOT NULL,
          user_id uuid NOT NULL,
          workspace_id uuid NOT NULL,
          PRIMARY KEY (page_id, user_id)
        );
      END IF;

      INSERT INTO pg_temp.pending_access_losses (page_id, user_id, workspace_id)
      VALUES (page, lost_by, workspace)
      ON CONFLICT DO NOTHING;
    END $function$
    """

    execute """
    CREATE OR REPLACE FUNCTION public.note_block_change(block uuid, page uuid, workspace uuid)
     RETURNS void
     LANGUAGE plpgsql
    AS $function$
    BEGIN
      IF page IS NULL THEN
        RETURN;
      END IF;

      PERFORM note_page_change(page, workspace);

      IF to_regclass('pg_temp.pending_block_changes') IS NULL THEN
        CREATE TEMPORARY TABLE pending_block_changes (
          block_id uuid PRIMARY KEY,
          page_id uuid NOT NULL,
          workspace_id uuid NOT NULL
        );
      END IF;

      INSERT INTO pg_temp.pending_block_changes (block_id, page_id, workspace_id)
      VALUES (block, page, workspace)
      ON CONFLICT (block_id) DO UPDATE SET page_id = excluded.page_id;
    END $function$
    """

    execute """
    CREATE OR REPLACE FUNCTION public.table_row_index_apply(old_docs table_row_index_doc[], new_docs table_row_index_doc[])
     RETURNS void
     LANGUAGE sql
    AS $function$
      WITH indexes AS MATERIALIZED (
        SELECT * FROM table_row_index_kinds
        WHERE table_id IN (SELECT table_id FROM unnest(old_docs) UNION SELECT table_id FROM unnest(new_docs))
      ),
      old_keys AS (
        SELECT row_index.id AS index_id, key, doc.row_id
        FROM unnest(old_docs) AS doc
        JOIN indexes AS row_index ON row_index.table_id = doc.table_id,
        table_row_index_keys(row_index.kinds, row_index.field_ids, row_index.descending,
          doc.cell_values, doc.row_fields, doc.rank) AS key
        WHERE doc.live
      ),
      new_keys AS (
        SELECT row_index.id AS index_id, key, doc.row_id
        FROM unnest(new_docs) AS doc
        JOIN indexes AS row_index ON row_index.table_id = doc.table_id,
        table_row_index_keys(row_index.kinds, row_index.field_ids, row_index.descending,
          doc.cell_values, doc.row_fields, doc.rank) AS key
        WHERE doc.live
      ),
      removed AS (
        DELETE FROM table_row_index_entries AS entry
        USING (SELECT * FROM old_keys EXCEPT SELECT * FROM new_keys) AS gone
        WHERE entry.index_id = gone.index_id AND entry.value_key = gone.key
          AND entry.row_id = gone.row_id
      )
      INSERT INTO table_row_index_entries (index_id, value_key, row_id)
      SELECT * FROM new_keys EXCEPT SELECT * FROM old_keys
      ON CONFLICT DO NOTHING
    $function$
    """

    execute """
    CREATE OR REPLACE FUNCTION public.table_row_index_options_sync()
     RETURNS trigger
     LANGUAGE plpgsql
    AS $function$
    DECLARE
      row_index record;
    BEGIN
      PERFORM 1 FROM blocks WHERE id = NEW.table_id FOR KEY SHARE;

      FOR row_index IN
        SELECT kinds.*, array_position(kinds.field_ids, NEW.field_id) AS position
        FROM table_row_index_kinds AS kinds
        WHERE kinds.table_id = NEW.table_id AND NEW.field_id = ANY(kinds.field_ids)
          AND kinds.kinds[array_position(kinds.field_ids, NEW.field_id)] IN ('select', 'status')
      LOOP
        WITH affected AS MATERIALIZED (
          SELECT row.id, row.cell_values,
            table_row_index_row_fields(row.title, row.created_at, row.updated_at, row.created_by, row.number) AS row_fields,
            row.rank
          FROM table_rows AS row
          WHERE row.table_id = NEW.table_id AND row.alive
            AND row.cell_values @> jsonb_build_object(NEW.field_id::text, NEW.id::text)
        ),
        removed AS (
          DELETE FROM table_row_index_entries AS entry
          USING affected
          WHERE entry.index_id = row_index.id AND entry.row_id = affected.id
            AND entry.value_key[row_index.position] = lower(OLD.rank)
        )
        INSERT INTO table_row_index_entries (index_id, value_key, row_id)
        SELECT row_index.id, key, affected.id
        FROM affected,
        table_row_index_keys(row_index.kinds, row_index.field_ids, row_index.descending,
          affected.cell_values, affected.row_fields, affected.rank) AS key
        ON CONFLICT DO NOTHING;
      END LOOP;

      RETURN NULL;
    END
    $function$
    """

    execute """
    CREATE OR REPLACE FUNCTION public.blocks_note_page_change()
     RETURNS trigger
     LANGUAGE plpgsql
    AS $function$
    DECLARE
      old_page uuid;
      new_page uuid;
    BEGIN
      IF TG_OP <> 'INSERT' THEN
        old_page := block_page_id(OLD.id, OLD.type::text, OLD.parent_id);
      END IF;

      IF TG_OP = 'DELETE' THEN
        PERFORM note_block_change(OLD.id, old_page, OLD.workspace_id);
        RETURN NULL;
      END IF;

      new_page := block_page_id(NEW.id, NEW.type::text, NEW.parent_id);
      PERFORM note_block_change(NEW.id, new_page, NEW.workspace_id);

      IF TG_OP = 'UPDATE' THEN
        IF old_page IS DISTINCT FROM new_page THEN
          PERFORM note_page_change(old_page, OLD.workspace_id);
        END IF;

        -- The blocks below, down to and not into pages, are now on another page.
        IF NEW.type IS DISTINCT FROM OLD.type
           OR (NEW.type::text NOT IN ('page', 'table', 'conversation', 'agent', 'app')
               AND old_page IS DISTINCT FROM new_page) THEN
          PERFORM note_block_change(
            below.id,
            CASE WHEN NEW.type::text IN ('page', 'table', 'conversation', 'agent', 'app') THEN NEW.id
                 ELSE new_page END,
            NEW.workspace_id)
          FROM (
            WITH RECURSIVE below(id, type) AS (
              SELECT b.id, b.type::text FROM blocks b
              WHERE b.workspace_id = NEW.workspace_id AND b.parent_id = NEW.id AND NOT b.table_row
              UNION ALL
              SELECT b.id, b.type::text FROM blocks b JOIN below ON b.parent_id = below.id
              WHERE b.workspace_id = NEW.workspace_id
                AND NOT b.table_row
                AND below.type NOT IN ('page', 'table', 'conversation', 'agent', 'app')
            )
            SELECT id FROM below
          ) below;
        END IF;

        IF NEW.parent_id IS DISTINCT FROM OLD.parent_id
           AND NEW.permission_mode <> 'restricted' THEN
          PERFORM note_page_change(tree.id, NEW.workspace_id)
          FROM page_tree_ids(NEW.id, NEW.workspace_id) AS tree(id);
        END IF;
      END IF;

      RETURN NULL;
    END $function$
    """

    execute """
    CREATE OR REPLACE FUNCTION public.table_rows_written()
     RETURNS trigger
     LANGUAGE plpgsql
    AS $function$
    DECLARE
      tables uuid[];
      indexed uuid[];
      old_docs table_row_index_doc[] := '{}';
      new_docs table_row_index_doc[] := '{}';
    BEGIN
      IF TG_OP = 'INSERT' THEN
        SELECT array_agg(DISTINCT table_id) INTO tables FROM new_rows;
      ELSIF TG_OP = 'DELETE' THEN
        SELECT array_agg(DISTINCT table_id) INTO tables FROM old_rows;
      ELSE
        SELECT array_agg(DISTINCT table_id) INTO tables FROM (
          SELECT table_id FROM old_rows UNION SELECT table_id FROM new_rows
        ) AS written;
      END IF;

      IF tables IS NULL THEN
        RETURN NULL;
      END IF;

      IF TG_OP = 'INSERT' THEN
        INSERT INTO table_row_counts AS counts (table_id, row_count)
        SELECT table_id, count(*) FROM new_rows WHERE alive GROUP BY table_id
        ON CONFLICT (table_id) DO UPDATE SET row_count = counts.row_count + excluded.row_count;
      ELSIF TG_OP = 'DELETE' THEN
        UPDATE table_row_counts AS counts SET row_count = counts.row_count - gone.count
        FROM (SELECT table_id, count(*) AS count FROM old_rows WHERE alive GROUP BY table_id) AS gone
        WHERE counts.table_id = gone.table_id;
      ELSE
        WITH changes AS (
          SELECT table_id, sum(change) AS change FROM (
            SELECT table_id, -1 AS change FROM old_rows WHERE alive
            UNION ALL
            SELECT table_id, 1 FROM new_rows WHERE alive
          ) AS counted
          GROUP BY table_id
          HAVING sum(change) <> 0
        )
        INSERT INTO table_row_counts AS counts (table_id, row_count)
        SELECT table_id, change FROM changes
        ON CONFLICT (table_id) DO UPDATE SET row_count = counts.row_count + excluded.row_count;
      END IF;

      -- Locked first: an index created meanwhile has then read these rows, or is created after.
      PERFORM 1 FROM blocks WHERE id = ANY(tables) ORDER BY id FOR KEY SHARE;
      SELECT array_agg(DISTINCT table_id) INTO indexed FROM table_row_indexes
      WHERE table_id = ANY(tables);

      IF indexed IS NOT NULL THEN
        IF TG_OP <> 'INSERT' THEN
          SELECT coalesce(array_agg(ROW(row.id, row.table_id, row.alive, row.cell_values,
            table_row_index_row_fields(row.title, row.created_at, row.updated_at, row.created_by, row.number),
            row.rank)::table_row_index_doc), '{}')
          INTO old_docs FROM old_rows AS row WHERE row.table_id = ANY(indexed);
        END IF;

        IF TG_OP <> 'DELETE' THEN
          SELECT coalesce(array_agg(ROW(row.id, row.table_id, row.alive, row.cell_values,
            table_row_index_row_fields(row.title, row.created_at, row.updated_at, row.created_by, row.number),
            row.rank)::table_row_index_doc), '{}')
          INTO new_docs FROM new_rows AS row WHERE row.table_id = ANY(indexed);
        END IF;

        PERFORM table_row_index_apply(old_docs, new_docs);
      END IF;

      IF TG_OP = 'INSERT' THEN
        INSERT INTO table_changes (table_id, kind, row_ids)
        SELECT table_id, 'rows', array_agg(id) FROM new_rows GROUP BY table_id;
      ELSIF TG_OP = 'DELETE' THEN
        INSERT INTO table_changes (table_id, kind, row_ids)
        SELECT table_id, 'rows', array_agg(id) FROM old_rows GROUP BY table_id;
      ELSE
        WITH pairs AS (
          SELECT old_row.table_id AS old_table, new_row.table_id AS new_table, new_row.id,
            old_row.alive <> new_row.alive OR old_row.table_id <> new_row.table_id AS whole,
            (old_row.rank, old_row.title, old_row.restricted, old_row.updated_at, old_row.updated_by)
              IS DISTINCT FROM
            (new_row.rank, new_row.title, new_row.restricted, new_row.updated_at, new_row.updated_by)
              AS meta,
            old_row.cell_values AS old_cells, new_row.cell_values AS new_cells,
            old_row.positions AS old_positions, new_row.positions AS new_positions
          FROM old_rows AS old_row JOIN new_rows AS new_row ON new_row.id = old_row.id
        )
        INSERT INTO table_changes (table_id, kind, field_id, row_ids)
        SELECT table_id, 'rows', NULL::uuid, array_agg(DISTINCT id) FROM (
          SELECT old_table AS table_id, id FROM pairs WHERE whole
          UNION ALL SELECT new_table, id FROM pairs WHERE whole
        ) AS moved
        GROUP BY table_id
        UNION ALL
        SELECT new_table, 'meta', NULL, array_agg(id) FROM pairs WHERE NOT whole AND meta
        GROUP BY new_table
        UNION ALL
        SELECT new_table, 'cells', key::uuid, array_agg(id)
        FROM pairs, jsonb_object_keys(new_cells || old_cells) AS key
        WHERE NOT whole AND new_cells -> key IS DISTINCT FROM old_cells -> key
        GROUP BY new_table, key
        UNION ALL
        SELECT new_table, 'positions', key::uuid, array_agg(id)
        FROM pairs, jsonb_object_keys(new_positions || old_positions) AS key
        WHERE NOT whole AND new_positions -> key IS DISTINCT FROM old_positions -> key
        GROUP BY new_table, key;
      END IF;

      RETURN NULL;
    END
    $function$
    """

    execute """
    CREATE TRIGGER app_keys_workspace_version AFTER INSERT OR DELETE OR UPDATE OF revoked_at, kind, as_user_id ON public.app_keys FOR EACH ROW EXECUTE FUNCTION workspace_definitions_changed()
    """

    execute """
    CREATE TRIGGER apps_workspace_version AFTER INSERT OR DELETE OR UPDATE ON public.apps FOR EACH ROW EXECUTE FUNCTION workspace_definitions_changed()
    """

    execute """
    CREATE TRIGGER blocks_note_page_change_delete AFTER DELETE ON public.blocks FOR EACH ROW EXECUTE FUNCTION blocks_note_page_change()
    """

    execute """
    CREATE TRIGGER blocks_note_page_change_insert AFTER INSERT ON public.blocks FOR EACH ROW EXECUTE FUNCTION blocks_note_page_change()
    """

    execute """
    CREATE TRIGGER blocks_note_page_change_update AFTER UPDATE ON public.blocks FOR EACH ROW WHEN ((old.* IS DISTINCT FROM new.*)) EXECUTE FUNCTION blocks_note_page_change()
    """

    execute """
    CREATE TRIGGER blocks_note_view_change_delete AFTER DELETE ON public.blocks FOR EACH ROW WHEN ((old.type = 'table_view'::block_type)) EXECUTE FUNCTION blocks_note_view_change()
    """

    execute """
    CREATE TRIGGER blocks_note_view_change_insert AFTER INSERT ON public.blocks FOR EACH ROW WHEN ((new.type = 'table_view'::block_type)) EXECUTE FUNCTION blocks_note_view_change()
    """

    execute """
    CREATE TRIGGER blocks_note_view_change_update AFTER UPDATE ON public.blocks FOR EACH ROW WHEN (((new.type = 'table_view'::block_type) AND (old.* IS DISTINCT FROM new.*))) EXECUTE FUNCTION blocks_note_view_change()
    """

    execute """
    CREATE CONSTRAINT TRIGGER blocks_validate_table_structure AFTER INSERT OR DELETE OR UPDATE ON public.blocks DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION validate_table_block_structure()
    """

    execute """
    CREATE TRIGGER blocks_workspace_version_delete AFTER DELETE ON public.blocks FOR EACH ROW WHEN ((NOT old.table_row)) EXECUTE FUNCTION workspace_definitions_changed()
    """

    execute """
    CREATE TRIGGER blocks_workspace_version_insert AFTER INSERT ON public.blocks FOR EACH ROW WHEN ((new.type = ANY (ARRAY['table'::block_type, 'table_view'::block_type, 'app'::block_type, 'app_embed'::block_type]))) EXECUTE FUNCTION workspace_definitions_changed()
    """

    execute """
    CREATE TRIGGER blocks_workspace_version_update AFTER UPDATE ON public.blocks FOR EACH ROW WHEN (((old.parent_id IS DISTINCT FROM new.parent_id) OR (old.type IS DISTINCT FROM new.type) OR (old.permission_mode IS DISTINCT FROM new.permission_mode) OR (old.space_id IS DISTINCT FROM new.space_id) OR ((NOT new.table_row) AND (old.alive IS DISTINCT FROM new.alive)) OR ((new.type = ANY (ARRAY['table'::block_type, 'table_view'::block_type, 'app'::block_type, 'app_embed'::block_type])) AND ((old.properties IS DISTINCT FROM new.properties) OR (old.text IS DISTINCT FROM new.text))))) EXECUTE FUNCTION workspace_definitions_changed()
    """

    execute """
    CREATE TRIGGER permission_group_memberships_workspace_version AFTER INSERT OR DELETE OR UPDATE ON public.permission_group_memberships FOR EACH ROW EXECUTE FUNCTION workspace_definitions_changed()
    """

    execute """
    CREATE TRIGGER permission_groups_workspace_version AFTER INSERT OR DELETE OR UPDATE ON public.permission_groups FOR EACH ROW EXECUTE FUNCTION workspace_definitions_changed()
    """

    execute """
    CREATE TRIGGER permission_role_bindings_workspace_version AFTER INSERT OR DELETE OR UPDATE ON public.permission_role_bindings FOR EACH ROW EXECUTE FUNCTION workspace_definitions_changed()
    """

    execute """
    CREATE TRIGGER permission_roles_workspace_version AFTER INSERT OR DELETE OR UPDATE ON public.permission_roles FOR EACH ROW EXECUTE FUNCTION workspace_definitions_changed()
    """

    execute """
    CREATE TRIGGER permission_spaces_workspace_version AFTER INSERT OR DELETE OR UPDATE ON public.permission_spaces FOR EACH ROW EXECUTE FUNCTION workspace_definitions_changed()
    """

    execute """
    CREATE TRIGGER table_field_options_engine_delete AFTER DELETE ON public.table_field_options REFERENCING OLD TABLE AS old_rows FOR EACH STATEMENT EXECUTE FUNCTION table_engine_log_schema()
    """

    execute """
    CREATE TRIGGER table_field_options_engine_insert AFTER INSERT ON public.table_field_options REFERENCING NEW TABLE AS new_rows FOR EACH STATEMENT EXECUTE FUNCTION table_engine_log_schema()
    """

    execute """
    CREATE TRIGGER table_field_options_engine_update AFTER UPDATE ON public.table_field_options REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows FOR EACH STATEMENT EXECUTE FUNCTION table_engine_log_schema()
    """

    execute """
    CREATE TRIGGER table_field_options_row_indexes AFTER UPDATE OF rank ON public.table_field_options FOR EACH ROW WHEN ((lower(old.rank) IS DISTINCT FROM lower(new.rank))) EXECUTE FUNCTION table_row_index_options_sync()
    """

    execute """
    CREATE CONSTRAINT TRIGGER table_field_options_validate_ownership AFTER INSERT OR UPDATE ON public.table_field_options DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION validate_table_field_option_ownership()
    """

    execute """
    CREATE TRIGGER table_field_options_workspace_version AFTER INSERT OR DELETE OR UPDATE ON public.table_field_options FOR EACH ROW EXECUTE FUNCTION workspace_definitions_changed()
    """

    execute """
    CREATE TRIGGER table_fields_engine_delete AFTER DELETE ON public.table_fields REFERENCING OLD TABLE AS old_rows FOR EACH STATEMENT EXECUTE FUNCTION table_engine_log_schema()
    """

    execute """
    CREATE TRIGGER table_fields_engine_insert AFTER INSERT ON public.table_fields REFERENCING NEW TABLE AS new_rows FOR EACH STATEMENT EXECUTE FUNCTION table_engine_log_schema()
    """

    execute """
    CREATE TRIGGER table_fields_engine_update AFTER UPDATE ON public.table_fields REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows FOR EACH STATEMENT EXECUTE FUNCTION table_engine_log_schema()
    """

    execute """
    CREATE TRIGGER table_fields_number BEFORE INSERT ON public.table_fields FOR EACH ROW EXECUTE FUNCTION number_table_field()
    """

    execute """
    CREATE TRIGGER table_fields_protect_required_system_fields BEFORE UPDATE ON public.table_fields FOR EACH ROW EXECUTE FUNCTION prevent_required_system_field_changes()
    """

    execute """
    CREATE CONSTRAINT TRIGGER table_fields_validate_structure AFTER INSERT OR DELETE OR UPDATE ON public.table_fields DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION validate_table_field_structure()
    """

    execute """
    CREATE TRIGGER table_fields_workspace_version AFTER INSERT OR DELETE OR UPDATE ON public.table_fields FOR EACH ROW EXECUTE FUNCTION workspace_definitions_changed()
    """

    execute """
    CREATE TRIGGER table_row_indexes_workspace_version AFTER INSERT OR DELETE OR UPDATE ON public.table_row_indexes FOR EACH ROW EXECUTE FUNCTION workspace_definitions_changed()
    """

    execute """
    CREATE TRIGGER table_rows_written_delete AFTER DELETE ON public.table_rows REFERENCING OLD TABLE AS old_rows FOR EACH STATEMENT EXECUTE FUNCTION table_rows_written()
    """

    execute """
    CREATE TRIGGER table_rows_written_insert AFTER INSERT ON public.table_rows REFERENCING NEW TABLE AS new_rows FOR EACH STATEMENT EXECUTE FUNCTION table_rows_written()
    """

    execute """
    CREATE TRIGGER table_rows_written_update AFTER UPDATE ON public.table_rows REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows FOR EACH STATEMENT EXECUTE FUNCTION table_rows_written()
    """

    execute """
    CREATE CONSTRAINT TRIGGER task_sources_validate_ownership AFTER INSERT OR UPDATE ON public.task_sources DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION validate_task_source_ownership()
    """

    execute """
    CREATE TRIGGER workspace_users_workspace_version AFTER INSERT OR DELETE OR UPDATE OF status, account_type ON public.workspace_users FOR EACH ROW EXECUTE FUNCTION workspace_definitions_changed()
    """

    execute """
    CREATE TRIGGER workspaces_workspace_version AFTER UPDATE OF authentication_policy, history_settings ON public.workspaces FOR EACH ROW EXECUTE FUNCTION workspace_settings_changed()
    """
  end

  def down do
    execute "DROP TRIGGER IF EXISTS workspaces_workspace_version ON workspaces"
    execute "DROP TRIGGER IF EXISTS workspace_users_workspace_version ON workspace_users"
    execute "DROP TRIGGER IF EXISTS task_sources_validate_ownership ON task_sources"
    execute "DROP TRIGGER IF EXISTS table_rows_written_update ON table_rows"
    execute "DROP TRIGGER IF EXISTS table_rows_written_insert ON table_rows"
    execute "DROP TRIGGER IF EXISTS table_rows_written_delete ON table_rows"
    execute "DROP TRIGGER IF EXISTS table_row_indexes_workspace_version ON table_row_indexes"
    execute "DROP TRIGGER IF EXISTS table_fields_workspace_version ON table_fields"
    execute "DROP TRIGGER IF EXISTS table_fields_validate_structure ON table_fields"
    execute "DROP TRIGGER IF EXISTS table_fields_protect_required_system_fields ON table_fields"
    execute "DROP TRIGGER IF EXISTS table_fields_number ON table_fields"
    execute "DROP TRIGGER IF EXISTS table_fields_engine_update ON table_fields"
    execute "DROP TRIGGER IF EXISTS table_fields_engine_insert ON table_fields"
    execute "DROP TRIGGER IF EXISTS table_fields_engine_delete ON table_fields"
    execute "DROP TRIGGER IF EXISTS table_field_options_workspace_version ON table_field_options"
    execute "DROP TRIGGER IF EXISTS table_field_options_validate_ownership ON table_field_options"
    execute "DROP TRIGGER IF EXISTS table_field_options_row_indexes ON table_field_options"
    execute "DROP TRIGGER IF EXISTS table_field_options_engine_update ON table_field_options"
    execute "DROP TRIGGER IF EXISTS table_field_options_engine_insert ON table_field_options"
    execute "DROP TRIGGER IF EXISTS table_field_options_engine_delete ON table_field_options"
    execute "DROP TRIGGER IF EXISTS permission_spaces_workspace_version ON permission_spaces"
    execute "DROP TRIGGER IF EXISTS permission_roles_workspace_version ON permission_roles"

    execute "DROP TRIGGER IF EXISTS permission_role_bindings_workspace_version ON permission_role_bindings"

    execute "DROP TRIGGER IF EXISTS permission_groups_workspace_version ON permission_groups"

    execute "DROP TRIGGER IF EXISTS permission_group_memberships_workspace_version ON permission_group_memberships"

    execute "DROP TRIGGER IF EXISTS blocks_workspace_version_update ON blocks"
    execute "DROP TRIGGER IF EXISTS blocks_workspace_version_insert ON blocks"
    execute "DROP TRIGGER IF EXISTS blocks_workspace_version_delete ON blocks"
    execute "DROP TRIGGER IF EXISTS blocks_validate_table_structure ON blocks"
    execute "DROP TRIGGER IF EXISTS blocks_note_view_change_update ON blocks"
    execute "DROP TRIGGER IF EXISTS blocks_note_view_change_insert ON blocks"
    execute "DROP TRIGGER IF EXISTS blocks_note_view_change_delete ON blocks"
    execute "DROP TRIGGER IF EXISTS blocks_note_page_change_update ON blocks"
    execute "DROP TRIGGER IF EXISTS blocks_note_page_change_insert ON blocks"
    execute "DROP TRIGGER IF EXISTS blocks_note_page_change_delete ON blocks"
    execute "DROP TRIGGER IF EXISTS apps_workspace_version ON apps"
    execute "DROP TRIGGER IF EXISTS app_keys_workspace_version ON app_keys"
    execute "DROP FUNCTION IF EXISTS table_rows_written()"
    execute "DROP FUNCTION IF EXISTS blocks_note_page_change()"
    execute "DROP FUNCTION IF EXISTS table_row_index_options_sync()"

    execute "DROP FUNCTION IF EXISTS table_row_index_apply(old_docs table_row_index_doc[], new_docs table_row_index_doc[])"

    execute "DROP FUNCTION IF EXISTS note_block_change(block uuid, page uuid, workspace uuid)"
    execute "DROP FUNCTION IF EXISTS note_access_loss(page uuid, lost_by uuid, workspace uuid)"
    execute "DROP FUNCTION IF EXISTS blocks_note_view_change()"
    execute "DROP FUNCTION IF EXISTS workspace_settings_changed()"
    execute "DROP FUNCTION IF EXISTS workspace_definitions_changed()"

    execute "DROP FUNCTION IF EXISTS table_row_index_keys(kinds text[], field_ids uuid[], descending boolean[], cell_values jsonb, row_fields jsonb, rank bigint)"

    execute "DROP FUNCTION IF EXISTS note_page_change(page uuid, workspace uuid)"
    execute "DROP FUNCTION IF EXISTS validate_task_source_ownership()"
    execute "DROP FUNCTION IF EXISTS validate_table_field_structure()"
    execute "DROP FUNCTION IF EXISTS validate_table_field_option_ownership()"
    execute "DROP FUNCTION IF EXISTS validate_table_block_structure()"

    execute "DROP FUNCTION IF EXISTS table_row_index_row_fields(title text, inserted_at timestamp without time zone, updated_at timestamp without time zone, created_by uuid, row_number bigint)"

    execute "DROP FUNCTION IF EXISTS table_row_index_rank(rank bigint)"

    execute "DROP FUNCTION IF EXISTS table_row_index_component(kind text, value jsonb, descending boolean)"

    execute "DROP FUNCTION IF EXISTS table_engine_log_schema()"
    execute "DROP FUNCTION IF EXISTS table_cell_datetime(value jsonb)"
    execute "DROP FUNCTION IF EXISTS stamp_page_changes()"
    execute "DROP FUNCTION IF EXISTS space_page_ids(space uuid, workspace uuid)"
    execute "DROP FUNCTION IF EXISTS prevent_required_system_field_changes()"
    execute "DROP FUNCTION IF EXISTS page_tree_ids(root uuid, workspace uuid)"
    execute "DROP FUNCTION IF EXISTS number_table_field()"
    execute "DROP FUNCTION IF EXISTS bump_workspace_version(workspace uuid)"
    execute "DROP FUNCTION IF EXISTS block_page_id(block_id uuid, block_type text, parent uuid)"
  end
end
