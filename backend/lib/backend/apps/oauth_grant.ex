defmodule Backend.Apps.OAuthGrant do
  @moduledoc """
  A workspace user's OAuth authorization granting an external app client access to call an app's
  `public` functions as that user (`Backend.Apps.OAuth`).
  """
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "app_oauth_grants" do
    field :code_hash, :binary
    field :code_challenge, :string
    field :redirect_uri, :string
    field :code_expires_at, :utc_datetime_usec
    field :last_used_at, :utc_datetime_usec
    field :revoked_at, :utc_datetime_usec

    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :app_block, Backend.Blocks.Block
    belongs_to :client, Backend.Apps.OAuthClient
    belongs_to :user, Backend.Accounts.WorkspaceUser

    timestamps(type: :utc_datetime_usec)
  end
end
