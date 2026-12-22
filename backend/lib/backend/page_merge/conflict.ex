defmodule Backend.PageMerge.Conflict do
  @moduledoc """
  A change both sides of a merge made differently, with the block's value for `field` in each
  version. A `:place` value is `%{"parent_id", "after"}`, the parent and the sibling the block
  follows (`nil`: first, or not in the list).
  """

  @type field :: :type | :alive | :place | :text | {:property, String.t()}

  @type t :: %__MODULE__{
          block_id: String.t(),
          field: field(),
          base: term(),
          main: term(),
          branch: term()
        }

  @enforce_keys [:block_id, :field]
  defstruct [:block_id, :field, :base, :main, :branch]
end
