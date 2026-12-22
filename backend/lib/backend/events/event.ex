defmodule Backend.Events.Event do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "workspace_events" do
    field :sequence, :integer
    field :type, :string
    field :schema_version, :integer, default: 1
    field :subject_type, :string
    field :subject_id, Ecto.UUID
    field :correlation_id, Ecto.UUID
    field :causation_id, Ecto.UUID
    field :data, :map, default: %{}

    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :actor, Backend.Accounts.WorkspaceUser

    timestamps(updated_at: false, type: :utc_datetime_usec)
  end

  def changeset(event, attrs) do
    event
    |> cast(attrs, [:type, :schema_version, :data])
    |> validate_required([:type, :schema_version, :data])
    |> validate_number(:schema_version, greater_than: 0)
    |> validate_format(:type, ~r/^[a-z][a-z0-9_]*(\.[a-z][a-z0-9_]*)+$/)
  end
end
