defmodule Backend.Blocks.Block do
  use Ecto.Schema
  import Ecto.Changeset

  alias Backend.Blocks.Properties

  @types ~w(page table conversation agent table_view database_view image file text heading_1 heading_2 heading_3 heading_4 bullet_list numbered_list todo quote code divider callout html embed app app_embed)

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "blocks" do
    field :type, Ecto.Enum, values: Enum.map(@types, &String.to_atom/1)
    field :alive, :boolean, default: true
    field :children, {:array, :binary_id}, default: []
    field :properties, :map, default: %{}
    field :text_state, :binary, load_in_query: false
    field :text, :string, default: ""
    field :text_spans, {:array, :map}, default: []
    field :text_versions, {:array, :map}, default: [], load_in_query: false
    field :table_row, :boolean, default: false
    field :permission_mode, :string, default: "inherit"
    field :deleted_at, :utc_datetime_usec

    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :space, Backend.Permissions.Space
    belongs_to :parent, __MODULE__, foreign_key: :parent_id
    belongs_to :creator, Backend.Accounts.WorkspaceUser, foreign_key: :created_by
    belongs_to :updater, Backend.Accounts.WorkspaceUser, foreign_key: :updated_by
    belongs_to :deleter, Backend.Accounts.WorkspaceUser, foreign_key: :deleted_by

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(block, attrs) do
    block
    |> cast(attrs, [
      :id,
      :workspace_id,
      :space_id,
      :type,
      :alive,
      :parent_id,
      :children,
      :properties,
      :table_row,
      :permission_mode
    ])
    |> validate_required([:workspace_id, :space_id, :type, :alive, :permission_mode])
    |> validate_inclusion(:permission_mode, ["inherit", "restricted"])
    |> normalize_properties()
  end

  @doc """
  Changes trusted fields directly and casts the rest. Text fields are trusted because they only
  come from `Backend.TextCrdt`.
  """
  def system_changeset(block, attrs) do
    trusted_fields = [
      :id,
      :workspace_id,
      :space_id,
      :parent_id,
      :created_by,
      :updated_by,
      :deleted_at,
      :deleted_by,
      :text_state,
      :text,
      :text_spans,
      :text_versions
    ]

    {trusted, editable} = Map.split(attrs, trusted_fields)

    block
    |> change(trusted)
    |> changeset(editable)
  end

  defp normalize_properties(changeset) do
    type = get_field(changeset, :type)
    if is_nil(type), do: changeset, else: normalize_properties(changeset, type)
  end

  defp normalize_properties(changeset, type) do
    properties =
      if get_change(changeset, :type) && !get_change(changeset, :properties) do
        Properties.defaults(type)
      else
        get_field(changeset, :properties) || %{}
      end

    case Properties.normalize(type, stringify_keys(properties)) do
      {:ok, normalized} ->
        put_change(changeset, :properties, normalized)

      {:error, property_changeset} ->
        add_error(changeset, :properties, "invalid", details: property_changeset.errors)
    end
  end

  defp stringify_keys(nil), do: %{}

  defp stringify_keys(map) when is_map(map) do
    Map.new(map, fn
      {key, value} when is_atom(key) -> {Atom.to_string(key), value}
      {key, value} -> {key, value}
    end)
  end
end
