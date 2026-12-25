defmodule BackendWeb.AppApiAuth do
  @moduledoc """
  Authenticates external callers on `/api/app/v1/:app_id/query` and `/mutation`:
    * `dk_server_...` Bearer token -> full-access external server key (`{:server, key}`,
      can call `public`, `app`, and `internal` functions; `ctx.auth` is `nil`).
    * App OAuth 2.1 Bearer access token -> user-delegated external client (`{:oauth, grant, user}`,
      can call ONLY `public` functions; `ctx.auth` is the consenting user).
  """
  import Plug.Conn

  alias Backend.Apps
  alias Backend.Apps.OAuth
  alias Backend.CliAuth
  alias Backend.Monitoring

  def init(opts), do: opts

  def call(conn, _opts) do
    app_id = conn.path_params["app_id"]

    with ["Bearer " <> raw] <- get_req_header(conn, "authorization"),
         token = String.trim(raw),
         {:ok, caller} <- authenticate(token, app_id) do
      identify(caller)
      assign(conn, :app_caller, caller)
    else
      _ ->
        conn
        |> put_status(:unauthorized)
        |> Phoenix.Controller.json(%{
          status: "error",
          error: "invalid or missing app server key, CLI login, or OAuth token"
        })
        |> halt()
    end
  end

  defp identify({:server, key}),
    do: Monitoring.identify(%{id: nil, workspace_id: key.workspace_id})

  defp identify({_kind, _grant, user}), do: Monitoring.identify(user)

  defp authenticate("dk_server_" <> _ = token, app_id) do
    with {:ok, key} <- Apps.authenticate_key(token, "server"),
         true <- key.app_block_id == app_id do
      {:ok, {:server, key}}
    else
      _ -> :error
    end
  end

  defp authenticate("dk_cli_" <> _ = token, _app_id) do
    case CliAuth.authenticate_token(token) do
      {:ok, %{token: cli_token, user: user}} -> {:ok, {:cli, cli_token, user}}
      _ -> :error
    end
  end

  defp authenticate(token, app_id) when is_binary(app_id) do
    case OAuth.verify_access_token(token, app_id) do
      {:ok, %{grant: grant, user: user}} -> {:ok, {:oauth, grant, user}}
      _ -> :error
    end
  end

  defp authenticate(_, _), do: :error
end
