defmodule BackendWeb.HistorySettingsController do
  @moduledoc "How much history the workspace keeps (`Backend.Workspaces.HistorySettings`)."
  use BackendWeb, :controller

  alias Backend.{Authz, Workspaces}
  alias Backend.Workspaces.HistorySettings

  def show(conn, %{"workspace_id" => workspace_id}) do
    with {:ok, workspace} <- workspace(conn, workspace_id) do
      max_days = Backend.Limits.get(workspace.id, :max_history_window_days)

      json(
        conn,
        HistorySettings.serialize(
          HistorySettings.with_defaults(workspace.history_settings, max_days),
          max_days
        )
      )
    else
      {:error, status} ->
        conn |> put_status(status) |> json(%{status: "error", error: Atom.to_string(status)})
    end
  end

  def update(conn, %{"workspace_id" => workspace_id} = params) do
    with {:ok, workspace} <- workspace(conn, workspace_id),
         {:ok, settings} <- HistorySettings.update(workspace, params) do
      max_days = Backend.Limits.get(workspace.id, :max_history_window_days)
      json(conn, HistorySettings.serialize(settings, max_days))
    else
      {:error, status} when is_atom(status) ->
        conn |> put_status(status) |> json(%{status: "error", error: Atom.to_string(status)})

      {:error, errors} ->
        conn |> put_status(:unprocessable_entity) |> json(%{status: "error", errors: errors})
    end
  end

  defp workspace(conn, workspace_id) do
    workspace = Workspaces.get_workspace!(workspace_id)

    if Authz.can?(conn.assigns.current_user, :manage_workspace, workspace),
      do: {:ok, workspace},
      else: {:error, :forbidden}
  rescue
    Ecto.NoResultsError -> {:error, :not_found}
    Ecto.Query.CastError -> {:error, :not_found}
  end
end
