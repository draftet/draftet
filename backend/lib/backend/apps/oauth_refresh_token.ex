defmodule Backend.Apps.OAuthRefreshToken do
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "app_oauth_refresh_tokens" do
    field :token_hash, :binary
    field :used_at, :utc_datetime_usec

    belongs_to :grant, Backend.Apps.OAuthGrant
    belongs_to :parent, __MODULE__

    timestamps(type: :utc_datetime_usec)
  end
end
