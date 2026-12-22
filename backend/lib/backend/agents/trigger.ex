defmodule Backend.Agents.Trigger do
  @moduledoc """
  An automated trigger that wakes an agent up into a new team session when a workspace event
  occurs (e.g. a new row is added to a Bugs table, or a field changes to a matching value).
  Triggered runs have no human prompter and execute strictly with the agent's own shared/group
  permissions.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @kinds ~w(table_row_created table_row_updated)

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "agent_triggers" do
    field :kind, :string
    field :match_value, :string
    field :prompt_template, :string, default: ""
    field :enabled, :boolean, default: true
    field :ignore_agents, :boolean, default: true

    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :agent, Backend.Agents.Agent
    belongs_to :table, Backend.Blocks.Block
    belongs_to :field, Backend.Tables.Field
    belongs_to :creator, Backend.Accounts.WorkspaceUser, foreign_key: :created_by

    timestamps(type: :utc_datetime_usec)
  end

  def kinds, do: @kinds

  def changeset(trigger, attrs) do
    trigger
    |> cast(attrs, [
      :kind,
      :table_id,
      :field_id,
      :match_value,
      :prompt_template,
      :enabled,
      :ignore_agents
    ])
    |> validate_required([:kind, :table_id])
    |> validate_inclusion(:kind, @kinds)
    |> validate_length(:match_value, max: 200)
    |> validate_length(:prompt_template, max: 4_000)
  end
end
