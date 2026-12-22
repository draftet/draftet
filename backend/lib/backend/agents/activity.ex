defmodule Backend.Agents.Activity do
  @moduledoc """
  One item of a session, in order (`position`) and by turn: `user_message`, `assistant_message`,
  `thought`, `tool_call`, `plan`, `approval` or `error`. `status` is `running`, `waiting`,
  `completed`, `failed` or `cancelled`; `data` depends on `kind`.
  """
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: false}
  @foreign_key_type :binary_id
  schema "agent_activities" do
    field :position, :integer
    field :turn, :integer
    field :kind, :string
    field :status, :string
    field :data, :map, default: %{}

    belongs_to :session, Backend.Agents.Session

    timestamps(type: :utc_datetime_usec)
  end
end
