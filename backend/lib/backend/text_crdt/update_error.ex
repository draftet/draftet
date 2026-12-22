defmodule Backend.TextCrdt.UpdateError do
  @moduledoc """
  A text update or initial text state was rejected. `reason` is one of `Backend.TextCrdt.error()`;
  `:missing_dependencies` means the client must resync the block's text before resending.
  """

  defexception [:block_id, :reason]

  @impl true
  def message(%{block_id: block_id, reason: reason}),
    do: "text update for block #{block_id} rejected: #{reason}"
end
