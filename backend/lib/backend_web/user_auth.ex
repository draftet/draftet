defmodule BackendWeb.UserAuth do
  import Plug.Conn
  import Phoenix.Controller

  alias Backend.Accounts

  def fetch_current_user(conn, _opts) do
    case session_from_authorization_header(conn) do
      {user, session} ->
        Backend.Monitoring.identify(user)

        conn
        |> assign(:current_user, user)
        |> assign(:current_session_id, session.id)

      nil ->
        conn
        |> assign(:current_user, nil)
        |> assign(:current_session_id, nil)
    end
  end

  def require_authenticated_user(conn, _opts) do
    if conn.assigns[:current_user] do
      conn
    else
      conn
      |> put_status(:unauthorized)
      |> json(%{status: "error", error: "authentication required"})
      |> halt()
    end
  end

  defp session_from_authorization_header(conn) do
    conn
    |> get_req_header("authorization")
    |> List.first()
    |> case do
      "Bearer " <> token -> Accounts.get_workspace_user_and_session_by_token(token)
      _ -> nil
    end
  end
end
