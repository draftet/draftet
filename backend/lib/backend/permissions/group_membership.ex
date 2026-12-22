defmodule Backend.Permissions.GroupMembership do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "permission_group_memberships" do
    field :managed_by_connection_id, :binary_id
    field :managed_by_scim, :boolean, default: false

    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :group, Backend.Permissions.Group
    belongs_to :user, Backend.Accounts.WorkspaceUser
    belongs_to :creator, Backend.Accounts.WorkspaceUser, foreign_key: :created_by_id
    timestamps(updated_at: false, type: :utc_datetime_usec)
  end

  def changeset(membership, attrs) do
    membership
    |> cast(attrs, [:managed_by_connection_id, :managed_by_scim])
    |> validate_required([:workspace_id, :group_id, :user_id])
    |> unique_constraint([:workspace_id, :group_id, :user_id])
  end
end
