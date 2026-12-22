defmodule Backend.Permissions.Role do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "permission_roles" do
    field :name, :string
    field :description, :string
    field :capability_mask, :integer, default: 0
    field :seed_key, :string
    belongs_to :workspace, Backend.Workspaces.Workspace
    timestamps(type: :utc_datetime_usec)
  end

  def changeset(role, attrs) do
    role
    |> cast(attrs, [:name, :description, :capability_mask])
    |> validate_required([:workspace_id, :name, :capability_mask])
    |> validate_length(:name, min: 1, max: 80)
    |> validate_number(:capability_mask, greater_than_or_equal_to: 0)
    |> unique_constraint([:workspace_id, :name])
    |> unique_constraint([:workspace_id, :seed_key])
  end
end
