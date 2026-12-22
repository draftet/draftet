defmodule Backend.Agents.Event do
  @moduledoc """
  What happened that an agent must act on (`session.created`, `session.prompted`,
  `session.stopped`, `approval.answered`, `session.moved`), numbered per agent and kept until it
  acknowledges it.
  """
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "agent_events" do
    field :sequence, :integer
    field :type, :string
    field :data, :map, default: %{}

    belongs_to :agent, Backend.Agents.Agent
    belongs_to :session, Backend.Agents.Session

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
