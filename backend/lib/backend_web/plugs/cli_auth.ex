defmodule BackendWeb.CliAuthPlug do
  @moduledoc """
  Authenticates `Bearer dk_cli_...` tokens for workspace-level `/api/cli/v1` endpoints.
  """
  import Plug.Conn

  alias Backend.CliAuth

  def init(opts), do: opts

  def call(conn, _opts) do
    with ["Bearer " <> raw] <- get_req_header(conn, "authorization"),
         {:ok, %{token: token, user: user, workspace: workspace}} <-
           CliAuth.authenticate_token(String.trim(raw)) do
      Backend.Monitoring.identify(user)

      conn
      |> assign(:cli_token, token)
      |> assign(:current_user, user)
      |> assign(:current_workspace, workspace)
    else
      _ ->
        conn
        |> put_status(:unauthorized)
        |> Phoenix.Controller.json(%{
          status: "error",
          error: "invalid or expired CLI login; run `draftet-app login`"
        })
        |> halt()
    end
  end
end
