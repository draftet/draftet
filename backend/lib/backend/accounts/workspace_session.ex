defmodule Backend.Accounts.WorkspaceSession do
  use Ecto.Schema
  import Ecto.Query

  @hash_algorithm :sha256
  @rand_size 32
  @session_validity_in_days 60
  @max_user_agent_bytes 256

  @primary_key false
  @foreign_key_type :binary_id
  schema "workspace_sessions" do
    field :token, :binary, primary_key: true
    field :id, :binary_id
    field :user_agent, :string
    field :encrypted_id_token, :binary
    field :oidc_sid, :string
    field :last_seen_at, :utc_datetime_usec
    field :expires_at, :utc_datetime_usec

    belongs_to :workspace_user, Backend.Accounts.WorkspaceUser
    belongs_to :auth_identity, Backend.Accounts.AuthIdentity

    timestamps(updated_at: false, type: :utc_datetime_usec)
  end

  def build(workspace_user, auth_identity_id \\ nil, opts \\ []) do
    token = :crypto.strong_rand_bytes(@rand_size)
    hashed_token = :crypto.hash(@hash_algorithm, token)
    now = DateTime.utc_now()

    {Base.url_encode64(token, padding: false),
     %__MODULE__{
       id: Ecto.UUID.generate(),
       token: hashed_token,
       workspace_user_id: workspace_user.id,
       auth_identity_id: auth_identity_id,
       user_agent: normalize_user_agent(Keyword.get(opts, :user_agent)),
       encrypted_id_token: Keyword.get(opts, :encrypted_id_token),
       oidc_sid: Keyword.get(opts, :oidc_sid),
       last_seen_at: now,
       expires_at: DateTime.add(now, @session_validity_in_days, :day)
     }}
  end

  def verify_query(encoded_token, with_hash? \\ false) do
    case decode_hash(encoded_token) do
      {:ok, hashed_token} ->
        query =
          from workspace_user in Backend.Accounts.WorkspaceUser,
            join: session in __MODULE__,
            on: session.workspace_user_id == workspace_user.id,
            where:
              session.token == ^hashed_token and session.expires_at > ^DateTime.utc_now() and
                workspace_user.status == "active",
            preload: [:workspace]

        query =
          if with_hash?,
            do: select(query, [workspace_user, session], {workspace_user, session.token}),
            else: select(query, [workspace_user, _session], workspace_user)

        {:ok, query}

      :error ->
        :error
    end
  end

  def verify_with_session_query(encoded_token) do
    case decode_hash(encoded_token) do
      {:ok, hashed_token} ->
        query =
          from workspace_user in Backend.Accounts.WorkspaceUser,
            join: session in __MODULE__,
            on: session.workspace_user_id == workspace_user.id,
            where:
              session.token == ^hashed_token and session.expires_at > ^DateTime.utc_now() and
                workspace_user.status == "active",
            preload: [:workspace],
            select: {workspace_user, session}

        {:ok, query}

      :error ->
        :error
    end
  end

  def hash(encoded_token), do: decode_hash(encoded_token)

  defp decode_hash(encoded_token) do
    case Base.url_decode64(encoded_token, padding: false) do
      {:ok, token} -> {:ok, :crypto.hash(@hash_algorithm, token)}
      :error -> :error
    end
  end

  defp normalize_user_agent(value) when is_binary(value) do
    trimmed = String.trim(value)

    if trimmed == "" do
      nil
    else
      String.slice(trimmed, 0, @max_user_agent_bytes)
    end
  end

  defp normalize_user_agent(_), do: nil
end
