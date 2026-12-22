defmodule Backend.Usage.WorkspaceUsage do
  @moduledoc "Materialized per-workspace size breakdown (reconciled hourly and on demand)."
  use Ecto.Schema

  @primary_key {:workspace_id, :binary_id, autogenerate: false}
  @foreign_key_type :binary_id

  schema "workspace_usage" do
    field :db_bytes, :integer, default: 0
    field :pages_bytes, :integer, default: 0
    field :tables_bytes, :integer, default: 0
    field :apps_bytes, :integer, default: 0
    field :messages_bytes, :integer, default: 0
    field :history_bytes, :integer, default: 0
    field :agents_bytes, :integer, default: 0
    field :deleted_bytes, :integer, default: 0
    field :file_bytes, :integer, default: 0
    field :top_shared_resources, {:array, :map}, default: []
    field :reconciled_sequence, :integer, default: 0
    field :reconciled_at, :utc_datetime_usec

    belongs_to :workspace, Backend.Workspaces.Workspace, define_field: false

    timestamps(type: :utc_datetime_usec)
  end
end
