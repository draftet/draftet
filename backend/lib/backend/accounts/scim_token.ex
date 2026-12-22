defmodule Backend.Accounts.ScimToken do
  use Ecto.Schema
  import Ecto.Changeset

  @token_prefix "dk_scim_"
  @rand_bytes 32

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "workspace_scim_tokens" do
    field :name, :string
    field :token_prefix, :string
    field :token_hash, :binary
    field :last_used_at, :utc_datetime_usec
    field :revoked_at, :utc_datetime_usec

    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :created_by, Backend.Accounts.WorkspaceUser

    timestamps(type: :utc_datetime_usec)
  end

  def build(workspace_id, name, created_by_id) do
    raw = @token_prefix <> Base.url_encode64(:crypto.strong_rand_bytes(@rand_bytes), padding: false)
    prefix = String.slice(raw, 0, 16)
    token_hash = hash(raw)

    changeset =
      %__MODULE__{
        workspace_id: workspace_id,
        created_by_id: created_by_id,
        token_prefix: prefix,
        token_hash: token_hash
      }
      |> cast(%{name: name}, [:name])
      |> update_change(:name, &String.trim/1)
      |> validate_required([:workspace_id, :name, :token_prefix, :token_hash])
      |> validate_length(:name, min: 1, max: 80)

    {raw, changeset}
  end

  def hash(raw_token) when is_binary(raw_token) do
    :crypto.hash(:sha256, raw_token)
  end
end
