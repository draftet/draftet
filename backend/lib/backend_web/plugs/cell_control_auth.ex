defmodule BackendWeb.CellControlAuth do
  @moduledoc """
  Authenticates internal Cell Control API requests (`/internal/cell/v1/*`) using the shared
  `CELL_CONTROL_SECRET` (`config :backend, :cell_control_secret`).

  `plug BackendWeb.CellControlAuth, :metrics_token` checks for that setting's secret instead.

  When the secret is unset (default for self-hosted deployments), all requests return 404 so the
  control API is completely disabled.
  """

  import Plug.Conn

  def init([]), do: :cell_control_secret
  def init(setting) when is_atom(setting), do: setting

  def call(conn, setting) do
    case configured_secret(setting) do
      nil ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(404, Jason.encode!(%{status: "error", error: "not found"}))
        |> halt()

      secret ->
        case bearer_token(conn) do
          token when is_binary(token) ->
            if byte_size(token) == byte_size(secret) and Plug.Crypto.secure_compare(token, secret) do
              conn
            else
              unauthorized(conn)
            end

          _ ->
            unauthorized(conn)
        end
    end
  end

  defp configured_secret(setting) do
    case Application.get_env(:backend, setting) do
      secret when is_binary(secret) ->
        trimmed = String.trim(secret)
        if trimmed == "", do: nil, else: trimmed

      _ ->
        nil
    end
  end

  defp bearer_token(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token | _] -> String.trim(token)
      ["bearer " <> token | _] -> String.trim(token)
      _ -> nil
    end
  end

  defp unauthorized(conn) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(401, Jason.encode!(%{status: "error", error: "unauthorized"}))
    |> halt()
  end
end
