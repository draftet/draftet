defmodule BackendWeb.Requests.PageLoadTest do
  use BackendWeb.ConnCase

  alias Backend.Blocks.Block
  alias Backend.Repo
  alias Backend.Workspaces.Workspace

  test "page:load requires authentication", %{conn: conn} do
    conn = request(conn, "page:load", %{pageId: Ecto.UUID.generate()})

    assert %{"status" => "error", "error" => "authentication required"} =
             json_response(conn, 401)
  end

  test "page:load returns 404 for missing pages", %{conn: conn} do
    %{conn: conn} = register_and_log_in_user(conn)

    conn = request(conn, "page:load", %{pageId: Ecto.UUID.generate()})

    assert %{"status" => "error", "error" => "page not found"} = json_response(conn, 404)
  end

  test "page:load returns the page's blocks including soft deletes", %{
    conn: conn
  } do
    workspace = Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "Demo Workspace"}))

    %{conn: conn, user: user} =
      register_and_log_in_user(conn, %{workspace: workspace, email: "sync@example.local"})

    page = insert_block!(workspace, user, %{type: :page})
    child = insert_block!(workspace, user, %{parent_id: page.id, alive: false})
    grandchild = insert_block!(workspace, user, %{parent_id: child.id})

    conn = request(conn, "page:load", %{pageId: page.id})

    assert %{
             "pageId" => page_id,
             "blocks" => blocks,
             "access" => %{"resources" => resources}
           } = json_response(conn, 200)

    assert page_id == page.id
    assert String.starts_with?(resources[page.id], "0x")

    assert Enum.map(blocks, & &1["id"]) |> Enum.sort() ==
             Enum.sort([page.id, child.id, grandchild.id])

    assert Enum.find(blocks, &(&1["id"] == child.id))["alive"] == false
  end

  defp insert_block!(workspace, user, attrs) do
    Repo.insert!(
      Block.system_changeset(
        %Block{},
        Map.merge(
          %{
            workspace_id: workspace.id,
            space_id: Backend.Permissions.first_shared_space!(workspace.id).id,
            type: :text,
            alive: true,
            children: [],
            properties: %{},
            created_by: user.id,
            updated_by: user.id
          },
          attrs
        )
      )
    )
  end
end
