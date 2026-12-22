defmodule Backend.CliAuth.DeviceCode do
  use Ecto.Schema
  import Ecto.Changeset

  @statuses ~w(pending approved denied consumed)

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "cli_device_codes" do
    field :device_code_hash, :string
    field :user_code, :string
    field :label, :string
    field :status, :string, default: "pending"
    field :expires_at, :utc_datetime_usec

    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :workspace_user, Backend.Accounts.WorkspaceUser

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(code, attrs) do
    code
    |> cast(attrs, [
      :device_code_hash,
      :user_code,
      :label,
      :status,
      :workspace_id,
      :workspace_user_id,
      :expires_at
    ])
    |> validate_required([:device_code_hash, :user_code, :label, :status, :expires_at])
    |> validate_inclusion(:status, @statuses)
    |> validate_length(:label, min: 1, max: 120)
    |> unique_constraint(:device_code_hash)
    |> unique_constraint(:user_code)
  end
end
