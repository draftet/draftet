defmodule Backend.Notifications.DateReminder do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  # Supported offsets in minutes before target_at:
  # 0 (at time), 15 (15m before), 60 (1h before), 1440 (1 day before), 10080 (1 week before)
  @allowed_offsets [0, 15, 60, 1440, 10080]

  schema "date_reminders" do
    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :user, Backend.Accounts.WorkspaceUser
    belongs_to :table, Backend.Blocks.Block

    field :row_id, :binary_id
    field :field_id, :binary_id
    field :target_at, :utc_datetime_usec
    field :offset_minutes, :integer, default: 0
    field :fire_at, :utc_datetime_usec
    field :fired_at, :utc_datetime_usec
    field :cancelled_at, :utc_datetime_usec

    timestamps(type: :utc_datetime_usec)
  end

  def allowed_offsets, do: @allowed_offsets

  def changeset(reminder, attrs) do
    reminder
    |> cast(attrs, [
      :workspace_id,
      :user_id,
      :table_id,
      :row_id,
      :field_id,
      :target_at,
      :offset_minutes,
      :fire_at,
      :fired_at,
      :cancelled_at
    ])
    |> validate_required([
      :workspace_id,
      :user_id,
      :table_id,
      :row_id,
      :field_id,
      :target_at,
      :offset_minutes
    ])
    |> validate_inclusion(:offset_minutes, @allowed_offsets)
    |> compute_fire_at()
    |> unique_constraint([:workspace_id, :user_id, :table_id, :row_id, :field_id],
      name: :date_reminders_user_cell_idx
    )
  end

  defp compute_fire_at(changeset) do
    target_at = get_field(changeset, :target_at)
    offset_minutes = get_field(changeset, :offset_minutes)

    if is_struct(target_at, DateTime) and is_integer(offset_minutes) do
      put_change(changeset, :fire_at, DateTime.add(target_at, -offset_minutes * 60, :second))
    else
      changeset
    end
  end
end
