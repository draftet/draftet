defmodule Backend.Permissions.Space do
  use Ecto.Schema
  import Ecto.Changeset

  @kinds ~w(personal shared)

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "permission_spaces" do
    field :name, :string
    field :kind, :string, default: "shared"
    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :owner, Backend.Accounts.WorkspaceUser, foreign_key: :owner_user_id
    timestamps(type: :utc_datetime_usec)
  end

  def changeset(space, attrs) do
    space
    |> cast(attrs, [:name])
    |> validate_required([:workspace_id, :name, :kind])
    |> validate_inclusion(:kind, @kinds)
    |> validate_length(:name, min: 1, max: 120)
    |> validate_owner()
    |> unique_constraint([:workspace_id, :name], name: :permission_spaces_shared_name_idx)
    |> unique_constraint([:workspace_id, :owner_user_id],
      name: :permission_spaces_personal_owner_idx
    )
  end

  def system_changeset(space, attrs) do
    {trusted, editable} = Map.split(attrs, [:workspace_id, :kind, :owner_user_id])

    space
    |> change(trusted)
    |> changeset(editable)
  end

  defp validate_owner(changeset) do
    case {get_field(changeset, :kind), get_field(changeset, :owner_user_id)} do
      {"personal", owner_id} when not is_nil(owner_id) ->
        changeset

      {"shared", nil} ->
        changeset

      {"personal", nil} ->
        add_error(changeset, :owner_user_id, "is required for a personal space")

      {"shared", _owner_id} ->
        add_error(changeset, :owner_user_id, "is only valid for a personal space")

      _ ->
        changeset
    end
  end
end
