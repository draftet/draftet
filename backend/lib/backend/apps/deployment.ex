defmodule Backend.Apps.Deployment do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "app_deployments" do
    field :version, :integer
    field :source, :string, default: "cli"
    field :note, :string
    field :functions_blob_hash, :string
    field :functions_bytes, :integer, default: 0
    field :ui_blob_hashes, :map, default: %{}
    field :ui_bytes, :integer, default: 0
    field :tables, {:array, :map}, default: []
    field :exported_functions, :map, default: %{}
    field :status, :string, default: "active"
    field :error, :string
    field :pending_index_ids, {:array, :binary_id}, default: []
    field :pending_cleanup, :map, default: %{}
    field :activated_at, :utc_datetime_usec

    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :app_block, Backend.Blocks.Block
    belongs_to :deployer, Backend.Accounts.WorkspaceUser, foreign_key: :deployed_by

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(deployment, attrs) do
    deployment
    |> cast(attrs, [
      :workspace_id,
      :app_block_id,
      :version,
      :deployed_by,
      :source,
      :note,
      :functions_blob_hash,
      :functions_bytes,
      :ui_blob_hashes,
      :ui_bytes,
      :tables,
      :exported_functions,
      :status,
      :error,
      :pending_index_ids,
      :pending_cleanup,
      :activated_at
    ])
    |> validate_required([:workspace_id, :app_block_id, :version, :source, :status])
    |> validate_inclusion(:status, ["pending", "active", "failed", "superseded"])
  end
end
