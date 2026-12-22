defmodule BackendWeb.CellControlController do
  @moduledoc """
  Internal Cell Control API (`/internal/cell/v1/*`) used by a SaaS management / billing
  control plane to inspect cell health & usage and push workspace limits and states.

  Disabled (404) unless `CELL_CONTROL_SECRET` is configured.
  """

  use BackendWeb, :controller

  import Ecto.Query

  alias Backend.{Limits, Repo, Usage}
  alias Backend.Usage.WorkspaceUsage
  alias Backend.Workspaces.Workspace

  def health(conn, _params) do
    workspaces_count = Repo.aggregate(Workspace, :count, :id)

    {db_bytes, file_bytes} =
      Repo.one(
        from u in WorkspaceUsage,
          select: {coalesce(sum(u.db_bytes), 0), coalesce(sum(u.file_bytes), 0)}
      ) || {0, 0}

    json(conn, %{
      status: "ok",
      workspacesCount: workspaces_count,
      dbBytes: to_int(db_bytes),
      fileBytes: to_int(file_bytes),
      timestamp: DateTime.utc_now()
    })
  end

  def show_limits(conn, %{"workspace_id" => workspace_id}) do
    with {:ok, _workspace} <- fetch_workspace(workspace_id) do
      json(conn, Limits.serialize_entry(Limits.fetch(workspace_id)))
    end
  end

  def update_limits(conn, %{"workspace_id" => workspace_id} = params) do
    with {:ok, _workspace} <- fetch_workspace(workspace_id) do
      replace? = params["replace"] == true

      limit_params =
        case Map.get(params, "limits") do
          map when is_map(map) -> map
          _ -> Map.drop(params, ["workspace_id", "replace"])
        end

      entry = Limits.update_workspace_limits!(workspace_id, limit_params, replace: replace?)
      json(conn, Limits.serialize_entry(entry))
    end
  rescue
    error in ArgumentError ->
      conn |> put_status(:unprocessable_entity) |> json(%{status: "error", error: Exception.message(error)})
  end

  def update_state(conn, %{"workspace_id" => workspace_id, "state" => state}) do
    with {:ok, _workspace} <- fetch_workspace(workspace_id) do
      entry = Limits.update_workspace_state!(workspace_id, state)
      json(conn, Limits.serialize_entry(entry))
    end
  rescue
    error in ArgumentError ->
      conn |> put_status(:unprocessable_entity) |> json(%{status: "error", error: Exception.message(error)})
  end

  def update_state(conn, _params) do
    conn |> put_status(:bad_request) |> json(%{status: "error", error: "state is required"})
  end

  def show_usage(conn, %{"workspace_id" => workspace_id} = params) do
    with {:ok, _workspace} <- fetch_workspace(workspace_id) do
      reconcile? = Map.get(params, "reconcile") in [true, "true", "1"]
      json(conn, Usage.breakdown_for_control_plane(workspace_id, reconcile: reconcile?))
    end
  end

  defp fetch_workspace(workspace_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(workspace_id),
         %Workspace{} = workspace <- Repo.get(Workspace, uuid) do
      {:ok, workspace}
    else
      _ ->
        {:error, :not_found}
    end
  end

  def action(conn, _) do
    case apply(__MODULE__, action_name(conn), [conn, conn.params]) do
      {:error, :not_found} ->
        conn |> put_status(:not_found) |> json(%{status: "error", error: "workspace not found"})

      %Plug.Conn{} = conn ->
        conn
    end
  end

  defp to_int(%Decimal{} = d), do: Decimal.to_integer(d)
  defp to_int(n) when is_integer(n), do: n
  defp to_int(_), do: 0
end
