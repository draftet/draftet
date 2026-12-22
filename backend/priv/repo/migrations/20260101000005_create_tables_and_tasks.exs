defmodule Backend.Repo.Migrations.CreateTablesAndTasks do
  use Ecto.Migration

  def change do
    create table(:table_fields, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :table_id, references(:blocks, type: :uuid, on_delete: :delete_all), null: false
      add :name, :text, null: false
      add :type, :table_field_type, null: false
      add :config, :map, null: false, default: %{}
      add :rank, :text, null: false
      add :alive, :boolean, null: false, default: true
      add :created_by, :uuid
      add :updated_by, :uuid
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
      add :config_version, :bigint, null: false, default: 1
      add :number, :integer, null: false
      add :deleted_at, :utc_datetime_usec
      add :deleted_by, references(:workspace_users, type: :uuid, on_delete: :nilify_all)
    end

    execute "CREATE INDEX table_fields_config_gin_idx ON table_fields USING gin (config jsonb_path_ops)",
            "DROP INDEX IF EXISTS table_fields_config_gin_idx"

    create index(:table_fields, [:workspace_id, :table_id, :type, :rank],
             name: :table_fields_live_type_rank_idx,
             where: "alive = true"
           )

    create unique_index(:table_fields, [:table_id],
             name: :table_fields_one_live_created_by_idx,
             where: "(type = 'created_by'::table_field_type) AND (alive = true)"
           )

    create unique_index(:table_fields, [:table_id],
             name: :table_fields_one_live_created_time_idx,
             where: "(type = 'created_time'::table_field_type) AND (alive = true)"
           )

    create unique_index(:table_fields, [:table_id],
             name: :table_fields_one_live_last_edited_time_idx,
             where: "(type = 'last_edited_time'::table_field_type) AND (alive = true)"
           )

    create unique_index(:table_fields, [:table_id],
             name: :table_fields_one_live_title_idx,
             where: "(alive = true) AND (type = 'title'::table_field_type)"
           )

    create unique_index(:table_fields, [:table_id],
             name: :table_fields_one_live_unique_id_idx,
             where: "(type = 'unique_id'::table_field_type) AND (alive = true)"
           )

    create unique_index(:table_fields, [:table_id, :number])

    create index(:table_fields, [:workspace_id, :deleted_at],
             name: :table_fields_workspace_deleted_idx,
             where: "alive = false"
           )

    create index(:table_fields, [:workspace_id, :table_id, :alive])

    create index(:table_fields, [:workspace_id, :table_id, :rank])

    create index(:table_fields, [:workspace_id, :updated_at])

    execute "ALTER TABLE table_fields ADD CONSTRAINT table_fields_created_by_fkey FOREIGN KEY (created_by, workspace_id) REFERENCES workspace_users(id, workspace_id) ON DELETE RESTRICT",
            "ALTER TABLE table_fields DROP CONSTRAINT table_fields_created_by_fkey"

    execute "ALTER TABLE table_fields ADD CONSTRAINT table_fields_updated_by_fkey FOREIGN KEY (updated_by, workspace_id) REFERENCES workspace_users(id, workspace_id) ON DELETE RESTRICT",
            "ALTER TABLE table_fields DROP CONSTRAINT table_fields_updated_by_fkey"

    create constraint(:table_fields, :table_fields_config_object,
             check: "(jsonb_typeof(config) = 'object'::text)"
           )

    create constraint(:table_fields, :table_fields_name_length,
             check: "((char_length(name) >= 1) AND (char_length(name) <= 255))"
           )

    create constraint(:table_fields, :table_fields_rank_length,
             check: "((char_length(rank) >= 1) AND (char_length(rank) <= 255))"
           )

    create constraint(:table_fields, :table_fields_status_default_option_config,
             check:
               "((type <> 'status'::table_field_type) OR ((config ? 'defaultOptionId'::text) AND (jsonb_typeof((config -> 'defaultOptionId'::text)) = 'string'::text) AND ((config ->> 'defaultOptionId'::text) ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'::text)))"
           )

    create table(:table_field_options, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :table_id, references(:blocks, type: :uuid, on_delete: :delete_all), null: false
      add :field_id, references(:table_fields, type: :uuid, on_delete: :delete_all), null: false
      add :name, :text, null: false
      add :color, :text, null: false, default: "gray"
      add :rank, :text, null: false
      add :alive, :boolean, null: false, default: true
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
      add :created_by, :uuid
      add :updated_by, :uuid
      add :group, :text
    end

    create index(:table_field_options, [:workspace_id, :field_id, :alive])

    create index(:table_field_options, [:workspace_id, :field_id, :rank])

    execute "ALTER TABLE table_field_options ADD CONSTRAINT table_field_options_created_by_fkey FOREIGN KEY (created_by, workspace_id) REFERENCES workspace_users(id, workspace_id) ON DELETE RESTRICT",
            "ALTER TABLE table_field_options DROP CONSTRAINT table_field_options_created_by_fkey"

    execute "ALTER TABLE table_field_options ADD CONSTRAINT table_field_options_updated_by_fkey FOREIGN KEY (updated_by, workspace_id) REFERENCES workspace_users(id, workspace_id) ON DELETE RESTRICT",
            "ALTER TABLE table_field_options DROP CONSTRAINT table_field_options_updated_by_fkey"

    create constraint(:table_field_options, :table_field_options_group,
             check:
               "((\"group\" IS NULL) OR (\"group\" = ANY (ARRAY['to_do'::text, 'in_progress'::text, 'complete'::text])))"
           )

    create table(:table_rows, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :table_id, references(:blocks, type: :uuid, on_delete: :delete_all), null: false
      add :rank, :bigint, null: false
      add :number, :bigint, null: false
      add :title, :text, null: false, default: ""
      add :cell_values, :map, null: false, default: %{}
      add :cell_edits, :map, null: false, default: %{}
      add :positions, :map, null: false, default: %{}
      add :restricted, :boolean, null: false, default: false
      add :alive, :boolean, null: false, default: true
      add :created_at, :utc_datetime_usec, null: false
      add :created_by, :uuid
      add :updated_at, :utc_datetime_usec, null: false
      add :updated_by, :uuid
      add :version, :bigint, null: false, default: 1
      add :deleted_at, :utc_datetime_usec
      add :deleted_by, references(:workspace_users, type: :uuid, on_delete: :nilify_all)
    end

    execute "ALTER TABLE table_rows ADD CONSTRAINT table_rows_number_key UNIQUE (table_id, number)",
            "ALTER TABLE table_rows DROP CONSTRAINT table_rows_number_key"

    execute "CREATE INDEX table_rows_cells_idx ON table_rows USING gin (cell_values jsonb_path_ops)",
            "DROP INDEX IF EXISTS table_rows_cells_idx"

    execute "CREATE INDEX table_rows_created_by_idx ON table_rows USING btree (table_id, created_by, id) WHERE alive",
            "DROP INDEX IF EXISTS table_rows_created_by_idx"

    execute "CREATE INDEX table_rows_created_time_idx ON table_rows USING btree (table_id, created_at, id) WHERE alive",
            "DROP INDEX IF EXISTS table_rows_created_time_idx"

    execute "CREATE INDEX table_rows_order_idx ON table_rows USING btree (table_id, rank, id) WHERE alive",
            "DROP INDEX IF EXISTS table_rows_order_idx"

    execute "CREATE INDEX table_rows_positions_idx ON table_rows USING gin (positions) WHERE (positions <> '{}'::jsonb)",
            "DROP INDEX IF EXISTS table_rows_positions_idx"

    execute "CREATE INDEX table_rows_title_trgm_idx ON table_rows USING gin (lower(title) gin_trgm_ops) WHERE alive",
            "DROP INDEX IF EXISTS table_rows_title_trgm_idx"

    create index(:table_rows, [:workspace_id, :deleted_at],
             name: :table_rows_workspace_deleted_idx,
             where: "alive = false"
           )

    create table(:table_row_counts, primary_key: false) do
      add :table_id, :uuid, primary_key: true
      add :row_count, :bigint, null: false
      add :last_field_number, :integer, null: false, default: 0
      add :next_number, :bigint, null: false, default: 1
    end

    create table(:table_changes, primary_key: false) do
      add :id, :bigserial, primary_key: true
      add :table_id, :uuid, null: false
      add :xid, :xid8, null: false, default: fragment("pg_current_xact_id()")
      add :kind, :text, null: false
      add :row_ids, {:array, :uuid}
      add :inserted_at, :timestamptz, null: false, default: fragment("now()")
      add :field_id, :uuid
    end

    create index(:table_changes, [:inserted_at], name: :table_changes_inserted_at_idx)

    create index(:table_changes, [:table_id, :id])

    create index(:table_changes, [:table_id, :xid], name: :table_changes_table_xid_idx)

    create constraint(:table_changes, :table_changes_kind_check,
             check:
               "(kind = ANY (ARRAY['rows'::text, 'meta'::text, 'cells'::text, 'schema'::text, 'positions'::text]))"
           )

    create table(:table_row_indexes, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :table_id, references(:blocks, type: :uuid, on_delete: :delete_all), null: false
      add :name, :text, null: false
      add :field_ids, {:array, :uuid}, null: false
      add :descending, {:array, :boolean}, null: false
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
      add :built, :boolean, null: false, default: false
    end

    create unique_index(:table_row_indexes, [:table_id, :name])

    create table(:table_row_index_entries, primary_key: false) do
      add :index_id, references(:table_row_indexes, type: :uuid, on_delete: :delete_all),
        primary_key: true

      add :value_key, :"text[] COLLATE \"en-x-icu\"", primary_key: true
      add :row_id, :uuid, primary_key: true
    end

    create table(:task_sources, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :table_id, references(:blocks, type: :uuid, on_delete: :delete_all), null: false

      add :status_field_id, references(:table_fields, type: :uuid, on_delete: :restrict),
        null: false

      add :assignee_field_id, references(:table_fields, type: :uuid, on_delete: :restrict),
        null: false

      add :due_date_field_id, references(:table_fields, type: :uuid, on_delete: :restrict)
      add :alive, :boolean, null: false, default: true
      add :created_by, :uuid
      add :updated_by, :uuid
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
      add :parent_field_id, references(:table_fields, type: :uuid, on_delete: :restrict)
    end

    create index(:task_sources, [:assignee_field_id])

    create index(:task_sources, [:due_date_field_id])

    create unique_index(:task_sources, [:workspace_id, :table_id],
             name: :task_sources_one_live_source_per_table_idx,
             where: "alive = true"
           )

    create index(:task_sources, [:parent_field_id])

    create index(:task_sources, [:status_field_id])

    create index(:task_sources, [:workspace_id, :alive])

    execute "ALTER TABLE task_sources ADD CONSTRAINT task_sources_created_by_fkey FOREIGN KEY (created_by, workspace_id) REFERENCES workspace_users(id, workspace_id) ON DELETE RESTRICT",
            "ALTER TABLE task_sources DROP CONSTRAINT task_sources_created_by_fkey"

    execute "ALTER TABLE task_sources ADD CONSTRAINT task_sources_updated_by_fkey FOREIGN KEY (updated_by, workspace_id) REFERENCES workspace_users(id, workspace_id) ON DELETE RESTRICT",
            "ALTER TABLE task_sources DROP CONSTRAINT task_sources_updated_by_fkey"

    create table(:task_view_sources, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :user_id, :uuid, null: false

      add :task_source_id, references(:task_sources, type: :uuid, on_delete: :delete_all),
        null: false

      add :alive, :boolean, null: false, default: true
      add :created_by, :uuid
      add :updated_by, :uuid
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create unique_index(:task_view_sources, [:user_id, :task_source_id],
             name: :task_view_sources_one_live_membership_idx,
             where: "alive = true"
           )

    create index(:task_view_sources, [:task_source_id])

    create index(:task_view_sources, [:workspace_id, :user_id, :alive])

    execute "ALTER TABLE task_view_sources ADD CONSTRAINT task_view_sources_created_by_fkey FOREIGN KEY (created_by, workspace_id) REFERENCES workspace_users(id, workspace_id) ON DELETE RESTRICT",
            "ALTER TABLE task_view_sources DROP CONSTRAINT task_view_sources_created_by_fkey"

    execute "ALTER TABLE task_view_sources ADD CONSTRAINT task_view_sources_updated_by_fkey FOREIGN KEY (updated_by, workspace_id) REFERENCES workspace_users(id, workspace_id) ON DELETE RESTRICT",
            "ALTER TABLE task_view_sources DROP CONSTRAINT task_view_sources_updated_by_fkey"

    execute "ALTER TABLE task_view_sources ADD CONSTRAINT task_view_sources_user_id_fkey FOREIGN KEY (user_id, workspace_id) REFERENCES workspace_users(id, workspace_id) ON DELETE RESTRICT",
            "ALTER TABLE task_view_sources DROP CONSTRAINT task_view_sources_user_id_fkey"

    create table(:task_views, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :user_id, references(:workspace_users, type: :uuid, on_delete: :delete_all), null: false
      add :name, :text, null: false
      add :icon, :text
      add :position, :integer, null: false, default: 0
      add :layout, :text, null: false, default: "list"
      add :config, :map, null: false, default: %{}
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    execute "CREATE INDEX task_views_workspace_id_user_id_position_index ON task_views USING btree (workspace_id, user_id, \"position\")",
            "DROP INDEX IF EXISTS task_views_workspace_id_user_id_position_index"

    execute """
            CREATE VIEW table_row_index_kinds AS
            SELECT id,
              table_id,
              field_ids,
              descending,
              ARRAY(
                SELECT field.type::text AS type
                FROM unnest(row_index.field_ids) WITH ORDINALITY indexed(field_id, "position")
                JOIN table_fields field ON field.id = indexed.field_id
                ORDER BY indexed."position"
              ) AS kinds
            FROM table_row_indexes row_index
            """,
            "DROP VIEW IF EXISTS table_row_index_kinds"
  end
end
