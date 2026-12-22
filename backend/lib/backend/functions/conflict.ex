defmodule Backend.Functions.Conflict do
  @moduledoc """
  A mutation's writes can't be made over what it reads now: something it read changed since
  it started. It runs again (`Backend.Functions`).
  """
  defexception message: "What the mutation read changed"
end
