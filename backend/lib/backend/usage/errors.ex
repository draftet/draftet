defmodule Backend.Usage.QuotaExceededError do
  @moduledoc """
  Raised when a write operation would exceed a workspace or personal-space storage quota.
  """
  defexception [:code, :message, :used_bytes, :limit_bytes]
end

defmodule Backend.Usage.WorkspaceStateError do
  @moduledoc """
  Raised when a write (or access) is blocked because the workspace is `read_only` or `suspended`.
  """
  defexception [:state, :message]
end
