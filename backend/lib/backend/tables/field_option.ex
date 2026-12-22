defmodule Backend.Tables.FieldOption do
  use Ecto.Schema
  import Ecto.Changeset

  @colors ~w(gray brown orange yellow green blue purple pink red)
  @groups ~w(to_do in_progress complete)

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "table_field_options" do
    field :name, :string
    field :color, :string, default: "gray"
    field :rank, :string
    field :group, :string
    field :alive, :boolean, default: true

    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :table, Backend.Blocks.Block
    belongs_to :field, Backend.Tables.Field
    belongs_to :creator, Backend.Accounts.WorkspaceUser, foreign_key: :created_by
    belongs_to :updater, Backend.Accounts.WorkspaceUser, foreign_key: :updated_by

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(option, attrs) do
    option
    |> cast(attrs, [
      :id,
      :workspace_id,
      :table_id,
      :field_id,
      :name,
      :color,
      :rank,
      :group,
      :alive,
      :created_by,
      :updated_by
    ])
    |> validate_required([:workspace_id, :table_id, :field_id, :name, :color, :rank, :alive])
    |> validate_length(:name, min: 1, max: 255)
    |> validate_length(:rank, min: 1, max: 255)
    |> validate_inclusion(:color, @colors)
    |> validate_inclusion(:group, @groups)
  end
end
