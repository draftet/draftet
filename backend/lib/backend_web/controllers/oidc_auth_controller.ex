defmodule BackendWeb.OidcAuthController do
  use BackendWeb, :controller

  require Logger

  alias Backend.Accounts.{
    AuthenticationConnectionTest,
    AuthenticationDiagnostics,
    AuthUrls,
    OIDC
  }

  alias Backend.Workspaces
  alias BackendWeb.AuthenticationRateLimit

  # The mobile app's URL scheme (apps/mobile).
  @mobile_scheme "draftet"

  def request(conn, %{"workspace" => workspace_identifier, "connection_id" => connection_id}) do
    with :ok <- AuthenticationRateLimit.check(conn, "oidc_start", connection_id, 30, 300),
         workspace when not is_nil(workspace) <-
           Workspaces.get_workspace_by_identifier(workspace_identifier),
         connection <- OIDC.get_active!(workspace.id, connection_id),
         redirect_uri <- callback_url(conn, connection.id),
         {:ok, %{url: authorization_url, session_params: session_params}} <-
           OIDC.authorize_url(connection, redirect_uri) do
      conn
      |> put_session(
        session_key(connection.id),
        %{
          provider: session_params,
          client: client(conn),
          return_to: safe_return_to(conn.query_params["return_to"])
        }
      )
      |> redirect(external: authorization_url)
    else
      {:rate_limited, limited_conn} -> limited_conn
      nil -> not_found(conn)
      {:error, _reason} -> unavailable(conn)
    end
  rescue
    Ecto.NoResultsError -> not_found(conn)
  end

  def test_request(conn, %{"token" => token}) do
    with :ok <- AuthenticationRateLimit.check(conn, "oidc_test_start", token, 10, 300),
         %AuthenticationConnectionTest{connection: connection} = test <-
           AuthenticationConnectionTest.get_valid_by_token(token),
         redirect_uri <- callback_url(conn, connection.id),
         {:ok, %{url: authorization_url, session_params: session_params}} <-
           OIDC.authorize_url(connection, redirect_uri) do
      conn
      |> put_session(session_key(connection.id), %{
        provider: session_params,
        connection_test_id: test.id
      })
      |> redirect(external: authorization_url)
    else
      {:rate_limited, limited_conn} -> limited_conn
      nil -> send_resp(conn, :gone, "Connection test expired")
      {:error, _reason} -> unavailable(conn)
    end
  end

  def backchannel_logout(conn, %{"connection_id" => connection_id} = params) do
    conn = put_resp_header(conn, "cache-control", "no-store")

    with :ok <-
           AuthenticationRateLimit.check(conn, "oidc_backchannel_logout", connection_id, 60, 300),
         {:ok, uuid} <- Ecto.UUID.cast(connection_id),
         %Backend.Accounts.OidcConnection{} = connection <-
           Backend.Repo.get_by(Backend.Accounts.OidcConnection, id: uuid, status: "active"),
         logout_token when is_binary(logout_token) and logout_token != "" <-
           params["logout_token"],
         {:ok, _revoked} <- OIDC.backchannel_logout(connection, logout_token) do
      send_resp(conn, :ok, "")
    else
      {:rate_limited, limited_conn} ->
        limited_conn

      _ ->
        conn
        |> put_status(:bad_request)
        |> json(%{error: "invalid_request"})
    end
  end

  def callback(conn, %{"connection_id" => connection_id} = params) do
    session_params = get_session(conn, session_key(connection_id))
    conn = delete_session(conn, session_key(connection_id))
    client = client(session_params)
    return_to = return_to(session_params)

    try do
      finish_callback(conn, connection_id, params, session_params, client, return_to)
    rescue
      error ->
        Logger.error("OIDC callback crashed: #{AuthenticationDiagnostics.reason(error)}")
        callback_error(conn, client, "login_failed", return_to)
    end
  end

  defp finish_callback(conn, connection_id, params, session_params, client, return_to) do
    provider_session = provider_session(session_params)
    connection_test = connection_test(session_params)

    with :ok <- AuthenticationRateLimit.check(conn, "oidc_callback", connection_id, 60, 300),
         session_params when is_map(session_params) <- provider_session,
         connection <- connection_by_id!(connection_id, connection_test),
         redirect_uri <- callback_url(conn, connection.id),
         {:ok, %{user: claims} = callback_result} <-
           OIDC.callback(connection, redirect_uri, params, session_params),
         %Plug.Conn{} = result <-
           sign_in(connection, claims, callback_result, connection_test, conn, client, return_to) do
      result
    else
      {:rate_limited, limited_conn} ->
        limited_conn

      nil ->
        Logger.warning(
          "OIDC callback rejected because its login session was missing " <>
            "host=#{conn.host} session_cookie_present=#{session_cookie_present?(conn)}"
        )

        callback_error(conn, client, "oidc_session_missing", return_to)

      {:error, :email_not_verified} ->
        callback_error(conn, client, "email_not_verified", return_to)

      {:error, :not_provisioned} ->
        callback_error(conn, client, "not_provisioned", return_to)

      {:error, :inactive_user} ->
        callback_error(conn, client, "inactive_user", return_to)

      {:error, :auth_time_expired} ->
        callback_error(conn, client, "auth_time_expired", return_to)

      {:error, reason} ->
        fail_connection_test(connection_test, reason)
        Logger.warning("OIDC callback rejected: #{AuthenticationDiagnostics.reason(reason)}")
        callback_error(conn, client, callback_error_code(reason), return_to)

      reason ->
        Logger.warning(
          "OIDC callback failed unexpectedly: #{AuthenticationDiagnostics.reason(reason)}"
        )

        callback_error(conn, client, "login_failed", return_to)
    end
  end

  defp sign_in(connection, claims, callback_result, nil, conn, client, return_to) do
    id_token = extract_id_token(callback_result)
    oidc_sid = extract_oidc_sid(claims, id_token)

    case OIDC.finish_login(connection, claims, id_token: id_token, oidc_sid: oidc_sid) do
      {:ok, code, workspace_slug} ->
        params =
          %{sso_code: code, workspace: workspace_slug}
          |> maybe_put_return_to(client, return_to)

        redirect(conn, external: client_redirect(client, params))

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp sign_in(
         connection,
         %{} = claims,
         _callback_result,
         %AuthenticationConnectionTest{} = test,
         conn,
         _client,
         _return_to
       ) do
    case OIDC.validate_login_claims(connection, claims) do
      :ok ->
        {:ok, _} = AuthenticationConnectionTest.succeed(test)

        redirect(conn,
          external: frontend_redirect(%{sso_test: "success", connection: connection.id})
        )

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp extract_id_token(%{token: %{"id_token" => id_token}}) when is_binary(id_token),
    do: id_token

  defp extract_id_token(%{token: %{id_token: id_token}}) when is_binary(id_token), do: id_token
  defp extract_id_token(_), do: nil

  defp extract_oidc_sid(%{"sid" => sid}, _id_token) when is_binary(sid) and sid != "", do: sid

  defp extract_oidc_sid(_claims, id_token) when is_binary(id_token) do
    with [_, payload_b64, _] <- String.split(id_token, "."),
         {:ok, json} <- Base.url_decode64(payload_b64, padding: false),
         {:ok, %{"sid" => sid}} when is_binary(sid) and sid != "" <- Jason.decode(json) do
      sid
    else
      _ -> nil
    end
  end

  defp extract_oidc_sid(_claims, _id_token), do: nil

  defp provider_session(%{provider: provider}), do: provider
  defp provider_session(%{"provider" => provider}), do: provider
  defp provider_session(session), do: session

  defp connection_test(%{connection_test_id: id}), do: AuthenticationConnectionTest.get_valid(id)

  defp connection_test(%{"connection_test_id" => id}),
    do: AuthenticationConnectionTest.get_valid(id)

  defp connection_test(_), do: nil

  defp fail_connection_test(%AuthenticationConnectionTest{} = test, reason) do
    {:ok, _} = AuthenticationConnectionTest.fail(test, reason)
  end

  defp fail_connection_test(_test, _reason), do: :ok

  defp connection_by_id!(id, nil), do: OIDC.get_active_by_id!(id)

  defp connection_by_id!(id, %AuthenticationConnectionTest{connection: connection})
       when connection.id == id,
       do: connection

  defp callback_url(_conn, connection_id), do: AuthUrls.oidc_callback(connection_id)

  defp session_key(connection_id), do: "oidc:#{connection_id}"

  # Native clients get the one-time code back themselves (RFC 8252): the desktop app on a port of
  # its own machine, the mobile app through its URL scheme.
  defp client(%Plug.Conn{query_params: %{"desktop_port" => port}}) do
    case Integer.parse(port) do
      {port, ""} when port in 1024..65535 -> {:desktop, port}
      _ -> nil
    end
  end

  defp client(%Plug.Conn{query_params: %{"client" => "mobile"}}), do: :mobile
  defp client(%{client: client}), do: client
  defp client(_other), do: nil

  defp client_redirect({:desktop, port}, params),
    do: "http://127.0.0.1:#{port}/?" <> URI.encode_query(params)

  defp client_redirect(:mobile, params),
    do: "#{@mobile_scheme}://sso?" <> URI.encode_query(params)

  defp client_redirect(nil, params), do: frontend_redirect(params)

  defp frontend_redirect(params) do
    base = Application.get_env(:backend, :frontend_url, "/")
    separator = if String.contains?(base, "?"), do: "&", else: "?"
    base <> separator <> URI.encode_query(params)
  end

  defp not_found(conn), do: send_resp(conn, :not_found, "OIDC connection not found")
  defp unavailable(conn), do: send_resp(conn, :bad_gateway, "OIDC provider unavailable")

  defp callback_error(conn, client, reason, return_to) do
    params = %{oidc_error: reason} |> maybe_put_return_to(client, return_to)
    redirect(conn, external: client_redirect(client, params))
  end

  defp return_to(%{return_to: path}), do: safe_return_to(path)
  defp return_to(%{"return_to" => path}), do: safe_return_to(path)
  defp return_to(_), do: nil

  defp safe_return_to(path) when is_binary(path) do
    cond do
      byte_size(path) == 0 or byte_size(path) > 2048 -> nil
      not String.starts_with?(path, "/") -> nil
      String.starts_with?(path, "//") -> nil
      String.contains?(path, ["\r", "\n"]) -> nil
      true -> path
    end
  end

  defp safe_return_to(_), do: nil

  defp maybe_put_return_to(params, nil, return_to) when is_binary(return_to),
    do: Map.put(params, :return_to, return_to)

  defp maybe_put_return_to(params, _client, _return_to), do: params

  defp callback_error_code(%Assent.CallbackCSRFError{}), do: "oidc_state_mismatch"
  defp callback_error_code(%Assent.CallbackError{}), do: "oidc_provider_error"
  defp callback_error_code(_reason), do: "oidc_response_invalid"

  defp session_cookie_present?(conn) do
    conn
    |> get_req_header("cookie")
    |> Enum.any?(&String.contains?(&1, "_backend_key="))
  end
end
