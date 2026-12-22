defmodule Backend.Accounts.LoginCode do
  use Ecto.Schema
  import Ecto.Query

  alias Backend.Accounts.SecretBox

  @ttl_minutes 2
  @primary_key {:token, :binary, autogenerate: false}
  @foreign_key_type :binary_id
  schema "workspace_login_codes" do
    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :workspace_user, Backend.Accounts.WorkspaceUser
    belongs_to :auth_identity, Backend.Accounts.AuthIdentity
    field :encrypted_id_token, :binary
    field :oidc_sid, :string
    field :expires_at, :utc_datetime_usec
    timestamps(updated_at: false, type: :utc_datetime_usec)
  end

  def build(workspace_user, auth_identity, opts \\ []) do
    token = :crypto.strong_rand_bytes(32)
    encoded = Base.url_encode64(token, padding: false)

    encrypted_id_token =
      case Keyword.get(opts, :id_token) do
        id_token when is_binary(id_token) and byte_size(id_token) > 0 ->
          SecretBox.encrypt(id_token)

        _ ->
          nil
      end

    record = %__MODULE__{
      token: :crypto.hash(:sha256, token),
      workspace_id: workspace_user.workspace_id,
      workspace_user_id: workspace_user.id,
      auth_identity_id: auth_identity.id,
      encrypted_id_token: encrypted_id_token,
      oidc_sid: Keyword.get(opts, :oidc_sid),
      expires_at: DateTime.add(DateTime.utc_now(), @ttl_minutes, :minute)
    }

    {encoded, record}
  end

  def consume_query(encoded) do
    with {:ok, token} <- Base.url_decode64(encoded, padding: false) do
      hash = :crypto.hash(:sha256, token)
      now = DateTime.utc_now()

      query =
        from code in __MODULE__,
          where: code.token == ^hash and code.expires_at > ^now,
          lock: "FOR UPDATE"

      {:ok, query}
    else
      :error -> :error
    end
  end
end
