defmodule Backend.Agents.SessionPage do
  @moduledoc """
  A page a session lets its agent reach beyond its own access: the session's page (and its copy),
  pages people linked in their messages, and pages they allowed when the agent asked. `view` or
  `edit`; only for this session, and only while `granted_by` may still do it too. Never a share.
  """
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "agent_session_pages" do
    field :level, :string

    belongs_to :session, Backend.Agents.Session
    belongs_to :page, Backend.Blocks.Block
    belongs_to :granter, Backend.Accounts.WorkspaceUser, foreign_key: :granted_by

    timestamps(type: :utc_datetime_usec)
  end
end
