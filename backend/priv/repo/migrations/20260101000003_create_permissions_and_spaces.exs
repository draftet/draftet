defmodule Backend.Repo.Migrations.CreatePermissionsAndSpaces do
  use Ecto.Migration

  def change do
    create table(:permission_spaces, primary_key: false) do
      add :id, :uuid, primary_key: true

      add :workspace_id,
          references(:workspaces,
            type: :uuid,
            on_delete: :delete_all,
            name: :permission_teams_workspace_id_fkey
          ),
          null: false

      add :name, :text, null: false
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
      add :kind, :text, null: false, default: "shared"
      add :owner_user_id, :uuid
    end

    create unique_index(:permission_spaces, [:id, :workspace_id],
             name: :permission_spaces_id_workspace_idx
           )

    create unique_index(:permission_spaces, [:workspace_id, :owner_user_id],
             name: :permission_spaces_personal_owner_idx,
             where: "kind = 'personal'::text"
           )

    create unique_index(:permission_spaces, [:workspace_id, :name],
             name: :permission_spaces_shared_name_idx,
             where: "kind = 'shared'::text"
           )

    execute "ALTER TABLE permission_spaces ADD CONSTRAINT permission_spaces_owner_user_id_fkey FOREIGN KEY (owner_user_id, workspace_id) REFERENCES workspace_users(id, workspace_id) ON DELETE RESTRICT",
            "ALTER TABLE permission_spaces DROP CONSTRAINT permission_spaces_owner_user_id_fkey"

    create constraint(:permission_spaces, :permission_spaces_kind_check,
             check: "(kind = ANY (ARRAY['personal'::text, 'shared'::text]))"
           )

    create constraint(:permission_spaces, :permission_spaces_owner_check,
             check:
               "(((kind = 'personal'::text) AND (owner_user_id IS NOT NULL)) OR ((kind = 'shared'::text) AND (owner_user_id IS NULL)))"
           )

    create table(:workspace_space_usage, primary_key: false) do
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all),
        primary_key: true

      add :space_id, references(:permission_spaces, type: :uuid, on_delete: :delete_all),
        primary_key: true

      add :db_bytes, :bigint, null: false, default: 0
      add :file_bytes, :bigint, null: false, default: 0
      add :pages_bytes, :bigint, null: false, default: 0
      add :tables_bytes, :bigint, null: false, default: 0
      add :apps_bytes, :bigint, null: false, default: 0
      add :messages_bytes, :bigint, null: false, default: 0
      add :updated_at, :utc_datetime_usec, null: false
    end

    create index(:workspace_space_usage, [:workspace_id])

    create table(:permission_roles, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :name, :text, null: false
      add :description, :text
      add :capability_mask, :bigint, null: false, default: 0
      add :seed_key, :text
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create unique_index(:permission_roles, [:workspace_id, :name])

    create unique_index(:permission_roles, [:workspace_id, :seed_key],
             where: "seed_key IS NOT NULL"
           )

    create constraint(:permission_roles, :permission_roles_nonnegative_mask,
             check: "(capability_mask >= 0)"
           )

    create table(:permission_groups, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :name, :text, null: false
      add :description, :text
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
      add :external_id, :text
      add :scim_managed, :boolean, null: false, default: false
    end

    create unique_index(:permission_groups, [:id, :workspace_id])

    create unique_index(:permission_groups, [:workspace_id, :external_id],
             name: :permission_groups_workspace_external_id_index,
             where: "external_id IS NOT NULL"
           )

    create unique_index(:permission_groups, [:workspace_id, :name])

    create table(:permission_group_memberships, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false

      add :group_id, references(:permission_groups, type: :uuid, on_delete: :delete_all),
        null: false

      add :user_id, :uuid, null: false
      add :created_by_id, :uuid
      add :inserted_at, :utc_datetime_usec, null: false

      add :managed_by_connection_id,
          references(:workspace_oidc_connections, type: :uuid, on_delete: :nilify_all)

      add :managed_by_scim, :boolean, null: false, default: false
    end

    create index(:permission_group_memberships, [:managed_by_connection_id])

    create index(:permission_group_memberships, [:user_id, :group_id])

    create unique_index(:permission_group_memberships, [:workspace_id, :group_id, :user_id],
             name: :permission_group_memberships_workspace_id_group_id_user_id_inde
           )

    execute "ALTER TABLE permission_group_memberships ADD CONSTRAINT permission_group_memberships_created_by_id_fkey FOREIGN KEY (created_by_id, workspace_id) REFERENCES workspace_users(id, workspace_id) ON DELETE RESTRICT",
            "ALTER TABLE permission_group_memberships DROP CONSTRAINT permission_group_memberships_created_by_id_fkey"

    execute "ALTER TABLE permission_group_memberships ADD CONSTRAINT permission_group_memberships_user_id_fkey FOREIGN KEY (user_id, workspace_id) REFERENCES workspace_users(id, workspace_id) ON DELETE RESTRICT",
            "ALTER TABLE permission_group_memberships DROP CONSTRAINT permission_group_memberships_user_id_fkey"

    create table(:permission_role_bindings, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false
      add :principal_type, :text, null: false
      add :principal_id, :uuid, null: false
      add :role_id, references(:permission_roles, type: :uuid, on_delete: :restrict), null: false
      add :scope_type, :text, null: false
      add :scope_id, :uuid, null: false
      add :applies_to_children, :boolean, null: false, default: true
      add :created_by_id, :uuid
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create unique_index(
             :permission_role_bindings,
             [:workspace_id, :principal_type, :principal_id, :role_id, :scope_type, :scope_id],
             name: :permission_role_bindings_identity_idx
           )

    create index(:permission_role_bindings, [:workspace_id, :principal_type, :principal_id],
             name: :permission_role_bindings_principal_idx
           )

    create index(:permission_role_bindings, [:workspace_id, :scope_type, :scope_id],
             name: :permission_role_bindings_scope_idx
           )

    execute "ALTER TABLE permission_role_bindings ADD CONSTRAINT permission_role_bindings_created_by_id_fkey FOREIGN KEY (created_by_id, workspace_id) REFERENCES workspace_users(id, workspace_id) ON DELETE RESTRICT",
            "ALTER TABLE permission_role_bindings DROP CONSTRAINT permission_role_bindings_created_by_id_fkey"

    create constraint(:permission_role_bindings, :permission_role_bindings_principal_type_check,
             check:
               "(principal_type = ANY (ARRAY['user'::text, 'group'::text, 'workspace_members'::text, 'app'::text]))"
           )

    create constraint(:permission_role_bindings, :permission_role_bindings_scope_type_check,
             check:
               "(scope_type = ANY (ARRAY['workspace'::text, 'space'::text, 'resource'::text]))"
           )

    create table(:workspace_oidc_group_mappings, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :workspace_id, references(:workspaces, type: :uuid, on_delete: :delete_all), null: false

      add :connection_id,
          references(:workspace_oidc_connections, type: :uuid, on_delete: :delete_all),
          null: false

      add :external_group, :text, null: false

      add :group_id, references(:permission_groups, type: :uuid, on_delete: :delete_all),
        null: false

      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create unique_index(
             :workspace_oidc_group_mappings,
             [:connection_id, :external_group, :group_id],
             name: :workspace_oidc_group_mappings_connection_id_external_group_grou
           )

    create index(:workspace_oidc_group_mappings, [:connection_id])
  end
end
