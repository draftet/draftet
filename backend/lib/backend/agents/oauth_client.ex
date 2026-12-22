defmodule Backend.Agents.OAuthClient do
  @moduledoc "A program that registered to act as agents (RFC 7591): public, with PKCE."
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  schema "oauth_clients" do
    field :name, :string
    field :redirect_uris, {:array, :string}, default: []

    timestamps(type: :utc_datetime_usec)
  end
end
