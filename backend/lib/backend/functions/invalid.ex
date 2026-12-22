defmodule Backend.Functions.Invalid do
  @moduledoc """
  A mutation's write can't be made as it is (a relation to a row that doesn't exist, say),
  found once it's written: the mutation fails with `message` (`Backend.Functions`).
  """
  defexception [:message]
end
