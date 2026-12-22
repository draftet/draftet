defmodule BackendWeb.AppKeyAuth do
  @moduledoc """
  Authenticates Bearer tokens for `/api/app/v1` endpoints (`Backend.Apps.Key` or user CLI tokens
  from `Backend.CliAuth` when `kind: "deploy"`).
  """
  import Plug.Conn

  alias Backend.Apps
  alias Backend.CliAuth

  def init(opts), do: Keyword.fetch!(opts, :kind)

  def call(conn, expected_kind) do
    with ["Bearer " <> raw] <- get_req_header(conn, "authorization"),
         token = String.trim(raw),
         {:ok, conn} <- authenticate(conn, token, expected_kind) do
      conn
    else
      _ ->
        conn
        |> put_status(:unauthorized)
        |> Phoenix.Controller.json(%{
          status: "error",
          error: "invalid or missing deploy key or CLI login"
        })
        |> halt()
    end
  end

  defp authenticate(conn, "dk_cli_" <> _ = token, "deploy") do
    case CliAuth.authenticate_token(token) do
      {:ok, %{token: cli_token, user: user}} ->
        {:ok, conn |> assign(:cli_token, cli_token) |> assign(:cli_user, user)}

      _ ->
        :error
    end
  end

  defp authenticate(conn, token, expected_kind) do
    case Apps.authenticate_key(token, expected_kind) do
      {:ok, key} -> {:ok, assign(conn, :app_key, key)}
      _ -> :error
    end
  end
end
