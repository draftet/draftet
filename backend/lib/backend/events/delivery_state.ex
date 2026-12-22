defmodule Backend.Events.DeliveryState do
  use Ecto.Schema

  @primary_key false
  @foreign_key_type :binary_id
  schema "workspace_delivery_states" do
    field :last_sequence, :integer, default: 0
    field :last_dispatched_sequence, :integer, default: 0
    field :owner_id, Ecto.UUID
    field :owner_epoch, :integer, default: 0
    field :lease_expires_at, :utc_datetime_usec

    belongs_to :workspace, Backend.Workspaces.Workspace, primary_key: true

    timestamps(type: :utc_datetime_usec)
  end
end
