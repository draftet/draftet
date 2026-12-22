defmodule Backend.Files.FileAsset do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "file_assets" do
    field :storage_backend, :string
    field :storage_key, :string
    field :filename, :string
    field :content_type, :string
    field :byte_size, :integer
    field :checksum, :string
    field :status, :string, default: "ready"

    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :space, Backend.Permissions.Space
    belongs_to :creator, Backend.Accounts.WorkspaceUser, foreign_key: :created_by

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(asset, attrs) do
    asset
    |> cast(attrs, [
      :space_id,
      :storage_backend,
      :storage_key,
      :filename,
      :content_type,
      :byte_size,
      :checksum,
      :status
    ])
    |> validate_required([
      :workspace_id,
      :storage_backend,
      :storage_key,
      :filename,
      :content_type,
      :byte_size,
      :checksum,
      :status
    ])
    |> validate_length(:filename, min: 1, max: 255)
    |> validate_length(:storage_key, min: 1, max: 1024)
    |> validate_number(:byte_size, greater_than_or_equal_to: 0)
    |> validate_inclusion(:status, ~w(pending ready))
    |> unique_constraint([:storage_backend, :storage_key])
  end
end
