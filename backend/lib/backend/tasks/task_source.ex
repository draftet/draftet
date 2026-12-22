defmodule Backend.Tasks.TaskSource do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "task_sources" do
    field :alive, :boolean, default: true

    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :table, Backend.Blocks.Block
    belongs_to :status_field, Backend.Tables.Field
    belongs_to :assignee_field, Backend.Tables.Field
    belongs_to :due_date_field, Backend.Tables.Field
    belongs_to :parent_field, Backend.Tables.Field
    belongs_to :creator, Backend.Accounts.WorkspaceUser, foreign_key: :created_by
    belongs_to :updater, Backend.Accounts.WorkspaceUser, foreign_key: :updated_by

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(source, attrs) do
    source
    |> cast(attrs, [
      :id,
      :workspace_id,
      :table_id,
      :status_field_id,
      :assignee_field_id,
      :due_date_field_id,
      :parent_field_id,
      :alive,
      :created_by,
      :updated_by
    ])
    |> validate_required([
      :workspace_id,
      :table_id,
      :status_field_id,
      :assignee_field_id,
      :alive
    ])
    |> unique_constraint(:table_id, name: :task_sources_one_live_source_per_table_idx)
  end
end
