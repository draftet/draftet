defmodule BackendWeb.WorkspaceUsageController do
  @moduledoc """
  Workspace Storage & Limits breakdown, manual reconciliation, and owner-configurable personal
  space caps (`Backend.Usage` & `Backend.Limits`).
  """

  use BackendWeb, :controller

  alias Backend.{Authz, Limits, Usage, Workspaces}

  def show(conn, %{"workspace_id" => workspace_id}) do
    with {:ok, workspace} <- member_workspace(conn, workspace_id) do
      json(conn, Usage.breakdown(workspace.id, conn.assigns.current_user))
    else
      {:error, status} ->
        conn |> put_status(status) |> json(%{status: "error", error: Atom.to_string(status)})
    end
  end

  def reconcile(conn, %{"workspace_id" => workspace_id}) do
    with {:ok, workspace} <- manageable_workspace(conn, workspace_id) do
      Usage.reconcile_workspace!(workspace.id)
      json(conn, Usage.breakdown(workspace.id, conn.assigns.current_user))
    else
      {:error, status} ->
        conn |> put_status(status) |> json(%{status: "error", error: Atom.to_string(status)})
    end
  end

  def update_personal_space_limits(conn, %{"workspace_id" => workspace_id} = params) do
    with {:ok, workspace} <- manageable_workspace(conn, workspace_id),
         cap_params = Map.take(params, ["maxPersonalSpaceDbBytes", "maxPersonalSpaceFileBytes"]),
         {:ok, _entry} <- Limits.update_personal_space_limits!(workspace, cap_params) do
      json(conn, Usage.breakdown(workspace.id, conn.assigns.current_user))
    else
      {:error, status} when is_atom(status) ->
        conn |> put_status(status) |> json(%{status: "error", error: Atom.to_string(status)})

      {:error, errors} when is_map(errors) ->
        conn |> put_status(:unprocessable_entity) |> json(%{status: "error", errors: errors})
    end
  end

  defp member_workspace(conn, workspace_id) do
    user = conn.assigns.current_user
    workspace = Workspaces.get_workspace!(workspace_id)

    if user.workspace_id == workspace.id and Authz.can?(user, :view, workspace),
      do: {:ok, workspace},
      else: {:error, :forbidden}
  rescue
    Ecto.NoResultsError -> {:error, :not_found}
    Ecto.Query.CastError -> {:error, :not_found}
  end

  defp manageable_workspace(conn, workspace_id) do
    workspace = Workspaces.get_workspace!(workspace_id)

    if Authz.can?(conn.assigns.current_user, :manage_workspace, workspace),
      do: {:ok, workspace},
      else: {:error, :forbidden}
  rescue
    Ecto.NoResultsError -> {:error, :not_found}
    Ecto.Query.CastError -> {:error, :not_found}
  end
end
