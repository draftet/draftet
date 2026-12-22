defmodule Backend.Branches.Branch do
  @moduledoc """
  A copy of a page (`branch_page_id`) that is edited on its own and merged back into the
  original (`page_id`). See `Backend.Branches`.

  `base` is the original's blocks when the branch was created or last updated from main
  (`%{original_id => content}`), the common ancestor of both for the three-way merge.
  `block_ids` maps each original block to its copy (`%{original_id => copy_id}`).
  An agent's branch (`kind: "agent"`) holds the changes it suggests in a session. An offline
  branch (`kind: "offline"`) holds a device's offline edits that conflicted; `client_merge_id` is
  the device's id for that merge.
  """
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "branches" do
    field :name, :string
    field :kind, :string, default: "manual"
    field :status, :string, default: "open"
    field :base, :map
    field :block_ids, :map
    field :client_merge_id, :binary_id

    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :page, Backend.Blocks.Block
    belongs_to :branch_page, Backend.Blocks.Block
    belongs_to :creator, Backend.Accounts.WorkspaceUser, foreign_key: :created_by

    timestamps(type: :utc_datetime_usec)
  end
end
