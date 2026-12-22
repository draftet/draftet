defmodule Backend.Apps.OAuthClient do
  @moduledoc """
  An OAuth 2.1 public client registered on an app page with an explicit list of allowed
  `redirect_uris` (`Backend.Apps.OAuth`).
  """
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "app_oauth_clients" do
    field :name, :string
    field :redirect_uris, {:array, :string}, default: []

    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :app_block, Backend.Blocks.Block
    belongs_to :creator, Backend.Accounts.WorkspaceUser, foreign_key: :created_by

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(client, attrs) do
    client
    |> cast(attrs, [:workspace_id, :app_block_id, :name, :redirect_uris, :created_by])
    |> validate_required([:workspace_id, :app_block_id, :name, :redirect_uris])
    |> validate_length(:name, min: 1, max: 120)
  end
end
