defmodule BackendWeb.CellConflictController do
  use BackendWeb, :controller

  alias Backend.{Authz, Workspaces}
  alias Backend.Tables.CellConflicts

  def index(conn, %{"workspace_id" => workspace_id}) do
    user = conn.assigns.current_user

    with {:ok, workspace_id} <- Ecto.UUID.cast(workspace_id),
         true <- Authz.can?(user, :view, Workspaces.get_workspace!(workspace_id)) do
      json(conn, %{conflicts: CellConflicts.list(user, workspace_id)})
    else
      _ -> forbidden(conn)
    end
  rescue
    Ecto.NoResultsError -> forbidden(conn)
  end

  def delete(conn, %{"id" => id}) do
    case Ecto.UUID.cast(id) do
      {:ok, id} ->
        CellConflicts.dismiss(conn.assigns.current_user, id)
        send_resp(conn, :no_content, "")

      :error ->
        conn |> put_status(:bad_request) |> json(%{error: "invalid conflict id"})
    end
  end

  defp forbidden(conn), do: conn |> put_status(:forbidden) |> json(%{error: "forbidden"})
end
