defmodule Backend.Usage.WorkspaceSpaceUsage do
  @moduledoc "Materialized per-space (shared and personal) database and file usage."
  use Ecto.Schema

  @primary_key false
  @foreign_key_type :binary_id

  schema "workspace_space_usage" do
    field :workspace_id, :binary_id, primary_key: true
    field :space_id, :binary_id, primary_key: true
    field :db_bytes, :integer, default: 0
    field :file_bytes, :integer, default: 0
    field :pages_bytes, :integer, default: 0
    field :tables_bytes, :integer, default: 0
    field :apps_bytes, :integer, default: 0
    field :messages_bytes, :integer, default: 0
    field :updated_at, :utc_datetime_usec
  end
end
