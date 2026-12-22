defmodule BackendWeb.AppOAuthController do
  @moduledoc """
  OAuth 2.1 + PKCE endpoints for external app clients (`Backend.Apps.OAuth`).
  """
  use BackendWeb, :controller

  alias Backend.Apps.OAuth
  alias BackendWeb.AuthenticationRateLimit

  @doc "Validates a client_id + redirect_uri for the `/oauth/app/authorize` consent page."
  def client(conn, %{"client_id" => client_id} = params) do
    with {:ok, client, app_block} <- OAuth.get_client(client_id),
         true <- OAuth.redirect_allowed?(client, params["redirect_uri"]) do
      json(conn, %{
        client: %{
          id: client.id,
          name: client.name,
          appId: app_block.id,
          appName: app_block.text || "Untitled app"
        }
      })
    else
      _ ->
        conn
        |> put_status(400)
        |> json(%{error: "This external client isn't registered for that redirect URI."})
    end
  end

  @doc "Authorizes an external client for the signed-in workspace user and returns `{redirectTo}`."
  def authorize(conn, params) do
    case OAuth.authorize(conn.assigns.current_user, params) do
      {:ok, code} ->
        uri = URI.parse(params["redirect_uri"])
        query = URI.decode_query(uri.query || "")

        query =
          Map.merge(query, %{"code" => code, "state" => params["state"]})
          |> Map.reject(fn {_k, v} -> is_nil(v) end)

        json(conn, %{redirectTo: URI.to_string(%{uri | query: URI.encode_query(query)})})

      {:error, :forbidden} ->
        conn |> put_status(403) |> json(%{error: "You don't have access to this app."})

      {:error, :invalid_client} ->
        conn |> put_status(400) |> json(%{error: "Unknown OAuth client."})

      {:error, reason} ->
        conn
        |> put_status(422)
        |> json(%{error: reason |> to_string() |> String.replace("_", " ")})
    end
  end

  def token(conn, %{"grant_type" => "authorization_code"} = params) do
    with :ok <- AuthenticationRateLimit.check(conn, "app_oauth_token", "all", 60, 300) do
      token_response(conn, OAuth.exchange_code(params))
    else
      {:rate_limited, limited_conn} -> limited_conn
    end
  end

  def token(conn, %{"grant_type" => "refresh_token"} = params) do
    with :ok <- AuthenticationRateLimit.check(conn, "app_oauth_token", "all", 60, 300) do
      token_response(conn, OAuth.refresh(params))
    else
      {:rate_limited, limited_conn} -> limited_conn
    end
  end

  def token(conn, _params),
    do: conn |> put_status(400) |> json(%{error: "unsupported_grant_type"})

  def revoke(conn, params) do
    with :ok <- AuthenticationRateLimit.check(conn, "app_oauth_revoke", "all", 60, 300) do
      OAuth.revoke_token(params["token"])
      send_resp(conn, :ok, "")
    else
      {:rate_limited, limited_conn} -> limited_conn
    end
  end

  defp token_response(conn, {:ok, tokens}),
    do: conn |> put_resp_header("cache-control", "no-store") |> json(tokens)

  defp token_response(conn, {:error, code}),
    do: conn |> put_status(400) |> json(%{error: code})
end
