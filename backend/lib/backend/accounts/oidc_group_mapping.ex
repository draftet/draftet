defmodule Backend.Accounts.OidcGroupMapping do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "workspace_oidc_group_mappings" do
    field :external_group, :string

    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :connection, Backend.Accounts.OidcConnection
    belongs_to :group, Backend.Permissions.Group

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(mapping, attrs) do
    mapping
    |> cast(attrs, [:external_group, :group_id])
    |> update_change(:external_group, &String.trim/1)
    |> validate_required([:workspace_id, :connection_id, :external_group, :group_id])
    |> validate_length(:external_group, min: 1, max: 256)
    |> unique_constraint([:connection_id, :external_group, :group_id])
    |> foreign_key_constraint(:group_id)
  end
end
