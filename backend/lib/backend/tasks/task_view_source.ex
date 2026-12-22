defmodule Backend.Tasks.TaskViewSource do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "task_view_sources" do
    field :alive, :boolean, default: true

    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :user, Backend.Accounts.WorkspaceUser
    belongs_to :task_source, Backend.Tasks.TaskSource
    belongs_to :creator, Backend.Accounts.WorkspaceUser, foreign_key: :created_by
    belongs_to :updater, Backend.Accounts.WorkspaceUser, foreign_key: :updated_by

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(source, attrs) do
    source
    |> cast(attrs, [
      :id,
      :workspace_id,
      :user_id,
      :task_source_id,
      :alive,
      :created_by,
      :updated_by
    ])
    |> validate_required([:id, :workspace_id, :user_id, :task_source_id, :alive])
    |> foreign_key_constraint(:workspace_id)
    |> foreign_key_constraint(:user_id)
    |> foreign_key_constraint(:task_source_id)
    |> unique_constraint(:task_source_id, name: :task_view_sources_one_live_membership_idx)
  end
end
