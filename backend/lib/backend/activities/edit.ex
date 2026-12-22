defmodule Backend.Activities.Edit do
  @moduledoc """
  One block's stretch of editing by one author on a page: its content before the first change
  (`nil` when it was created) and after the latest one. See `Backend.Activities`.
  """
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "page_edits" do
    field :block_id, :binary_id
    field :started_at, :utc_datetime_usec
    field :changed_at, :utc_datetime_usec
    field :value_before, :map
    field :value_after, :map

    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :page, Backend.Blocks.Block
    belongs_to :actor, Backend.Accounts.WorkspaceUser
  end
end
