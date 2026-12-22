defmodule Backend.Activities.Entry do
  @moduledoc """
  One entry in a page's update list, grouped from its edit rows (`Backend.Activities.list/2`):
  consecutive edits by one author without a pause. `id` is its newest row, `ended_at` that row's
  last change. `edits` has one item per block, from its value before the entry to after it.
  """

  defstruct [:id, :actor, :started_at, :ended_at, edits: []]

  @type edit :: %{
          block_id: String.t(),
          kind: String.t(),
          value_before: map() | nil,
          value_after: map()
        }

  @type t :: %__MODULE__{
          id: String.t(),
          actor: Backend.Accounts.WorkspaceUser.t() | nil,
          started_at: DateTime.t(),
          ended_at: DateTime.t(),
          edits: [edit()]
        }
end
