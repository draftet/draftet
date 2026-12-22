defmodule BackendWeb.BootstrapController do
  use BackendWeb, :controller

  alias Backend.{Authz, Blocks, Events}

  def show(conn, params) do
    user = conn.assigns.current_user
    workspace = workspace_for_bootstrap!(user, Map.get(params, "workspaceId"))
    unless Authz.can?(user, :view, workspace), do: raise(ArgumentError, "workspace access denied")
    event_cursor = Events.latest_sequence(workspace.id)

    root = Blocks.first_accessible_page!(workspace, user)
    children = root.id |> Blocks.list_children() |> Authz.filter_viewable_blocks(user)

    json(
      conn,
      %{
        workspace: %{id: workspace.id, name: workspace.name, slug: workspace.slug},
        actor: %{id: user.id, name: user.name, email: user.email},
        root: Blocks.serialize(root),
        blocks: Enum.map(children, &Blocks.serialize/1),
        eventCursor: event_cursor,
        usage: Backend.Usage.summary(workspace.id),
        access:
          Authz.access_snapshot(user, workspace,
            resources: structural_resources([root | children])
          )
      }
    )
  rescue
    error in [ArgumentError, Ecto.NoResultsError] ->
      conn
      |> put_status(:bad_request)
      |> json(%{status: "error", error: Exception.message(error)})
  end

  defp workspace_for_bootstrap!(user, nil), do: user.workspace

  defp workspace_for_bootstrap!(user, workspace_id) do
    if user.workspace_id == workspace_id,
      do: user.workspace,
      else: raise(ArgumentError, "workspace session mismatch")
  end

  defp structural_resources(blocks) do
    Enum.filter(
      blocks,
      &(&1.type in [:page, :table, :table_view, :conversation, :agent, :app])
    )
  end
end
