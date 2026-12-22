defmodule BackendWeb.AppOrigins do
  @moduledoc """
  Handles CORS for:
  1. The mobile app (`apps/mobile`), which runs the web client from `capacitor://localhost` (iOS)
     or `https://localhost` (Android) and sends sessions as bearer tokens, never cookies.
  2. External App OAuth clients calling `/api/app/v1/:app_id/query|mutation` or
     `/api/app/oauth/token|revoke`: any `Origin` matching a registered OAuth `redirect_uri`
     for that app (or any alive app for the OAuth token/revoke endpoints) is allowed with
     bearer auth only (never credentials/cookies).
  """

  import Plug.Conn

  alias Backend.Apps.OAuth

  @behaviour Plug

  @origins ["capacitor://localhost", "https://localhost"]

  @impl true
  def init(options), do: options

  @impl true
  def call(conn, _options) do
    case get_req_header(conn, "origin") do
      [origin] when origin in @origins ->
        allow(conn, origin, "GET, POST, PUT, PATCH, DELETE", "86400")

      [origin] ->
        if app_oauth_origin_allowed?(conn.path_info, origin) do
          allow(conn, origin, "POST", "600")
        else
          conn
        end

      _other ->
        conn
    end
  end

  defp app_oauth_origin_allowed?(["api", "app", "v1", app_id, action], origin)
       when action in ["query", "mutation"] do
    OAuth.origin_allowed_for_app?(app_id, origin)
  end

  defp app_oauth_origin_allowed?(["api", "app", "oauth", action], origin)
       when action in ["token", "revoke"] do
    OAuth.origin_allowed?(origin)
  end

  defp app_oauth_origin_allowed?(_path_info, _origin), do: false

  defp allow(%Plug.Conn{method: "OPTIONS"} = conn, origin, methods, max_age) do
    headers =
      case requested_headers(conn) do
        "" -> "authorization, content-type"
        req -> req
      end

    conn
    |> allow_origin(origin)
    |> put_resp_header("access-control-allow-methods", methods)
    # Whatever headers it asks for (e.g. tracing ones): a bearer token is never sent on its own.
    |> put_resp_header("access-control-allow-headers", headers)
    |> put_resp_header("access-control-max-age", max_age)
    |> send_resp(:no_content, "")
    |> halt()
  end

  defp allow(conn, origin, _methods, _max_age), do: allow_origin(conn, origin)

  defp requested_headers(conn) do
    conn |> get_req_header("access-control-request-headers") |> Enum.join(", ")
  end

  defp allow_origin(conn, origin) do
    conn
    |> put_resp_header("access-control-allow-origin", origin)
    |> put_resp_header("vary", "origin")
  end
end
