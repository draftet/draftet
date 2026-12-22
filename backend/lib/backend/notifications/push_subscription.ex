defmodule Backend.Notifications.PushSubscription do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @platforms ~w(web ios android)

  schema "push_subscriptions" do
    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :user, Backend.Accounts.WorkspaceUser
    field :session_id, :binary_id

    field :device_id, :string
    field :device_label, :string, default: ""
    field :platform, :string
    field :endpoint, :string
    field :p256dh, :string
    field :auth, :string
    field :token, :string
    field :token_hash, :string
    field :user_agent, :string
    field :last_seen_at, :utc_datetime_usec
    field :last_error, :string

    timestamps(type: :utc_datetime_usec)
  end

  def platforms, do: @platforms

  def compute_token_hash("web", endpoint) when is_binary(endpoint) do
    :crypto.hash(:sha256, "web:" <> endpoint) |> Base.encode16(case: :lower)
  end

  def compute_token_hash(platform, token) when is_binary(platform) and is_binary(token) do
    :crypto.hash(:sha256, platform <> ":" <> token) |> Base.encode16(case: :lower)
  end

  def changeset(subscription, attrs) do
    subscription
    |> cast(attrs, [
      :workspace_id,
      :user_id,
      :session_id,
      :device_id,
      :device_label,
      :platform,
      :endpoint,
      :p256dh,
      :auth,
      :token,
      :token_hash,
      :user_agent,
      :last_seen_at,
      :last_error
    ])
    |> validate_required([:workspace_id, :user_id, :device_id, :platform, :last_seen_at])
    |> validate_inclusion(:platform, @platforms)
    |> validate_length(:device_id, min: 1, max: 128)
    |> validate_length(:device_label, max: 120)
    |> validate_platform_fields()
    |> put_token_hash()
    |> unique_constraint([:workspace_id, :user_id, :token_hash])
  end

  defp validate_platform_fields(changeset) do
    case get_field(changeset, :platform) do
      "web" ->
        changeset
        |> validate_required([:endpoint, :p256dh, :auth])
        |> validate_https_or_local_endpoint()

      platform when platform in ["ios", "android"] ->
        validate_required(changeset, [:token])

      _ ->
        changeset
    end
  end

  defp validate_https_or_local_endpoint(changeset) do
    validate_change(changeset, :endpoint, fn :endpoint, endpoint ->
      case URI.parse(endpoint) do
        %URI{scheme: "https", host: host} when is_binary(host) and host != "" ->
          []

        %URI{scheme: "http", host: host} when host in ["localhost", "127.0.0.1"] ->
          []

        _ ->
          [endpoint: "must be a valid HTTPS URL"]
      end
    end)
  end

  defp put_token_hash(changeset) do
    case get_field(changeset, :platform) do
      "web" ->
        case get_field(changeset, :endpoint) do
          ep when is_binary(ep) and ep != "" ->
            put_change(changeset, :token_hash, compute_token_hash("web", ep))

          _ ->
            changeset
        end

      platform when platform in ["ios", "android"] ->
        case get_field(changeset, :token) do
          tok when is_binary(tok) and tok != "" ->
            put_change(changeset, :token_hash, compute_token_hash(platform, tok))

          _ ->
            changeset
        end

      _ ->
        changeset
    end
  end
end
