defmodule Backend.Permissions.Group do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "permission_groups" do
    field :name, :string
    field :description, :string
    field :external_id, :string
    field :scim_managed, :boolean, default: false
    belongs_to :workspace, Backend.Workspaces.Workspace
    has_many :memberships, Backend.Permissions.GroupMembership
    timestamps(type: :utc_datetime_usec)
  end

  def changeset(group, attrs) do
    group
    |> cast(attrs, [:name, :description, :external_id, :scim_managed])
    |> validate_required([:workspace_id, :name])
    |> validate_length(:name, min: 1, max: 80)
    |> validate_length(:external_id, max: 256)
    |> unique_constraint([:workspace_id, :name])
    |> unique_constraint([:workspace_id, :external_id],
      name: :permission_groups_workspace_external_id_index
    )
  end
end
