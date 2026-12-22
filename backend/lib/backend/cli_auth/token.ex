defmodule Backend.CliAuth.Token do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "cli_tokens" do
    field :label, :string
    field :token_prefix, :string
    field :token_hash, :string
    field :last_used_at, :utc_datetime_usec
    field :revoked_at, :utc_datetime_usec

    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :workspace_user, Backend.Accounts.WorkspaceUser

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(token, attrs) do
    token
    |> cast(attrs, [
      :workspace_id,
      :workspace_user_id,
      :label,
      :token_prefix,
      :token_hash,
      :last_used_at,
      :revoked_at
    ])
    |> validate_required([
      :workspace_id,
      :workspace_user_id,
      :label,
      :token_prefix,
      :token_hash
    ])
    |> validate_length(:label, min: 1, max: 120)
    |> unique_constraint(:token_hash)
  end
end
