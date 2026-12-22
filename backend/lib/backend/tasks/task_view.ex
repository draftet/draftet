defmodule Backend.Tasks.TaskView do
  use Ecto.Schema
  import Ecto.Changeset

  @layouts ~w(list board)
  @assignees ~w(any me unassigned specific)
  @status_groups ~w(to_do in_progress complete)
  @due_filters ~w(any overdue today next_7_days has_due no_due)
  @subtask_modes ~w(nested flat top_level_only)
  @group_by_modes ~w(none status_group source due_bucket assignee)
  @sort_by_modes ~w(updated_at due_date title status)
  @sort_dirs ~w(asc desc)

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "task_views" do
    field :name, :string
    field :icon, :string
    field :position, :integer, default: 0
    field :layout, :string, default: "list"
    field :config, :map, default: %{}

    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :user, Backend.Accounts.WorkspaceUser

    timestamps(type: :utc_datetime_usec)
  end

  def layouts, do: @layouts

  def default_config do
    %{
      "sourceIds" => nil,
      "assignee" => "any",
      "assigneeIds" => [],
      "statusGroups" => [],
      "due" => "any",
      "subtasks" => "nested",
      "groupBy" => "none",
      "sortBy" => "updated_at",
      "sortDir" => "desc"
    }
  end

  def normalize_config(raw) when is_map(raw) do
    source_ids =
      case Map.get(raw, "sourceIds") do
        list when is_list(list) ->
          valid = valid_uuids(list)
          if valid == [], do: nil, else: valid

        _ ->
          nil
      end

    assignee =
      case Map.get(raw, "assignee") do
        val when val in @assignees -> val
        _ -> "any"
      end

    assignee_ids =
      if assignee == "specific" do
        raw |> Map.get("assigneeIds") |> List.wrap() |> valid_uuids()
      else
        []
      end

    status_groups =
      raw
      |> Map.get("statusGroups")
      |> List.wrap()
      |> Enum.filter(&(&1 in @status_groups))
      |> Enum.uniq()

    due =
      case Map.get(raw, "due") do
        val when val in @due_filters -> val
        _ -> "any"
      end

    subtasks =
      case Map.get(raw, "subtasks") do
        val when val in @subtask_modes -> val
        _ -> "nested"
      end

    group_by =
      case Map.get(raw, "groupBy") do
        val when val in @group_by_modes -> val
        _ -> "none"
      end

    sort_by =
      case Map.get(raw, "sortBy") do
        val when val in @sort_by_modes -> val
        _ -> "updated_at"
      end

    sort_dir =
      case Map.get(raw, "sortDir") do
        val when val in @sort_dirs -> val
        _ -> if(sort_by in ["due_date", "title", "status"], do: "asc", else: "desc")
      end

    %{
      "sourceIds" => source_ids,
      "assignee" => assignee,
      "assigneeIds" => assignee_ids,
      "statusGroups" => status_groups,
      "due" => due,
      "subtasks" => subtasks,
      "groupBy" => group_by,
      "sortBy" => sort_by,
      "sortDir" => sort_dir
    }
  end

  def normalize_config(_), do: default_config()

  def changeset(view, attrs) do
    view
    |> cast(attrs, [:workspace_id, :user_id, :name, :icon, :position, :layout, :config])
    |> update_change(:name, &trim_string/1)
    |> update_change(:icon, &blank_to_nil/1)
    |> update_change(:config, &normalize_config/1)
    |> validate_required([:workspace_id, :user_id, :name, :layout])
    |> validate_length(:name, min: 1, max: 80)
    |> validate_inclusion(:layout, @layouts)
  end

  defp trim_string(val) when is_binary(val), do: String.trim(val)
  defp trim_string(val), do: val

  defp blank_to_nil(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: String.slice(trimmed, 0, 32)
  end

  defp blank_to_nil(val), do: val

  defp valid_uuids(list) when is_list(list) do
    list
    |> Enum.reduce([], fn
      id, acc when is_binary(id) ->
        case Ecto.UUID.cast(id) do
          {:ok, uuid} -> [uuid | acc]
          :error -> acc
        end

      _, acc ->
        acc
    end)
    |> Enum.reverse()
    |> Enum.uniq()
  end
end
