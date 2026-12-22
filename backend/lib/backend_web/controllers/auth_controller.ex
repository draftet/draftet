defmodule BackendWeb.AuthController do
  use BackendWeb, :controller

  alias Backend.Accounts
  alias Backend.Accounts.{FederatedLogin, OIDC}
  alias BackendWeb.SessionSocket
  alias BackendWeb.AuthenticationRateLimit

  def config(conn, _params) do
    status = Accounts.workspace_registration_status()

    json(conn, %{
      registrationAllowed: status.registration_allowed,
      setupRequired: status.setup_required
    })
  end

  def methods(conn, %{"workspace" => workspace_identifier}) do
    case Backend.Workspaces.get_workspace_by_identifier(workspace_identifier) do
      nil ->
        json(conn, %{methods: [], passwordLogin: "allowed"})

      workspace ->
        methods =
          workspace.id
          |> OIDC.list_active()
          |> Enum.sort_by(&String.downcase(&1.name))
          |> Enum.map(&%{id: &1.id, name: &1.name})

        password_login =
          if workspace.authentication_policy == "sso_required",
            do: "owner_recovery",
            else: "allowed"

        json(conn, %{methods: methods, passwordLogin: password_login})
    end
  end

  def exchange_sso(conn, %{"code" => code}) do
    with :ok <- AuthenticationRateLimit.check(conn, "sso_code_exchange", code, 10, 300) do
      case FederatedLogin.consume_login_code_with_meta(code) do
        {:ok, {workspace_user, identity, meta}} ->
          token =
            Accounts.generate_workspace_session(workspace_user, identity.id,
              user_agent: user_agent(conn),
              encrypted_id_token: meta.encrypted_id_token,
              oidc_sid: meta.oidc_sid
            )

          json(conn, auth_payload(workspace_user, workspace_user.workspace, token))

        {:error, _reason} ->
          conn
          |> put_status(:unauthorized)
          |> json(%{status: "error", error: "invalid login code"})
      end
    else
      {:rate_limited, limited_conn} -> limited_conn
    end
  end

  def exchange_sso(conn, _params) do
    conn
    |> put_status(:unprocessable_entity)
    |> json(%{status: "error", error: "code is required"})
  end

  def register(conn, params) do
    with :ok <- AuthenticationRateLimit.check(conn, "workspace_register_ip", "all", 10, 900) do
      case Accounts.register_workspace_session(params,
             user_agent: user_agent(conn),
             enforce_registration_policy: true
           ) do
        {:ok, {workspace_user, workspace, token, _root}} ->
          json(conn, auth_payload(workspace_user, workspace, token))

        {:error, :registration_closed} ->
          conn
          |> put_status(:forbidden)
          |> json(%{status: "error", error: "workspace registration is disabled"})

        {:error, %Ecto.Changeset{} = changeset} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{status: "error", errors: errors_on(changeset)})

        {:error, reason} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{status: "error", error: inspect(reason)})
      end
    else
      {:rate_limited, limited_conn} -> limited_conn
    end
  end

  def login(conn, %{"workspace" => workspace, "email" => email, "password" => password}) do
    discriminator = {String.downcase(String.trim(workspace)), String.downcase(String.trim(email))}

    with :ok <-
           AuthenticationRateLimit.check(conn, "password_login_account", discriminator, 10, 900),
         :ok <- AuthenticationRateLimit.check(conn, "password_login_ip", "all", 50, 900) do
      case Accounts.authenticate_session(workspace, email, password, user_agent: user_agent(conn)) do
        {:ok, {workspace_user, token}} ->
          json(conn, auth_payload(workspace_user, workspace_user.workspace, token))

        {:error, :invalid_credentials} ->
          conn
          |> put_status(:unauthorized)
          |> json(%{status: "error", error: "invalid workspace, email or password"})
      end
    else
      {:rate_limited, limited_conn} -> limited_conn
    end
  end

  def login(conn, _params) do
    conn
    |> put_status(:unprocessable_entity)
    |> json(%{status: "error", error: "workspace, email and password are required"})
  end

  def me(conn, _params) do
    workspace_user = conn.assigns.current_user
    json(conn, auth_payload(workspace_user, workspace_user.workspace, nil))
  end

  def sessions(conn, _params) do
    current_user = conn.assigns.current_user
    current_session_id = conn.assigns[:current_session_id]

    sessions =
      current_user.id
      |> Accounts.list_active_sessions()
      |> Enum.map(&Accounts.serialize_session(&1, current_session_id))
      |> Enum.sort_by(fn session -> if(session.current, do: 0, else: 1) end)

    json(conn, %{sessions: sessions})
  end

  def revoke_session(conn, %{"id" => session_id}) do
    case Accounts.revoke_session_by_id(conn.assigns.current_user.id, session_id) do
      :ok ->
        json(conn, %{status: "ok"})

      {:error, :not_found} ->
        conn
        |> put_status(:not_found)
        |> json(%{status: "error", error: "not_found"})
    end
  end

  def revoke_other_sessions(conn, _params) do
    {:ok, count} =
      Accounts.revoke_other_sessions(
        conn.assigns.current_user.id,
        conn.assigns[:current_session_id]
      )

    json(conn, %{status: "ok", revokedCount: count})
  end

  def logout(conn, _params) do
    logout_url =
      conn
      |> get_req_header("authorization")
      |> List.first()
      |> case do
        "Bearer " <> token ->
          url = Accounts.logout_url_for_token(token)

          if socket_id = SessionSocket.id_from_encoded_token(token) do
            BackendWeb.Endpoint.broadcast(socket_id, "disconnect", %{})
          end

          Accounts.delete_workspace_session(token)
          url

        _ ->
          nil
      end

    json(conn, %{status: "ok", logoutUrl: logout_url})
  end

  defp auth_payload(workspace_user, workspace, token) do
    %{
      status: "ok",
      token: token,
      workspaceUser: %{
        id: workspace_user.id,
        workspaceId: workspace.id,
        name: workspace_user.name,
        email: workspace_user.email,
        accountType: workspace_user.account_type,
        status: workspace_user.status
      },
      workspace: %{id: workspace.id, name: workspace.name, slug: workspace.slug}
    }
  end

  defp user_agent(conn) do
    conn |> get_req_header("user-agent") |> List.first()
  end

  defp errors_on(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {message, opts} ->
      Enum.reduce(opts, message, fn {key, value}, acc ->
        String.replace(acc, "%{#{key}}", to_string(value))
      end)
    end)
  end
end
