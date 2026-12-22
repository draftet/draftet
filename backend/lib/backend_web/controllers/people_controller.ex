defmodule BackendWeb.PeopleController do
  use BackendWeb, :controller

  alias Backend.{Authz, People, Repo}
  alias Backend.Blocks.Block
  alias Backend.Messages.Conversation

  def index(conn, %{"workspace_id" => workspace_id, "resourceId" => resource_id} = params) do
    user = conn.assigns.current_user

    with true <- user.workspace_id == workspace_id,
         resource when not is_nil(resource) <- resource(workspace_id, resource_id) do
      query = Map.get(params, "query", "")
      opts = [limit: parse_limit(Map.get(params, "limit"))]

      people =
        if params["mode"] == "share" do
          if can_share?(user, resource),
            do: People.search_share_targets(user, resource, query, opts),
            else: []
        else
          People.search(user, resource, query, opts)
        end

      json(conn, %{people: Enum.map(people, &People.serialize/1)})
    else
      _ -> conn |> put_status(:not_found) |> json(%{error: "resource not found"})
    end
  end

  def index(conn, _params),
    do: conn |> put_status(:bad_request) |> json(%{error: "resourceId is required"})

  defp can_share?(user, %Conversation{} = conv) do
    Authz.with_cache(fn ->
      Authz.can_conversation?(user, :share_resource, conv) or
        Authz.can_conversation?(user, :manage_resource_permissions, conv)
    end)
  end

  defp can_share?(user, %Block{} = block) do
    Authz.with_cache(fn ->
      Authz.can?(user, :share_resource, block) or
        Authz.can?(user, :manage_resource_permissions, block)
    end)
  end

  defp resource(workspace_id, resource_id) do
    Repo.get_by(Conversation, workspace_id: workspace_id, id: resource_id) ||
      Repo.get_by(Block, workspace_id: workspace_id, id: resource_id)
  end

  defp parse_limit(nil), do: 20

  defp parse_limit(value) do
    case Integer.parse(to_string(value)) do
      {limit, ""} -> limit
      _ -> 20
    end
  end
end
