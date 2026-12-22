defmodule Backend.Emojis.CustomEmoji do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "custom_emojis" do
    field :name, :string

    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :file_asset, Backend.Files.FileAsset
    belongs_to :creator, Backend.Accounts.WorkspaceUser, foreign_key: :created_by

    timestamps(type: :utc_datetime_usec)
  end

  @doc "Names are what's typed between colons: lowercase letters, digits, `_`, `-` and `+`."
  def changeset(emoji, attrs) do
    emoji
    |> cast(attrs, [:name])
    |> update_change(:name, &(&1 |> String.trim() |> String.trim(":") |> String.downcase()))
    |> validate_required([:name])
    |> validate_length(:name, max: 64)
    |> validate_format(:name, ~r/^[a-z0-9_+\-]+$/,
      message: "may only have lowercase letters, digits, _, - and +"
    )
    |> unique_constraint([:workspace_id, :name], error_key: :name, message: "is already taken")
  end
end
