defmodule Backend.Workspaces.Color do
  @moduledoc "A named color of a workspace's palette (`Backend.Workspaces.Palette`)."
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "workspace_colors" do
    field :name, :string
    field :color, :string
    field :position, :integer
    field :archived_at, :utc_datetime_usec

    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :creator, Backend.Accounts.WorkspaceUser, foreign_key: :created_by

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(color, attrs) do
    color
    |> cast(attrs, [:name, :color])
    |> update_change(:name, &(&1 && String.trim(&1)))
    |> update_change(:color, &(&1 && String.downcase(&1)))
    |> validate_required([:name, :color])
    |> validate_length(:name, max: 40)
    |> validate_format(:color, ~r/\A#[0-9a-f]{6}\z/, message: "must be a color like #e11d48")
    |> unique_name()
  end

  def archive_changeset(color, archived_at),
    do: color |> change(archived_at: archived_at) |> unique_name()

  defp unique_name(changeset) do
    unique_constraint(changeset, :name,
      name: :workspace_colors_live_name_index,
      message: "is already taken"
    )
  end
end
