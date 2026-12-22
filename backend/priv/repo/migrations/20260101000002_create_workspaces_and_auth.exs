defmodule Backend.Repo.Migrations.CreateWorkspacesAndAuth do
  use Ecto.Migration

  def change do
    create table(:workspaces, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :name, :text, null: false
      add :slug, :citext, null: false
      add :history_settings, :map, null: false, default: %{}
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
      add :authentication_policy, :text, null: false, default: "password_or_sso"
      add :theme, :map
      add :limits, :map, null: false, default: %{}
      add :state, :string, null: false, default: "active"
      add :trash_retention_days, :integer, default: 30
    end

    create unique_index(:workspaces, [:slug])

    create constraint(:workspaces, :workspaces_authentication_policy_check,
             check:
               "(authentication_policy = ANY (ARRAY['password_or_sso'::text, 'sso_required'::text]))"
           )

    create constraint(:workspaces, :workspaces_state_check,
             check:
               "((state)::text = ANY ((ARRAY['active'::character varying, 'read_only'::character varying, 'suspended'::character varying])::text[]))"
           )

    create constraint(:workspaces, :workspaces_trash_retention_days_check,
             check:
               "((trash_retention_days IS NULL) OR ((trash_retention_days >= 1) AND (trash_retention_days <= 3650)))"
           )

    create table(:workspace_users, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :name, :text, null: false
      add :email, :citext, null: false
      add :avatar, :text
      add :account_type, :text, null: false, default: "member"
      add :source, :text, null: false, default: "manual"
      add :status, :text, null: false, default: "active"
      add :invited_by_id, :uuid
      add :joined_at, :utc_datetime_usec
      add :confirmed_at, :utc_datetime_usec
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
      add :page_reset_sequence, :bigint, null: false, default: 0
      add :theme, :map
      add :sidebar_layout, :map
      add :external_id, :text
    end

    create unique_index(:workspace_users, [:id, :workspace_id])

    create unique_index(:workspace_users, [:workspace_id, :external_id],
             name: :workspace_users_workspace_external_id_index,
             where: "external_id IS NOT NULL"
           )

    create unique_index(:workspace_users, [:workspace_id, :email])

    create index(:workspace_users, [:workspace_id, :status])

    execute "ALTER TABLE workspace_users ADD CONSTRAINT workspace_users_invited_by_id_fkey FOREIGN KEY (invited_by_id, workspace_id) REFERENCES workspace_users(id, workspace_id) ON DELETE RESTRICT",
            "ALTER TABLE workspace_users DROP CONSTRAINT workspace_users_invited_by_id_fkey"

    create constraint(:workspace_users, :workspace_users_account_type_check,
             check:
               "(account_type = ANY (ARRAY['owner'::text, 'member'::text, 'guest'::text, 'agent'::text, 'app'::text]))"
           )

    create constraint(:workspace_users, :workspace_users_source_check,
             check:
               "(source = ANY (ARRAY['manual'::text, 'invite'::text, 'scim'::text, 'sso'::text]))"
           )

    create constraint(:workspace_users, :workspace_users_status_check,
             check:
               "(status = ANY (ARRAY['invited'::text, 'active'::text, 'suspended'::text, 'removed'::text]))"
           )

    create table(:workspace_versions, primary_key: false) do
      add :workspace_id, :uuid, primary_key: true
      add :version, :bigint, null: false
    end

    create table(:workspace_usage, primary_key: false) do
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all),
        primary_key: true

      add :db_bytes, :bigint, null: false, default: 0
      add :file_bytes, :bigint, null: false, default: 0
      add :pages_bytes, :bigint, null: false, default: 0
      add :tables_bytes, :bigint, null: false, default: 0
      add :apps_bytes, :bigint, null: false, default: 0
      add :messages_bytes, :bigint, null: false, default: 0
      add :history_bytes, :bigint, null: false, default: 0
      add :agents_bytes, :bigint, null: false, default: 0
      add :top_shared_resources, {:array, :map}, null: false, default: []
      add :reconciled_sequence, :bigint, null: false, default: 0
      add :reconciled_at, :utc_datetime_usec
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
      add :deleted_bytes, :bigint, null: false, default: 0
    end

    create table(:workspace_delivery_states, primary_key: false) do
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all),
        primary_key: true

      add :last_sequence, :bigint, null: false, default: 0
      add :last_dispatched_sequence, :bigint, null: false, default: 0
      add :owner_id, :uuid
      add :owner_epoch, :bigint, null: false, default: 0
      add :lease_expires_at, :utc_datetime_usec
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create index(:workspace_delivery_states, [:lease_expires_at])

    create index(:workspace_delivery_states, [:updated_at],
             name: :workspace_delivery_states_pending_index,
             where: "last_dispatched_sequence < last_sequence"
           )

    create constraint(:workspace_delivery_states, :workspace_delivery_checkpoint_within_target,
             check: "(last_dispatched_sequence <= last_sequence)"
           )

    create constraint(:workspace_delivery_states, :workspace_delivery_sequences_nonnegative,
             check: "((last_sequence >= 0) AND (last_dispatched_sequence >= 0))"
           )

    create table(:workspace_events, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :sequence, :bigint
      add :type, :text, null: false
      add :schema_version, :integer, null: false, default: 1
      add :actor_id, :uuid
      add :subject_type, :text
      add :subject_id, :uuid
      add :correlation_id, :uuid
      add :causation_id, :uuid
      add :data, :map, null: false, default: %{}
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create index(:workspace_events, [:subject_type, :subject_id])

    create index(:workspace_events, [:workspace_id, :inserted_at, :id],
             name: :workspace_events_unnumbered_index,
             where: "sequence IS NULL"
           )

    create unique_index(:workspace_events, [:workspace_id, :sequence])

    create index(:workspace_events, [:workspace_id, :type, :sequence])

    execute "ALTER TABLE workspace_events ADD CONSTRAINT workspace_events_actor_id_fkey FOREIGN KEY (actor_id, workspace_id) REFERENCES workspace_users(id, workspace_id) ON DELETE RESTRICT",
            "ALTER TABLE workspace_events DROP CONSTRAINT workspace_events_actor_id_fkey"

    create constraint(:workspace_events, :workspace_events_positive_schema_version,
             check: "(schema_version > 0)"
           )

    create constraint(:workspace_events, :workspace_events_positive_sequence,
             check: "(sequence > 0)"
           )

    create table(:workspace_page_sequences, primary_key: false) do
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all),
        primary_key: true

      add :last_sequence, :bigint, null: false, default: 0
      add :losses_pruned_through, :bigint, null: false, default: 0
      add :access_changes, :bigint, null: false, default: 0
    end

    create table(:workspace_access_changes, primary_key: false) do
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all),
        primary_key: true

      add :number, :bigint, primary_key: true
      add :user_ids, {:array, :uuid}
      add :binding_ids, {:array, :uuid}
    end

    create table(:workspace_oidc_connections, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :name, :text, null: false
      add :status, :text, null: false, default: "draft"
      add :jit_provisioning, :boolean, null: false, default: false
      add :issuer, :text
      add :client_id, :text
      add :encrypted_client_secret, :binary
      add :scopes, {:array, :text}, null: false, default: ["openid", "email", "profile"]
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
      add :last_tested_at, :utc_datetime_usec
      add :last_test_error, :text
      add :last_tested_by_id, references(:workspace_users, type: :uuid, on_delete: :nilify_all)
      add :claim_mappings, :map, null: false, default: %{}
      add :auth_params, :map, null: false, default: %{}
      add :rp_initiated_logout, :boolean, null: false, default: false
      add :end_session_endpoint, :text
      add :sync_profile_on_login, :boolean, null: false, default: true
    end

    create unique_index(:workspace_oidc_connections, [:id, :workspace_id])

    create unique_index(:workspace_oidc_connections, [:workspace_id, :name])

    create index(:workspace_oidc_connections, [:workspace_id, :status])

    create constraint(:workspace_oidc_connections, :workspace_oidc_connections_status_check,
             check: "(status = ANY (ARRAY['draft'::text, 'active'::text, 'disabled'::text]))"
           )

    create table(:authentication_connection_tests, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :token_hash, :binary, null: false

      add :connection_id,
          references(:workspace_oidc_connections, type: :uuid, on_delete: :delete_all),
          null: false

      add :requested_by_id, references(:workspace_users, type: :uuid, on_delete: :delete_all),
        null: false

      add :expires_at, :utc_datetime_usec, null: false
      add :completed_at, :utc_datetime_usec
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create index(:authentication_connection_tests, [:expires_at])

    create unique_index(:authentication_connection_tests, [:token_hash])

    create table(:authentication_rate_limits, primary_key: false) do
      add :key, :binary, primary_key: true
      add :count, :integer, null: false
      add :window_started_at, :utc_datetime_usec, null: false
      add :expires_at, :utc_datetime_usec, null: false
    end

    create index(:authentication_rate_limits, [:expires_at])

    create table(:workspace_auth_identities, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :workspace_user_id, :uuid, null: false
      add :type, :text, null: false
      add :connection_id, :uuid
      add :external_subject, :text, null: false
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create unique_index(:workspace_auth_identities, [:id, :workspace_id])

    execute "CREATE UNIQUE INDEX workspace_auth_identities_workspace_id_type_connection_id_exter ON workspace_auth_identities USING btree (workspace_id, type, connection_id, external_subject) NULLS NOT DISTINCT",
            "DROP INDEX IF EXISTS workspace_auth_identities_workspace_id_type_connection_id_exter"

    execute "CREATE UNIQUE INDEX workspace_auth_identities_workspace_user_id_type_connection_id_ ON workspace_auth_identities USING btree (workspace_user_id, type, connection_id) NULLS NOT DISTINCT",
            "DROP INDEX IF EXISTS workspace_auth_identities_workspace_user_id_type_connection_id_"

    execute "ALTER TABLE workspace_auth_identities ADD CONSTRAINT workspace_auth_identities_connection_workspace_fkey FOREIGN KEY (connection_id, workspace_id) REFERENCES workspace_oidc_connections(id, workspace_id) ON DELETE CASCADE",
            "ALTER TABLE workspace_auth_identities DROP CONSTRAINT workspace_auth_identities_connection_workspace_fkey"

    execute "ALTER TABLE workspace_auth_identities ADD CONSTRAINT workspace_auth_identities_workspace_user_id_fkey FOREIGN KEY (workspace_user_id, workspace_id) REFERENCES workspace_users(id, workspace_id) ON DELETE RESTRICT",
            "ALTER TABLE workspace_auth_identities DROP CONSTRAINT workspace_auth_identities_workspace_user_id_fkey"

    create constraint(:workspace_auth_identities, :workspace_auth_identities_type_check,
             check: "(type = ANY (ARRAY['password'::text, 'oidc'::text]))"
           )

    create table(:workspace_password_credentials, primary_key: false) do
      add :auth_identity_id,
          references(:workspace_auth_identities, type: :uuid, on_delete: :delete_all),
          primary_key: true

      add :hashed_password, :text, null: false
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create table(:workspace_sessions, primary_key: false) do
      add :token, :binary, primary_key: true

      add :workspace_user_id, references(:workspace_users, type: :uuid, on_delete: :delete_all),
        null: false

      add :auth_identity_id,
          references(:workspace_auth_identities, type: :uuid, on_delete: :nilify_all)

      add :expires_at, :utc_datetime_usec, null: false
      add :inserted_at, :utc_datetime_usec, null: false
      add :id, :uuid, null: false, default: fragment("gen_random_uuid()")
      add :user_agent, :text
      add :last_seen_at, :utc_datetime_usec
      add :encrypted_id_token, :binary
      add :oidc_sid, :text
    end

    create index(:workspace_sessions, [:expires_at])

    create unique_index(:workspace_sessions, [:id])

    create index(:workspace_sessions, [:oidc_sid], where: "oidc_sid IS NOT NULL")

    create index(:workspace_sessions, [:workspace_user_id])

    create table(:workspace_login_codes, primary_key: false) do
      add :token, :binary, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :workspace_user_id, :uuid, null: false
      add :auth_identity_id, :uuid, null: false
      add :expires_at, :utc_datetime_usec, null: false
      add :inserted_at, :utc_datetime_usec, null: false
      add :encrypted_id_token, :binary
      add :oidc_sid, :text
    end

    create index(:workspace_login_codes, [:expires_at])

    execute "ALTER TABLE workspace_login_codes ADD CONSTRAINT workspace_login_codes_identity_workspace_fkey FOREIGN KEY (auth_identity_id, workspace_id) REFERENCES workspace_auth_identities(id, workspace_id) ON DELETE CASCADE",
            "ALTER TABLE workspace_login_codes DROP CONSTRAINT workspace_login_codes_identity_workspace_fkey"

    execute "ALTER TABLE workspace_login_codes ADD CONSTRAINT workspace_login_codes_user_workspace_fkey FOREIGN KEY (workspace_user_id, workspace_id) REFERENCES workspace_users(id, workspace_id) ON DELETE CASCADE",
            "ALTER TABLE workspace_login_codes DROP CONSTRAINT workspace_login_codes_user_workspace_fkey"

    create table(:workspace_scim_tokens, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :name, :text, null: false
      add :token_prefix, :text, null: false
      add :token_hash, :binary, null: false
      add :created_by_id, references(:workspace_users, type: :uuid, on_delete: :nilify_all)
      add :last_used_at, :utc_datetime_usec
      add :revoked_at, :utc_datetime_usec
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create unique_index(:workspace_scim_tokens, [:token_hash])

    create index(:workspace_scim_tokens, [:workspace_id])

    create table(:cli_device_codes, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :device_code_hash, :string, null: false
      add :user_code, :string, null: false
      add :label, :string, null: false
      add :status, :string, null: false, default: "pending"
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all)
      add :workspace_user_id, references(:workspace_users, type: :uuid, on_delete: :delete_all)
      add :expires_at, :utc_datetime_usec, null: false
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create unique_index(:cli_device_codes, [:device_code_hash])

    create index(:cli_device_codes, [:expires_at])

    create unique_index(:cli_device_codes, [:user_code])

    create table(:cli_tokens, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false

      add :workspace_user_id, references(:workspace_users, type: :uuid, on_delete: :delete_all),
        null: false

      add :label, :string, null: false
      add :token_prefix, :string, null: false
      add :token_hash, :string, null: false
      add :last_used_at, :utc_datetime_usec
      add :revoked_at, :utc_datetime_usec
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create unique_index(:cli_tokens, [:token_hash])

    create index(:cli_tokens, [:workspace_id])

    create index(:cli_tokens, [:workspace_user_id])

    create table(:oauth_clients, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :name, :text, null: false
      add :redirect_uris, {:array, :text}, null: false
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create table(:live_query_owners, primary_key: false) do
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all),
        primary_key: true

      add :owner_id, :uuid
      add :owner_epoch, :bigint, null: false, default: 0
      add :lease_expires_at, :utc_datetime_usec
      add :node, :text
    end
  end
end
