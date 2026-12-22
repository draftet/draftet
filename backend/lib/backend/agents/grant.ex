defmodule Backend.Agents.Grant do
  @moduledoc """
  A client allowed to act as an agent: a connection of the agent. Holds the authorization code
  until it is exchanged (`code_hash`, `code_challenge`, `redirect_uri`), then its refresh tokens
  (`Backend.Agents.RefreshToken`). Access tokens name the grant, so revoking it ends them too.
  """
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "agent_grants" do
    field :code_hash, :binary
    field :code_challenge, :string
    field :redirect_uri, :string
    field :code_expires_at, :utc_datetime_usec
    field :last_used_at, :utc_datetime_usec
    field :revoked_at, :utc_datetime_usec

    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :agent, Backend.Agents.Agent
    belongs_to :client, Backend.Agents.OAuthClient
    belongs_to :granter, Backend.Accounts.WorkspaceUser, foreign_key: :granted_by

    timestamps(type: :utc_datetime_usec)
  end
end
