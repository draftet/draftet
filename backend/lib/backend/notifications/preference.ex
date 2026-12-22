defmodule Backend.Notifications.Preference do
  use Ecto.Schema
  import Ecto.Changeset

  alias Backend.Notifications.Notification

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @push_modes ~w(smart always off)
  @hhmm_regex ~r/^(?:[01]\d|2[0-3]):[0-5]\d$/

  schema "notification_preferences" do
    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :user, Backend.Accounts.WorkspaceUser

    field :push_mode, :string, default: "smart"
    field :quiet_hours_enabled, :boolean, default: false
    field :quiet_hours_start, :string, default: "22:00"
    field :quiet_hours_end, :string, default: "08:00"
    field :timezone, :string, default: "UTC"
    field :channels, :map, default: %{}

    timestamps(type: :utc_datetime_usec)
  end

  def push_modes, do: @push_modes

  def default_channels do
    Map.new(Notification.kinds(), fn kind ->
      {kind, %{"inbox" => true, "push" => true}}
    end)
  end

  def merged_channels(nil), do: default_channels()

  def merged_channels(%__MODULE__{channels: channels}) do
    merged_channels(channels)
  end

  def merged_channels(channels) when is_map(channels) do
    Map.new(default_channels(), fn {kind, defaults} ->
      override = Map.get(channels, kind) || %{}

      {kind,
       %{
         "inbox" => Map.get(override, "inbox", defaults["inbox"]) == true,
         "push" => Map.get(override, "push", defaults["push"]) == true
       }}
    end)
  end

  def changeset(pref, attrs) do
    pref
    |> cast(attrs, [
      :workspace_id,
      :user_id,
      :push_mode,
      :quiet_hours_enabled,
      :quiet_hours_start,
      :quiet_hours_end,
      :timezone,
      :channels
    ])
    |> validate_required([:workspace_id, :user_id, :push_mode])
    |> validate_inclusion(:push_mode, @push_modes)
    |> validate_format(:quiet_hours_start, @hhmm_regex, message: "must be HH:MM")
    |> validate_format(:quiet_hours_end, @hhmm_regex, message: "must be HH:MM")
    |> validate_length(:timezone, min: 1, max: 64)
    |> normalize_channels()
    |> unique_constraint([:workspace_id, :user_id])
  end

  defp normalize_channels(changeset) do
    case get_change(changeset, :channels) do
      nil ->
        changeset

      channels when is_map(channels) ->
        normalized = merged_channels(channels)
        put_change(changeset, :channels, normalized)

      _ ->
        add_error(changeset, :channels, "must be a map")
    end
  end
end
