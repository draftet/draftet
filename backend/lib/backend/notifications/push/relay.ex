defmodule Backend.Notifications.Push.Relay do
  @moduledoc """
  HTTP client for the standalone Push Relay Server (`apps/push-relay`) in strict wakeup mode.

  Both SaaS and self-hosted backends route mobile pushes (`ios` / `android`) through this relay.
  To preserve zero-knowledge privacy for self-hosters and multi-tenant SaaS alike, ONLY opaque
  wakeup metadata (`notificationId`, `workspaceId`, `serverUrl`, `badge`, `collapseKey`, `token`,
  `platform`, `mode: "wakeup"`) is ever transmitted through the relay — never message text, page
  titles, actor names, or notification bodies. The woken device fetches the actual content
  directly from its own server at `GET /api/notifications/wakeup/:id`.
  """

  alias Backend.Notifications.{Notification, PushSubscription}

  @doc "Builds the strict wakeup-only JSON payload sent to the push relay."
  def build_wakeup_payload(%PushSubscription{} = sub, %Notification{} = notification, badge, opts \\ []) do
    server_url =
      Keyword.get_lazy(opts, :server_url, fn ->
        Application.get_env(:backend, :public_url, "http://localhost:4000")
      end)

    %{
      "mode" => "wakeup",
      "platform" => sub.platform,
      "token" => sub.token,
      "notificationId" => notification.id,
      "workspaceId" => notification.workspace_id,
      "serverUrl" => server_url,
      "badge" => max(0, badge || 0),
      "collapseKey" => "draftet:#{notification.workspace_id}:#{notification.resource_id}"
    }
  end

  @doc "Returns the configured push relay URL, or `nil` if relay dispatch is disabled."
  def relay_url(opts \\ []) do
    case Keyword.get(opts, :relay_url) do
      url when is_binary(url) and url != "" ->
        url

      _ ->
        config = Application.get_env(:backend, Backend.Notifications.Push, [])

        case Keyword.get(config, :relay_url) do
          url when is_binary(url) and url != "" -> url
          _ -> nil
        end
    end
  end

  @doc """
  Sends a wakeup push through the configured push relay server.

  Returns:
  - `:ok` on HTTP 2xx
  - `{:error, :relay_unconfigured}` if no `PUSH_RELAY_URL` is set
  - `{:error, :gone}` if the relay reports an unregistered/invalid device token (HTTP 410)
  - `{:error, reason}` on transport or non-2xx errors
  """
  def send_wakeup(%PushSubscription{platform: platform} = sub, %Notification{} = notification, badge, opts \\ [])
      when platform in ["ios", "android"] do
    case relay_url(opts) do
      nil ->
        {:error, :relay_unconfigured}

      base_url ->
        endpoint = String.trim_trailing(base_url, "/") <> "/v1/push"
        payload = build_wakeup_payload(sub, notification, badge, opts)
        headers = build_headers(opts)
        http_client = Keyword.get(opts, :http_client, &default_http_post/3)

        case http_client.(endpoint, payload, headers) do
          {:ok, %{status: status}} when status in 200..299 ->
            :ok

          {:ok, %{status: 410}} ->
            {:error, :gone}

          {:ok, %{status: 404, body: %{"error" => "unregistered"}}} ->
            {:error, :gone}

          {:ok, %{status: status, body: resp_body}} ->
            {:error, {:http_status, status, inspect(resp_body)}}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  defp build_headers(opts) do
    config = Application.get_env(:backend, Backend.Notifications.Push, [])
    auth_token = Keyword.get(opts, :relay_auth_token) || Keyword.get(config, :relay_auth_token)

    base = [{"content-type", "application/json"}]

    if is_binary(auth_token) and auth_token != "" do
      [{"authorization", "Bearer " <> auth_token} | base]
    else
      base
    end
  end

  defp default_http_post(url, payload, headers) do
    Req.post(url,
      json: payload,
      headers: headers,
      retry: false,
      receive_timeout: 10_000,
      connect_options: [timeout: 5_000]
    )
  end
end
