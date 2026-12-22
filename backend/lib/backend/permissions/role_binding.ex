defmodule Backend.Permissions.RoleBinding do
  use Ecto.Schema
  import Ecto.Changeset

  @principal_types ~w(user group workspace_members app)
  @scope_types ~w(workspace space resource)

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "permission_role_bindings" do
    field :principal_type, :string
    field :principal_id, :binary_id
    field :scope_type, :string
    field :scope_id, :binary_id
    field :applies_to_children, :boolean, default: true
    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :role, Backend.Permissions.Role
    belongs_to :creator, Backend.Accounts.WorkspaceUser, foreign_key: :created_by_id
    timestamps(type: :utc_datetime_usec)
  end

  def changeset(binding, attrs) do
    binding
    |> cast(attrs, [:applies_to_children])
    |> validate_required([
      :workspace_id,
      :principal_type,
      :principal_id,
      :role_id,
      :scope_type,
      :scope_id,
      :applies_to_children
    ])
    |> validate_inclusion(:principal_type, @principal_types)
    |> validate_inclusion(:scope_type, @scope_types)
    |> unique_constraint(
      [:workspace_id, :principal_type, :principal_id, :role_id, :scope_type, :scope_id],
      name: :permission_role_bindings_identity_idx
    )
  end
end
