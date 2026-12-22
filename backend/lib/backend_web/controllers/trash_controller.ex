defmodule BackendWeb.TrashController do
  @moduledoc "Workspace trash listing, restore, permanent delete, and retention policy."
  use BackendWeb, :controller

  alias Backend.{Authz, Trash, Workspaces}

  def index(conn, %{"workspace_id" => workspace_id} = params) do
    with {:ok, workspace} <- member_workspace(conn, workspace_id) do
      kind =
        case Map.get(params, "kind") do
          k when k in ["all", "pages", "rows"] -> k
          _ -> "all"
        end

      limit =
        case Integer.parse(to_string(Map.get(params, "limit", "100"))) do
          {n, ""} -> n
          _ -> 100
        end

      json(
        conn,
        Trash.list(conn.assigns.current_user, workspace,
          q: Map.get(params, "q", ""),
          kind: kind,
          limit: limit
        )
      )
    else
      {:error, status} -> render_status(conn, status)
    end
  end

  def show_settings(conn, %{"workspace_id" => workspace_id}) do
    with {:ok, workspace} <- admin_workspace(conn, workspace_id) do
      json(conn, Trash.serialize_settings(workspace))
    else
      {:error, status} -> render_status(conn, status)
    end
  end

  def update_settings(conn, %{"workspace_id" => workspace_id} = params) do
    with {:ok, workspace} <- admin_workspace(conn, workspace_id),
         {:ok, updated} <- Trash.update_settings(workspace, params) do
      json(conn, Trash.serialize_settings(updated))
    else
      {:error, status} when is_atom(status) ->
        render_status(conn, status)

      {:error, %Ecto.Changeset{} = changeset} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{status: "error", error: inspect(changeset.errors)})

      {:error, errors} when is_map(errors) ->
        conn |> put_status(:unprocessable_entity) |> json(%{status: "error", errors: errors})
    end
  end

  def restore(conn, %{"workspace_id" => workspace_id, "kind" => kind, "id" => id}) do
    with {:ok, workspace} <- member_workspace(conn, workspace_id),
         {:ok, restored} <- do_restore(kind, conn.assigns.current_user, workspace, id) do
      json(conn, %{status: "ok", restored: restored})
    else
      {:error, status} when is_atom(status) -> render_status(conn, status)
    end
  end

  def delete(conn, %{"workspace_id" => workspace_id, "kind" => kind, "id" => id}) do
    with {:ok, workspace} <- member_workspace(conn, workspace_id),
         {:ok, deleted} <- do_delete(kind, conn.assigns.current_user, workspace, id) do
      json(conn, %{status: "ok", deleted: deleted})
    else
      {:error, status} when is_atom(status) -> render_status(conn, status)
    end
  end

  defp do_restore("block", user, workspace, id), do: Trash.restore_block(user, workspace, id)
  defp do_restore("row", user, workspace, id), do: Trash.restore_row(user, workspace, id)
  defp do_restore(_, _user, _workspace, _id), do: {:error, :bad_request}

  defp do_delete("block", user, workspace, id),
    do: Trash.permanently_delete_block(user, workspace, id)

  defp do_delete("row", user, workspace, id),
    do: Trash.permanently_delete_row(user, workspace, id)

  defp do_delete(_, _user, _workspace, _id), do: {:error, :bad_request}

  defp member_workspace(conn, workspace_id) do
    workspace = Workspaces.get_workspace!(workspace_id)
    user = conn.assigns.current_user

    if user.workspace_id == workspace.id do
      {:ok, workspace}
    else
      {:error, :forbidden}
    end
  rescue
    Ecto.NoResultsError -> {:error, :not_found}
    Ecto.Query.CastError -> {:error, :not_found}
  end

  defp admin_workspace(conn, workspace_id) do
    with {:ok, workspace} <- member_workspace(conn, workspace_id) do
      if Authz.can?(conn.assigns.current_user, :manage_workspace, workspace),
        do: {:ok, workspace},
        else: {:error, :forbidden}
    end
  end

  defp render_status(conn, :restore_parent_first) do
    conn
    |> put_status(:unprocessable_entity)
    |> json(%{
      status: "error",
      code: "restore_parent_first",
      error: "Restore the restricted parent page first before restoring this item."
    })
  end

  defp render_status(conn, status) do
    conn |> put_status(status) |> json(%{status: "error", error: Atom.to_string(status)})
  end
end
