defmodule Backend.Repo.Migrations.CreateBlocksAndPages do
  use Ecto.Migration

  def change do
    create table(:blocks, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :type, :block_type, null: false
      add :alive, :boolean, null: false, default: true
      add :parent_id, references(:blocks, type: :uuid, on_delete: :nilify_all)
      add :children, {:array, :uuid}, null: false, default: []
      add :properties, :map, null: false, default: %{}
      add :text_state, :binary
      add :text, :text, null: false, default: ""
      add :text_spans, :map, null: false, default: fragment("'[]'::jsonb")
      add :text_versions, :map, null: false, default: fragment("'[]'::jsonb")
      add :created_by, :uuid
      add :updated_by, :uuid
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false

      add :space_id,
          references(:permission_spaces,
            type: :uuid,
            on_delete: :restrict,
            name: :blocks_team_id_fkey
          ),
          null: false

      add :permission_mode, :text, null: false, default: "inherit"
      add :table_row, :boolean, null: false, default: false
      add :deleted_at, :utc_datetime_usec
      add :deleted_by, references(:workspace_users, type: :uuid, on_delete: :nilify_all)
    end

    create unique_index(:blocks, [:id, :workspace_id, :space_id],
             name: :blocks_id_workspace_space_idx
           )

    execute "CREATE INDEX blocks_properties_gin_idx ON blocks USING gin (properties jsonb_path_ops)",
            "DROP INDEX IF EXISTS blocks_properties_gin_idx"

    execute "CREATE INDEX blocks_table_row_title_trgm_idx ON blocks USING gin (lower(text) gin_trgm_ops) WHERE ((type = 'page'::block_type) AND (alive = true) AND (parent_id IS NOT NULL))",
            "DROP INDEX IF EXISTS blocks_table_row_title_trgm_idx"

    create index(:blocks, [:parent_id],
             name: :blocks_unranked_pages_idx,
             where: "(type = 'page'::block_type) AND alive AND (NOT table_row)"
           )

    create index(:blocks, [:updated_at])

    create index(:blocks, [:workspace_id, :deleted_at],
             name: :blocks_workspace_deleted_idx,
             where: "alive = false"
           )

    create index(:blocks, [:workspace_id, :alive])

    create index(:blocks, [:workspace_id, :parent_id])

    create index(:blocks, [:workspace_id, :space_id])

    create index(:blocks, [:workspace_id, :type])

    execute "ALTER TABLE blocks ADD CONSTRAINT blocks_created_by_fkey FOREIGN KEY (created_by, workspace_id) REFERENCES workspace_users(id, workspace_id) ON DELETE RESTRICT",
            "ALTER TABLE blocks DROP CONSTRAINT blocks_created_by_fkey"

    execute "ALTER TABLE blocks ADD CONSTRAINT blocks_parent_space_fkey FOREIGN KEY (parent_id, workspace_id, space_id) REFERENCES blocks(id, workspace_id, space_id) ON DELETE CASCADE",
            "ALTER TABLE blocks DROP CONSTRAINT blocks_parent_space_fkey"

    execute "ALTER TABLE blocks ADD CONSTRAINT blocks_space_workspace_fkey FOREIGN KEY (space_id, workspace_id) REFERENCES permission_spaces(id, workspace_id) ON DELETE RESTRICT",
            "ALTER TABLE blocks DROP CONSTRAINT blocks_space_workspace_fkey"

    execute "ALTER TABLE blocks ADD CONSTRAINT blocks_updated_by_fkey FOREIGN KEY (updated_by, workspace_id) REFERENCES workspace_users(id, workspace_id) ON DELETE RESTRICT",
            "ALTER TABLE blocks DROP CONSTRAINT blocks_updated_by_fkey"

    create constraint(:blocks, :blocks_children_unique, check: "uuid_array_is_unique(children)")

    create constraint(:blocks, :blocks_no_self_parent,
             check: "((parent_id IS NULL) OR (parent_id <> id))"
           )

    create constraint(:blocks, :blocks_permission_mode_check,
             check: "(permission_mode = ANY (ARRAY['inherit'::text, 'restricted'::text]))"
           )

    create table(:transactions, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :request_id, :uuid, null: false
      add :actor_id, :uuid
      add :client_commit_time_ms, :bigint
      add :inserted_at, :utc_datetime_usec, null: false
      add :device_id, :text
      add :client_transaction_id, :uuid
      add :client_created_at, :utc_datetime_usec
    end

    create unique_index(
             :transactions,
             [:workspace_id, :actor_id, :device_id, :client_transaction_id],
             name: :transactions_client_idempotency_idx
           )

    create index(:transactions, [:workspace_id, :inserted_at])

    create index(:transactions, [:workspace_id, :request_id])

    execute "ALTER TABLE transactions ADD CONSTRAINT transactions_actor_id_fkey FOREIGN KEY (actor_id, workspace_id) REFERENCES workspace_users(id, workspace_id) ON DELETE RESTRICT",
            "ALTER TABLE transactions DROP CONSTRAINT transactions_actor_id_fkey"

    create table(:operations, primary_key: false) do
      add :id, :bigserial, primary_key: true

      add :transaction_id, references(:transactions, type: :uuid, on_delete: :delete_all),
        null: false

      add :index, :integer, null: false
      add :command, :text, null: false
      add :pointer, :map, null: false
      add :path, :map, null: false, default: fragment("'[]'::jsonb")
      add :args, :map, null: false
    end

    create index(:operations, [:command])

    execute "CREATE INDEX operations_pointer_gin_idx ON operations USING gin (pointer jsonb_path_ops)",
            "DROP INDEX IF EXISTS operations_pointer_gin_idx"

    create unique_index(:operations, [:transaction_id, :index])

    create table(:block_versions, primary_key: false) do
      add :block_id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :page_id, :uuid, null: false
      add :sequence, :bigint, null: false
    end

    create index(:block_versions, [:page_id, :sequence])

    create table(:page_versions, primary_key: false) do
      add :page_id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :sequence, :bigint, null: false
    end

    create index(:page_versions, [:workspace_id, :sequence])

    create table(:page_edits, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :page_id, references(:blocks, type: :uuid, on_delete: :delete_all), null: false
      add :block_id, :uuid, null: false
      add :actor_id, :uuid
      add :started_at, :utc_datetime_usec, null: false
      add :changed_at, :utc_datetime_usec, null: false
      add :value_before, :map
      add :value_after, :map, null: false
    end

    create index(:page_edits, [:page_id, :block_id, :changed_at])

    create index(:page_edits, [:page_id, :changed_at])

    create index(:page_edits, [:workspace_id, :changed_at])

    execute "ALTER TABLE page_edits ADD CONSTRAINT page_edits_actor_id_fkey FOREIGN KEY (actor_id, workspace_id) REFERENCES workspace_users(id, workspace_id) ON DELETE RESTRICT",
            "ALTER TABLE page_edits DROP CONSTRAINT page_edits_actor_id_fkey"

    create table(:page_access_losses, primary_key: false) do
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :user_id, :uuid, null: false
      add :page_id, :uuid, null: false
      add :sequence, :bigint, null: false
      add :inserted_at, :utc_datetime_usec, null: false, default: fragment("now()")
    end

    create index(:page_access_losses, [:user_id, :sequence])

    create index(:page_access_losses, [:workspace_id, :inserted_at])

    create table(:branches, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :page_id, references(:blocks, type: :uuid, on_delete: :delete_all), null: false
      add :branch_page_id, references(:blocks, type: :uuid, on_delete: :delete_all), null: false
      add :created_by, references(:workspace_users, type: :uuid, on_delete: :nilify_all)
      add :name, :text, null: false
      add :kind, :text, null: false, default: "manual"
      add :status, :text, null: false, default: "open"
      add :base, :map, null: false
      add :block_ids, :map, null: false
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
      add :client_merge_id, :uuid
    end

    create unique_index(:branches, [:branch_page_id])

    create unique_index(:branches, [:created_by, :client_merge_id],
             where: "client_merge_id IS NOT NULL"
           )

    create index(:branches, [:page_id, :status])

    create constraint(:branches, :branches_kind_check,
             check: "(kind = ANY (ARRAY['manual'::text, 'offline'::text, 'agent'::text]))"
           )

    create constraint(:branches, :branches_status_check,
             check: "(status = ANY (ARRAY['open'::text, 'merged'::text, 'closed'::text]))"
           )

    create table(:sidebar_sections, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :user_id, :uuid, null: false
      add :kind, :text, null: false
      add :title, :text, null: false
      add :rank, :text, null: false
      add :collapsed, :boolean, null: false, default: false
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create index(:sidebar_sections, [:workspace_id, :user_id])

    create unique_index(:sidebar_sections, [:workspace_id, :user_id, :kind])

    execute "ALTER TABLE sidebar_sections ADD CONSTRAINT sidebar_sections_user_id_fkey FOREIGN KEY (user_id, workspace_id) REFERENCES workspace_users(id, workspace_id) ON DELETE RESTRICT",
            "ALTER TABLE sidebar_sections DROP CONSTRAINT sidebar_sections_user_id_fkey"

    create constraint(:sidebar_sections, :sidebar_sections_kind_check,
             check: "(kind = ANY (ARRAY['private'::text, 'favorites'::text]))"
           )

    create table(:sidebar_items, primary_key: false) do
      add :id, :uuid, primary_key: true

      add :section_id, references(:sidebar_sections, type: :uuid, on_delete: :delete_all),
        null: false

      add :page_block_id, references(:blocks, type: :uuid, on_delete: :delete_all), null: false
      add :rank, :text, null: false
      add :added_at, :utc_datetime_usec, null: false
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create unique_index(:sidebar_items, [:section_id, :page_block_id])

    create index(:sidebar_items, [:section_id, :rank])

    create table(:last_opened_pages, primary_key: false) do
      add :user_id, :uuid, null: false
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :page_block_id, references(:blocks, type: :uuid, on_delete: :delete_all), null: false
      add :last_opened_at, :utc_datetime_usec, null: false
      add :device_id, :text
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create index(:last_opened_pages, [:user_id, :workspace_id, :last_opened_at])

    create unique_index(:last_opened_pages, [:user_id, :workspace_id, :page_block_id])

    execute "ALTER TABLE last_opened_pages ADD CONSTRAINT last_opened_pages_user_id_fkey FOREIGN KEY (user_id, workspace_id) REFERENCES workspace_users(id, workspace_id) ON DELETE RESTRICT",
            "ALTER TABLE last_opened_pages DROP CONSTRAINT last_opened_pages_user_id_fkey"

    create table(:file_assets, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :created_by, :uuid
      add :storage_backend, :text, null: false
      add :storage_key, :text, null: false
      add :filename, :text, null: false
      add :content_type, :text, null: false
      add :byte_size, :bigint, null: false
      add :checksum, :text, null: false
      add :status, :text, null: false, default: "ready"
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
      add :space_id, references(:permission_spaces, type: :uuid, on_delete: :nilify_all)
    end

    create unique_index(:file_assets, [:storage_backend, :storage_key])

    create index(:file_assets, [:workspace_id, :inserted_at])

    create index(:file_assets, [:workspace_id, :space_id])

    execute "ALTER TABLE file_assets ADD CONSTRAINT file_assets_created_by_fkey FOREIGN KEY (created_by, workspace_id) REFERENCES workspace_users(id, workspace_id) ON DELETE RESTRICT",
            "ALTER TABLE file_assets DROP CONSTRAINT file_assets_created_by_fkey"

    create constraint(:file_assets, :file_assets_byte_size_check, check: "(byte_size >= 0)")

    create constraint(:file_assets, :file_assets_status_check,
             check: "(status = ANY (ARRAY['pending'::text, 'ready'::text]))"
           )

    create table(:custom_emojis, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :name, :text, null: false
      add :file_asset_id, references(:file_assets, type: :uuid, on_delete: :restrict), null: false
      add :created_by, references(:workspace_users, type: :uuid, on_delete: :nilify_all)
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create index(:custom_emojis, [:file_asset_id])

    create unique_index(:custom_emojis, [:workspace_id, :name])

    create table(:search_documents, primary_key: false) do
      add :id, :text, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :space_id, :uuid, null: false
      add :resource_id, :uuid, null: false
      add :permission_root_id, :uuid
      add :app_ancestor_id, :uuid
      add :ancestor_ids, {:array, :uuid}, null: false, default: []
      add :kind, :text, null: false
      add :entity_id, :uuid, null: false
      add :title, :text, null: false, default: ""
      add :body, :text, null: false, default: ""
      add :content_hash, :text, null: false
      add :metadata, :map, null: false, default: %{}
      add :doc_updated_at, :utc_datetime_usec, null: false
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    execute "ALTER TABLE search_documents ADD COLUMN search_tsv tsvector GENERATED ALWAYS AS ((setweight(to_tsvector('simple'::regconfig, COALESCE(title, ''::text)), 'A'::\"char\") || setweight(to_tsvector('simple'::regconfig, COALESCE(body, ''::text)), 'B'::\"char\"))) STORED",
            "ALTER TABLE search_documents DROP COLUMN search_tsv"

    execute "CREATE INDEX search_documents_ancestor_ids_gin_idx ON search_documents USING gin (ancestor_ids)",
            "DROP INDEX IF EXISTS search_documents_ancestor_ids_gin_idx"

    execute "CREATE INDEX search_documents_title_trgm_gin_idx ON search_documents USING gin (title gin_trgm_ops)",
            "DROP INDEX IF EXISTS search_documents_title_trgm_gin_idx"

    create index(:search_documents, [:workspace_id, :kind])

    create index(:search_documents, [:workspace_id, :resource_id])

    create index(:search_documents, [:workspace_id, :space_id])

    create index(:search_documents, [:workspace_id, :updated_at])

    execute "CREATE INDEX search_documents_workspace_tsv_gin_idx ON search_documents USING gin (workspace_id, search_tsv)",
            "DROP INDEX IF EXISTS search_documents_workspace_tsv_gin_idx"
  end
end
