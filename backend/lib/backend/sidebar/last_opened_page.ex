defmodule Backend.Sidebar.LastOpenedPage do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  @foreign_key_type :binary_id
  schema "last_opened_pages" do
    field :last_opened_at, :utc_datetime_usec
    field :device_id, :string

    belongs_to :user, Backend.Accounts.WorkspaceUser, primary_key: true
    belongs_to :workspace, Backend.Workspaces.Workspace, primary_key: true
    belongs_to :page, Backend.Blocks.Block, foreign_key: :page_block_id, primary_key: true

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(last_opened_page, attrs) do
    last_opened_page
    |> cast(attrs, [:user_id, :workspace_id, :page_block_id, :last_opened_at, :device_id])
    |> validate_required([:user_id, :workspace_id, :page_block_id, :last_opened_at])
    |> unique_constraint([:user_id, :workspace_id, :page_block_id])
  end
end
