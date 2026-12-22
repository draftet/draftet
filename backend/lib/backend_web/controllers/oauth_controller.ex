defmodule BackendWeb.OAuthController do
  @moduledoc """
  The OAuth endpoints for agents (`Backend.Agents.OAuth`): metadata (RFC 8414, RFC 9728),
  registration (RFC 7591), token and revocation. Authorizing is a page of the web app
  (`/oauth/authorize`), which calls `authorize/2` as the signed-in person.
  """
  use BackendWeb, :controller

  alias Backend.Agents.OAuth
  alias BackendWeb.AuthenticationRateLimit

  def metadata(conn, _params) do
    issuer = public_url()

    json(conn, %{
      issuer: issuer,
      authorization_endpoint: issuer <> "/oauth/authorize",
      token_endpoint: issuer <> "/api/oauth/token",
      registration_endpoint: issuer <> "/api/oauth/register",
      revocation_endpoint: issuer <> "/api/oauth/revoke",
      response_types_supported: ["code"],
      grant_types_supported: ["authorization_code", "refresh_token"],
      code_challenge_methods_supported: ["S256"],
      token_endpoint_auth_methods_supported: ["none"],
      revocation_endpoint_auth_methods_supported: ["none"]
    })
  end

  def resource_metadata(conn, _params) do
    json(conn, %{
      resource: public_url() <> "/api/agent/v1",
      authorization_servers: [public_url()],
      bearer_methods_supported: ["header"]
    })
  end

  def register(conn, params) do
    with :ok <- AuthenticationRateLimit.check(conn, "oauth_register", "all", 30, 300) do
      case OAuth.register_client(params) do
        {:ok, client} ->
          conn
          |> put_status(201)
          |> json(%{
            client_id: client.id,
            client_name: client.name,
            redirect_uris: client.redirect_uris,
            grant_types: ["authorization_code", "refresh_token"],
            response_types: ["code"],
            token_endpoint_auth_method: "none"
          })

        {:error, code, description} ->
          conn |> put_status(400) |> json(%{error: code, error_description: description})
      end
    else
      {:rate_limited, limited_conn} -> limited_conn
    end
  end

  @doc "What the authorization page shows of a client, and whether its redirect is allowed."
  def client(conn, %{"client_id" => client_id} = params) do
    with {:ok, client} <- OAuth.get_client(client_id),
         true <- OAuth.redirect_allowed?(client, params["redirect_uri"]) do
      json(conn, %{client: %{id: client.id, name: client.name}})
    else
      _ -> conn |> put_status(400) |> json(%{error: "This program isn't registered with Draftet."})
    end
  end

  def authorize(conn, params) do
    case OAuth.authorize(conn.assigns.current_user, params) do
      {:ok, code} ->
        uri = URI.parse(params["redirect_uri"])
        query = URI.decode_query(uri.query || "")

        query =
          Map.merge(query, %{"code" => code, "state" => params["state"]})
          |> Map.reject(fn {_key, value} -> is_nil(value) end)

        json(conn, %{redirectTo: URI.to_string(%{uri | query: URI.encode_query(query)})})

      {:error, :forbidden} ->
        conn |> put_status(403) |> json(%{error: "You can't connect programs as this agent."})

      {:error, :not_found} ->
        conn |> put_status(404) |> json(%{error: "This agent doesn't exist."})

      {:error, reason} ->
        conn
        |> put_status(422)
        |> json(%{error: reason |> to_string() |> String.replace("_", " ")})
    end
  end

  def token(conn, %{"grant_type" => "authorization_code"} = params) do
    with :ok <- AuthenticationRateLimit.check(conn, "oauth_token", "all", 60, 300) do
      token_response(conn, OAuth.exchange_code(params))
    else
      {:rate_limited, limited_conn} -> limited_conn
    end
  end

  def token(conn, %{"grant_type" => "refresh_token"} = params) do
    with :ok <- AuthenticationRateLimit.check(conn, "oauth_token", "all", 60, 300) do
      token_response(conn, OAuth.refresh(params))
    else
      {:rate_limited, limited_conn} -> limited_conn
    end
  end

  def token(conn, _params),
    do: conn |> put_status(400) |> json(%{error: "unsupported_grant_type"})

  defp token_response(conn, {:ok, tokens}),
    do: conn |> put_resp_header("cache-control", "no-store") |> json(tokens)

  defp token_response(conn, {:error, code}),
    do: conn |> put_status(400) |> json(%{error: code})

  def revoke(conn, params) do
    with :ok <- AuthenticationRateLimit.check(conn, "oauth_revoke", "all", 60, 300) do
      OAuth.revoke_token(params["token"])
      send_resp(conn, 200, "")
    else
      {:rate_limited, limited_conn} -> limited_conn
    end
  end

  def public_url, do: Application.fetch_env!(:backend, :public_url)
end
