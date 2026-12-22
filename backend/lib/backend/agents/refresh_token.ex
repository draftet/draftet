defmodule Backend.Agents.RefreshToken do
  @moduledoc """
  A refresh token of a grant, by its hash. Used once (`used_at`), it gives the next one
  (`parent_id`); one used again revokes the grant (`Backend.Agents.OAuth.refresh/1`).
  """
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "agent_refresh_tokens" do
    field :token_hash, :binary
    field :used_at, :utc_datetime_usec

    belongs_to :grant, Backend.Agents.Grant
    belongs_to :parent, __MODULE__

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
