defmodule BackendWeb.AuthorizationController do
  use BackendWeb, :controller

  import Ecto.Query

  alias Backend.Accounts.WorkspaceUser
  alias Backend.Blocks.Block
  alias Backend.Permissions.Space
  alias Backend.{Authz, Repo, Workspaces}

  @max_scopes 500

  def effective(conn, %{"workspace_id" => workspace_id, "scopes" => scopes})
      when is_list(scopes) do
    user = conn.assigns.current_user
    workspace = Workspaces.get_workspace!(workspace_id)

    unless user.workspace_id == workspace.id and
             Repo.exists?(
               from membership in WorkspaceUser,
                 where:
                   membership.id == ^user.id and membership.workspace_id == ^workspace.id and
                     membership.status == "active"
             ) do
      raise ArgumentError, "workspace access denied"
    end

    if length(scopes) > @max_scopes, do: raise(ArgumentError, "too many authorization scopes")

    {space_ids, resource_ids} = scope_ids(scopes)

    spaces =
      Repo.all(
        from space in Space,
          where: space.workspace_id == ^workspace.id and space.id in ^space_ids
      )

    resources =
      Repo.all(
        from block in Block,
          where:
            block.workspace_id == ^workspace.id and block.id in ^resource_ids and
              block.type in [:page, :table, :table_view, :conversation, :agent, :app]
      )

    json(conn, %{
      access: Authz.access_snapshot(user, workspace, spaces: spaces, resources: resources)
    })
  rescue
    error in [ArgumentError, Ecto.NoResultsError] ->
      conn
      |> put_status(:bad_request)
      |> json(%{status: "error", error: Exception.message(error)})
  end

  def effective(conn, _params) do
    conn
    |> put_status(:bad_request)
    |> json(%{status: "error", error: "scopes must be a list"})
  end

  defp scope_ids(scopes) do
    Enum.reduce(scopes, {[], []}, fn
      %{"type" => "space", "id" => id}, {spaces, resources} when is_binary(id) ->
        {[id | spaces], resources}

      %{"type" => "resource", "id" => id}, {spaces, resources} when is_binary(id) ->
        {spaces, [id | resources]}

      _scope, _ids ->
        raise ArgumentError, "invalid authorization scope"
    end)
  end
end
