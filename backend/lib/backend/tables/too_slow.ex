defmodule Backend.Tables.TooSlow do
  @moduledoc """
  A read of a table's rows ran past its time limit (`Backend.Repo.with_statement_timeout/3`):
  no index covers it, and it scanned too many rows.
  """
  defexception [:message]
end
