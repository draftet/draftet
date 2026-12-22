defmodule Backend.Operations.Transaction do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "transactions" do
    field :request_id, Ecto.UUID
    field :device_id, :string
    field :client_transaction_id, Ecto.UUID
    field :client_commit_time_ms, :integer
    field :client_created_at, :utc_datetime_usec
    field :affected_table_ids, {:array, :binary_id}, virtual: true, default: []

    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :actor, Backend.Accounts.WorkspaceUser
    has_many :operations, Backend.Operations.Operation

    timestamps(updated_at: false, type: :utc_datetime_usec)
  end

  def changeset(transaction, attrs) do
    transaction
    |> cast(attrs, [
      :workspace_id,
      :request_id,
      :actor_id,
      :device_id,
      :client_transaction_id,
      :client_commit_time_ms,
      :client_created_at
    ])
    |> validate_required([:workspace_id, :request_id])
    |> unique_constraint([:workspace_id, :actor_id, :device_id, :client_transaction_id],
      name: :transactions_client_idempotency_idx
    )
  end
end
