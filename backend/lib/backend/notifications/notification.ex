defmodule Backend.Notifications.Notification do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @kinds ~w(
    message_mention
    thread_reply
    page_mention
    task_assigned
    date_reminder
    offline_conflict
    resource_shared
    agent_session
  )

  @resource_types ~w(message page table_row branch agent_session conversation)

  schema "notifications" do
    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :recipient, Backend.Accounts.WorkspaceUser
    belongs_to :actor, Backend.Accounts.WorkspaceUser

    field :kind, :string
    field :resource_type, :string
    field :resource_id, :binary_id
    field :target_url, :string
    field :title, :string
    field :body, :string, default: ""
    field :metadata, :map, default: %{}
    field :dedupe_key, :string

    field :read_at, :utc_datetime_usec
    field :archived_at, :utc_datetime_usec
    field :snoozed_until, :utc_datetime_usec
    field :pushed_at, :utc_datetime_usec

    timestamps(type: :utc_datetime_usec)
  end

  def kinds, do: @kinds
  def resource_types, do: @resource_types

  def changeset(notification, attrs) do
    notification
    |> cast(attrs, [
      :workspace_id,
      :recipient_id,
      :actor_id,
      :kind,
      :resource_type,
      :resource_id,
      :target_url,
      :title,
      :body,
      :metadata,
      :dedupe_key,
      :read_at,
      :archived_at,
      :snoozed_until,
      :pushed_at
    ])
    |> validate_required([
      :workspace_id,
      :recipient_id,
      :kind,
      :resource_type,
      :resource_id,
      :target_url,
      :title
    ])
    |> validate_inclusion(:kind, @kinds)
    |> validate_inclusion(:resource_type, @resource_types)
    |> validate_length(:title, max: 240)
    |> validate_length(:body, max: 1000)
    |> validate_length(:target_url, max: 512)
    |> unique_constraint([:workspace_id, :recipient_id, :dedupe_key],
      name: :notifications_dedupe_idx
    )
  end
end
