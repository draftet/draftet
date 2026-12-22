defmodule BackendWeb.ThemeController do
  @moduledoc "The workspace's theme and the user's override (`Backend.Workspaces.Theme`)."
  use BackendWeb, :controller

  alias Backend.{Authz, Workspaces}
  alias Backend.Workspaces.Theme

  def show(conn, _params) do
    json(conn, Theme.for_user(conn.assigns.current_user))
  end

  def update_user(conn, params) do
    user = conn.assigns.current_user

    case Theme.put_user_theme(user, Map.get(params, "theme")) do
      {:ok, _theme} -> json(conn, Theme.for_user(Backend.Repo.reload!(user)))
      {:error, message} -> invalid(conn, message)
    end
  end

  def update_workspace(conn, %{"workspace_id" => workspace_id} = params) do
    user = conn.assigns.current_user

    with {:ok, workspace} <- workspace(user, workspace_id),
         {:ok, _theme} <- Theme.put_workspace_theme(workspace, Map.get(params, "theme")) do
      json(conn, Theme.for_user(user))
    else
      {:error, status} when is_atom(status) ->
        conn |> put_status(status) |> json(%{status: "error", error: Atom.to_string(status)})

      {:error, message} ->
        invalid(conn, message)
    end
  end

  defp invalid(conn, message) do
    conn |> put_status(:unprocessable_entity) |> json(%{status: "error", error: message})
  end

  defp workspace(user, workspace_id) do
    workspace = Workspaces.get_workspace!(workspace_id)

    if Authz.can?(user, :manage_workspace, workspace),
      do: {:ok, workspace},
      else: {:error, :forbidden}
  rescue
    Ecto.NoResultsError -> {:error, :not_found}
    Ecto.Query.CastError -> {:error, :not_found}
  end
end
