defmodule Backend.Apps.Key do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @kinds ~w(deploy server)

  schema "app_keys" do
    field :name, :string
    field :kind, :string
    field :token_prefix, :string
    field :token_hash, :binary
    field :last_used_at, :utc_datetime_usec
    field :revoked_at, :utc_datetime_usec

    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :app_block, Backend.Blocks.Block
    belongs_to :as_user, Backend.Accounts.WorkspaceUser
    belongs_to :creator, Backend.Accounts.WorkspaceUser, foreign_key: :created_by

    timestamps(type: :utc_datetime_usec)
  end

  def kinds, do: @kinds

  def changeset(key, attrs) do
    key
    |> cast(attrs, [
      :workspace_id,
      :app_block_id,
      :name,
      :kind,
      :token_prefix,
      :token_hash,
      :as_user_id,
      :created_by,
      :last_used_at,
      :revoked_at
    ])
    |> validate_required([:workspace_id, :app_block_id, :name, :kind, :token_prefix, :token_hash])
    |> validate_inclusion(:kind, @kinds)
    |> validate_length(:name, min: 1, max: 120)
  end
end
