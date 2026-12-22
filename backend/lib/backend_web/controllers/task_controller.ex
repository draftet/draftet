defmodule BackendWeb.TaskController do
  use BackendWeb, :controller

  import Ecto.Query

  alias Backend.Blocks.Block
  alias Backend.{Authz, Repo, Tasks, Workspaces}

  def index(conn, %{"workspaceId" => workspace_id} = params) do
    user = conn.assigns.current_user
    workspace = Workspaces.get_workspace!(workspace_id)

    if Authz.can?(user, :read, workspace) do
      payload = Tasks.serialize_workspace(workspace_id, user, params)

      table_ids =
        (payload.sources ++ payload.availableSources)
        |> Enum.map(& &1.tableId)
        |> Enum.uniq()

      tables =
        Repo.all(
          from block in Block,
            where: block.workspace_id == ^workspace.id and block.id in ^table_ids
        )

      json(
        conn,
        Map.put(payload, :access, Authz.access_snapshot(user, workspace, resources: tables))
      )
    else
      conn
      |> put_status(:forbidden)
      |> json(%{status: "error", error: "workspace access denied"})
    end
  rescue
    error in [ArgumentError, Ecto.NoResultsError] ->
      conn
      |> put_status(:bad_request)
      |> json(%{status: "error", error: Exception.message(error)})
  end

  def index(conn, _params) do
    conn
    |> put_status(:bad_request)
    |> json(%{status: "error", error: "workspaceId is required"})
  end

  def subtasks(conn, %{"id" => task_id, "workspaceId" => workspace_id}) do
    user = conn.assigns.current_user
    workspace = Workspaces.get_workspace!(workspace_id)

    if Authz.can?(user, :read, workspace) do
      case Tasks.list_subtasks(workspace_id, user, task_id) do
        {:ok, payload} ->
          json(conn, payload)

        {:error, :forbidden} ->
          conn
          |> put_status(:forbidden)
          |> json(%{status: "error", error: "task access denied"})

        {:error, _reason} ->
          conn
          |> put_status(:not_found)
          |> json(%{status: "error", error: "task not found"})
      end
    else
      conn
      |> put_status(:forbidden)
      |> json(%{status: "error", error: "workspace access denied"})
    end
  rescue
    error in [ArgumentError, Ecto.NoResultsError] ->
      conn
      |> put_status(:bad_request)
      |> json(%{status: "error", error: Exception.message(error)})
  end

  def subtasks(conn, _params) do
    conn
    |> put_status(:bad_request)
    |> json(%{status: "error", error: "workspaceId is required"})
  end

  def create_view(conn, %{"workspaceId" => workspace_id} = params) do
    user = conn.assigns.current_user
    workspace = Workspaces.get_workspace!(workspace_id)

    if Authz.can?(user, :read, workspace) do
      case Tasks.create_view(workspace.id, user.id, params) do
        {:ok, view} ->
          conn
          |> put_status(:created)
          |> json(%{view: Tasks.serialize_view(view)})

        {:error, %Ecto.Changeset{} = changeset} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{status: "error", error: format_changeset_error(changeset)})
      end
    else
      conn
      |> put_status(:forbidden)
      |> json(%{status: "error", error: "workspace access denied"})
    end
  rescue
    error in [ArgumentError, Ecto.NoResultsError] ->
      conn
      |> put_status(:bad_request)
      |> json(%{status: "error", error: Exception.message(error)})
  end

  def create_view(conn, _params) do
    conn
    |> put_status(:bad_request)
    |> json(%{status: "error", error: "workspaceId is required"})
  end

  def update_view(conn, %{"id" => view_id, "workspaceId" => workspace_id} = params) do
    user = conn.assigns.current_user
    workspace = Workspaces.get_workspace!(workspace_id)

    if Authz.can?(user, :read, workspace) do
      case Tasks.update_view(workspace.id, user.id, view_id, params) do
        {:ok, view} ->
          json(conn, %{view: Tasks.serialize_view(view)})

        {:error, :not_found} ->
          conn
          |> put_status(:not_found)
          |> json(%{status: "error", error: "task view not found"})

        {:error, %Ecto.Changeset{} = changeset} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{status: "error", error: format_changeset_error(changeset)})
      end
    else
      conn
      |> put_status(:forbidden)
      |> json(%{status: "error", error: "workspace access denied"})
    end
  rescue
    error in [ArgumentError, Ecto.NoResultsError] ->
      conn
      |> put_status(:bad_request)
      |> json(%{status: "error", error: Exception.message(error)})
  end

  def update_view(conn, _params) do
    conn
    |> put_status(:bad_request)
    |> json(%{status: "error", error: "workspaceId is required"})
  end

  def delete_view(conn, %{"id" => view_id, "workspaceId" => workspace_id}) do
    user = conn.assigns.current_user
    workspace = Workspaces.get_workspace!(workspace_id)

    if Authz.can?(user, :read, workspace) do
      case Tasks.delete_view(workspace.id, user.id, view_id) do
        {:ok, _view} ->
          json(conn, %{status: "ok"})

        {:error, :not_found} ->
          conn
          |> put_status(:not_found)
          |> json(%{status: "error", error: "task view not found"})
      end
    else
      conn
      |> put_status(:forbidden)
      |> json(%{status: "error", error: "workspace access denied"})
    end
  rescue
    error in [ArgumentError, Ecto.NoResultsError] ->
      conn
      |> put_status(:bad_request)
      |> json(%{status: "error", error: Exception.message(error)})
  end

  def delete_view(conn, _params) do
    conn
    |> put_status(:bad_request)
    |> json(%{status: "error", error: "workspaceId is required"})
  end

  def reorder_views(conn, %{"workspaceId" => workspace_id, "viewIds" => view_ids})
      when is_list(view_ids) do
    user = conn.assigns.current_user
    workspace = Workspaces.get_workspace!(workspace_id)

    if Authz.can?(user, :read, workspace) do
      {:ok, views} = Tasks.reorder_views(workspace.id, user.id, view_ids)
      json(conn, %{views: Enum.map(views, &Tasks.serialize_view/1)})
    else
      conn
      |> put_status(:forbidden)
      |> json(%{status: "error", error: "workspace access denied"})
    end
  rescue
    error in [ArgumentError, Ecto.NoResultsError] ->
      conn
      |> put_status(:bad_request)
      |> json(%{status: "error", error: Exception.message(error)})
  end

  def reorder_views(conn, _params) do
    conn
    |> put_status(:bad_request)
    |> json(%{status: "error", error: "workspaceId and viewIds are required"})
  end

  defp format_changeset_error(changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {msg, opts} ->
      Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
    |> Enum.map_join(", ", fn {field, msgs} -> "#{field} #{Enum.join(msgs, ", ")}" end)
  end
end
