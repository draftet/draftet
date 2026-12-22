defmodule Backend.Repo.Migrations.CreateAppsAndAgents do
  use Ecto.Migration

  def change do
    create table(:apps, primary_key: false) do
      add :id, references(:workspace_users, type: :uuid, on_delete: :delete_all),
        primary_key: true

      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :block_id, references(:blocks, type: :uuid, on_delete: :delete_all), null: false
      add :created_by, references(:workspace_users, type: :uuid, on_delete: :nilify_all)
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
      add :network_mode, :string, null: false, default: "off"
      add :allowed_origins, {:array, :string}, null: false, default: []
      add :allow_external_images, :boolean, null: false, default: false
      add :deployment_retention_count, :integer
    end

    create unique_index(:apps, [:block_id])

    create index(:apps, [:workspace_id])

    create constraint(:apps, :apps_network_mode_check,
             check:
               "((network_mode)::text = ANY ((ARRAY['off'::character varying, 'allowlist'::character varying, 'unrestricted'::character varying])::text[]))"
           )

    create table(:app_blobs, primary_key: false) do
      add :workspace_id, :uuid, null: false
      add :hash, :string, null: false
      add :byte_size, :integer, null: false, default: 0
      add :last_written_at, :utc_datetime_usec, null: false
    end

    create index(:app_blobs, [:last_written_at])

    create unique_index(:app_blobs, [:workspace_id, :hash])

    create table(:app_deployments, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :app_block_id, references(:blocks, type: :uuid, on_delete: :delete_all), null: false
      add :version, :integer, null: false
      add :deployed_by, references(:workspace_users, type: :uuid, on_delete: :nilify_all)
      add :source, :text, null: false, default: "cli"
      add :note, :text
      add :tables, {:array, :map}, null: false, default: []
      add :exported_functions, :map, null: false, default: %{}
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
      add :status, :text, null: false, default: "active"
      add :error, :text
      add :pending_index_ids, {:array, :uuid}, null: false, default: []
      add :pending_cleanup, :map, null: false, default: %{}
      add :activated_at, :utc_datetime_usec
      add :functions_blob_hash, :string
      add :functions_bytes, :integer, null: false, default: 0
      add :ui_blob_hashes, :map, null: false, default: %{}
      add :ui_bytes, :integer, null: false, default: 0
    end

    create unique_index(:app_deployments, [:app_block_id, :version])

    create index(:app_deployments, [:functions_blob_hash])

    create index(:app_deployments, [:workspace_id, :app_block_id, :inserted_at])

    create constraint(:app_deployments, :app_deployments_status_check,
             check:
               "(status = ANY (ARRAY['pending'::text, 'active'::text, 'failed'::text, 'superseded'::text]))"
           )

    create table(:app_keys, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :app_block_id, references(:blocks, type: :uuid, on_delete: :delete_all), null: false
      add :name, :text, null: false
      add :kind, :text, null: false
      add :token_prefix, :text, null: false
      add :token_hash, :binary, null: false
      add :as_user_id, references(:workspace_users, type: :uuid, on_delete: :nilify_all)
      add :created_by, references(:workspace_users, type: :uuid, on_delete: :nilify_all)
      add :last_used_at, :utc_datetime_usec
      add :revoked_at, :utc_datetime_usec
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create unique_index(:app_keys, [:token_hash])

    create index(:app_keys, [:workspace_id, :app_block_id])

    create constraint(:app_keys, :app_keys_kind_check,
             check: "(kind = ANY (ARRAY['deploy'::text, 'server'::text]))"
           )

    create table(:app_oauth_clients, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :app_block_id, references(:blocks, type: :uuid, on_delete: :delete_all), null: false
      add :name, :text, null: false
      add :redirect_uris, {:array, :text}, null: false, default: []
      add :created_by, references(:workspace_users, type: :uuid, on_delete: :nilify_all)
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create index(:app_oauth_clients, [:app_block_id])

    create table(:app_oauth_grants, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :app_block_id, references(:blocks, type: :uuid, on_delete: :delete_all), null: false

      add :client_id, references(:app_oauth_clients, type: :uuid, on_delete: :delete_all),
        null: false

      add :user_id, references(:workspace_users, type: :uuid, on_delete: :delete_all), null: false
      add :code_hash, :binary
      add :code_challenge, :text
      add :redirect_uri, :text
      add :code_expires_at, :utc_datetime_usec
      add :last_used_at, :utc_datetime_usec
      add :revoked_at, :utc_datetime_usec
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create index(:app_oauth_grants, [:app_block_id])

    create unique_index(:app_oauth_grants, [:code_hash], where: "code_hash IS NOT NULL")

    create index(:app_oauth_grants, [:user_id])

    create table(:app_oauth_refresh_tokens, primary_key: false) do
      add :id, :uuid, primary_key: true

      add :grant_id, references(:app_oauth_grants, type: :uuid, on_delete: :delete_all),
        null: false

      add :parent_id, references(:app_oauth_refresh_tokens, type: :uuid, on_delete: :nilify_all)
      add :token_hash, :binary, null: false
      add :used_at, :utc_datetime_usec
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create index(:app_oauth_refresh_tokens, [:grant_id])

    create unique_index(:app_oauth_refresh_tokens, [:token_hash])

    create table(:function_requests, primary_key: false) do
      add :user_id, references(:workspace_users, type: :uuid, on_delete: :delete_all),
        primary_key: true

      add :request_id, :uuid, primary_key: true
      add :result, :map
      add :inserted_at, :utc_datetime_usec, null: false, default: fragment("now()")
    end

    create index(:function_requests, [:inserted_at])

    create table(:agents, primary_key: false) do
      add :id, references(:workspace_users, type: :uuid, on_delete: :delete_all),
        primary_key: true

      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :block_id, references(:blocks, type: :uuid, on_delete: :delete_all), null: false
      add :description, :text, null: false, default: ""
      add :created_by, references(:workspace_users, type: :uuid, on_delete: :nilify_all)
      add :last_event_sequence, :bigint, null: false, default: 0
      add :acked_event_sequence, :bigint, null: false, default: 0
      add :connection_id, :text
      add :connected_at, :utc_datetime_usec
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
      add :access_mode, :text, null: false, default: "shared"
      add :owner_id, references(:workspace_users, type: :uuid, on_delete: :nilify_all)
      add :instructions, :text, null: false, default: ""
    end

    create unique_index(:agents, [:block_id])

    create index(:agents, [:workspace_id])

    create constraint(:agents, :agents_access_mode_check,
             check:
               "(access_mode = ANY (ARRAY['shared'::text, 'owner_read'::text, 'owner_suggest'::text, 'owner_edit'::text]))"
           )

    create table(:agent_triggers, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :agent_id, references(:agents, type: :uuid, on_delete: :delete_all), null: false
      add :kind, :text, null: false
      add :table_id, references(:blocks, type: :uuid, on_delete: :delete_all), null: false
      add :field_id, references(:table_fields, type: :uuid, on_delete: :nilify_all)
      add :match_value, :text
      add :prompt_template, :text, null: false, default: ""
      add :enabled, :boolean, null: false, default: true
      add :created_by, references(:workspace_users, type: :uuid, on_delete: :nilify_all)
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
      add :ignore_agents, :boolean, null: false, default: true
    end

    create index(:agent_triggers, [:agent_id])

    create index(:agent_triggers, [:table_id, :kind, :enabled])

    create constraint(:agent_triggers, :agent_triggers_kind_check,
             check: "(kind = ANY (ARRAY['table_row_created'::text, 'table_row_updated'::text]))"
           )

    create table(:agent_sessions, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :agent_id, references(:agents, type: :uuid, on_delete: :delete_all), null: false

      add :started_by, references(:workspace_users, type: :uuid, on_delete: :delete_all),
        null: false

      add :page_id, references(:blocks, type: :uuid, on_delete: :nilify_all)
      add :title, :text, null: false, default: ""
      add :state, :text, null: false
      add :turn, :integer, null: false, default: 0
      add :agent_data, :map, null: false, default: %{}
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
      add :visibility, :text, null: false, default: "private"
      add :block_ids, {:array, :uuid}, null: false, default: []
      add :mode, :text, null: false, default: "direct"
      add :branch_id, references(:branches, type: :uuid, on_delete: :nilify_all)
      add :suggested, :boolean, null: false, default: false
      add :turn_by, references(:workspace_users, type: :uuid, on_delete: :nilify_all)
      add :finished_at, :utc_datetime_usec
      add :finished_by, references(:workspace_users, type: :uuid, on_delete: :nilify_all)
      add :trigger_depth, :integer, null: false, default: 0
      add :trigger_id, references(:agent_triggers, type: :uuid, on_delete: :nilify_all)
      add :trigger_row_id, :uuid
    end

    create index(:agent_sessions, [:agent_id, :updated_at])

    create index(:agent_sessions, [:branch_id])

    create index(:agent_sessions, [:page_id])

    create index(:agent_sessions, [:trigger_id, :inserted_at])

    create index(:agent_sessions, [:trigger_id, :trigger_row_id])

    create index(:agent_sessions, [:workspace_id, :updated_at])

    create constraint(:agent_sessions, :agent_sessions_state_check,
             check:
               "(state = ANY (ARRAY['pending'::text, 'running'::text, 'waiting'::text, 'idle'::text, 'failed'::text]))"
           )

    create table(:agent_session_pages, primary_key: false) do
      add :id, :uuid, primary_key: true

      add :session_id, references(:agent_sessions, type: :uuid, on_delete: :delete_all),
        null: false

      add :page_id, references(:blocks, type: :uuid, on_delete: :delete_all), null: false
      add :level, :text, null: false

      add :granted_by, references(:workspace_users, type: :uuid, on_delete: :delete_all),
        null: false

      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create unique_index(:agent_session_pages, [:session_id, :page_id])

    create constraint(:agent_session_pages, :agent_session_pages_level_check,
             check: "(level = ANY (ARRAY['view'::text, 'edit'::text]))"
           )

    create table(:agent_session_shares, primary_key: false) do
      add :id, :uuid, primary_key: true

      add :session_id, references(:agent_sessions, type: :uuid, on_delete: :delete_all),
        null: false

      add :principal_type, :text, null: false
      add :principal_id, :uuid, null: false
      add :level, :text, null: false
      add :created_by, references(:workspace_users, type: :uuid, on_delete: :nilify_all)
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create index(:agent_session_shares, [:principal_type, :principal_id])

    create unique_index(:agent_session_shares, [:session_id, :principal_type, :principal_id],
             name: :agent_session_shares_session_id_principal_type_principal_id_ind
           )

    create constraint(:agent_session_shares, :agent_session_shares_level_check,
             check: "(level = ANY (ARRAY['view'::text, 'interact'::text, 'full'::text]))"
           )

    create constraint(:agent_session_shares, :agent_session_shares_principal_type_check,
             check: "(principal_type = ANY (ARRAY['user'::text, 'group'::text]))"
           )

    create table(:agent_activities, primary_key: false) do
      add :id, :uuid, primary_key: true

      add :session_id, references(:agent_sessions, type: :uuid, on_delete: :delete_all),
        null: false

      add :position, :integer, null: false
      add :turn, :integer, null: false
      add :kind, :text, null: false
      add :status, :text, null: false
      add :data, :map, null: false, default: %{}
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    execute "CREATE UNIQUE INDEX agent_activities_session_id_position_index ON agent_activities USING btree (session_id, \"position\")",
            "DROP INDEX IF EXISTS agent_activities_session_id_position_index"

    create index(:agent_activities, [:session_id],
             name: :agent_activities_waiting_messages_index,
             where: "(kind = 'user_message'::text) AND (status = 'pending'::text)"
           )

    create table(:agent_events, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :agent_id, references(:agents, type: :uuid, on_delete: :delete_all), null: false
      add :sequence, :bigint, null: false
      add :type, :text, null: false
      add :session_id, references(:agent_sessions, type: :uuid, on_delete: :delete_all)
      add :data, :map, null: false, default: %{}
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create unique_index(:agent_events, [:agent_id, :sequence])

    create table(:agent_grants, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :agent_id, references(:agents, type: :uuid, on_delete: :delete_all), null: false
      add :client_id, references(:oauth_clients, type: :uuid, on_delete: :delete_all), null: false
      add :granted_by, references(:workspace_users, type: :uuid, on_delete: :nilify_all)
      add :code_hash, :binary
      add :code_challenge, :text
      add :redirect_uri, :text
      add :code_expires_at, :utc_datetime_usec
      add :last_used_at, :utc_datetime_usec
      add :revoked_at, :utc_datetime_usec
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create index(:agent_grants, [:agent_id])

    create unique_index(:agent_grants, [:code_hash])

    create table(:agent_refresh_tokens, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :grant_id, references(:agent_grants, type: :uuid, on_delete: :delete_all), null: false
      add :parent_id, references(:agent_refresh_tokens, type: :uuid, on_delete: :nilify_all)
      add :token_hash, :binary, null: false
      add :used_at, :utc_datetime_usec
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create index(:agent_refresh_tokens, [:grant_id])

    create index(:agent_refresh_tokens, [:parent_id])

    create unique_index(:agent_refresh_tokens, [:token_hash])
  end
end
