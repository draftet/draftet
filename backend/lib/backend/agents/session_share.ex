defmodule Backend.Agents.SessionShare do
  @moduledoc """
  A session its owner (`started_by`) shared with a user or group: `view` reads it, `interact`
  also sends messages that wait for the owner to approve them, `full` sends them directly,
  answers approvals, stops and moves it.
  """
  use Ecto.Schema

  @levels ~w(view interact full)
  def levels, do: @levels

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "agent_session_shares" do
    field :principal_type, :string
    field :principal_id, :binary_id
    field :level, :string

    belongs_to :session, Backend.Agents.Session
    belongs_to :creator, Backend.Accounts.WorkspaceUser, foreign_key: :created_by

    timestamps(type: :utc_datetime_usec)
  end
end
