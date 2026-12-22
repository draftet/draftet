defmodule BackendWeb.BootstrapControllerTest do
  use BackendWeb.ConnCase

  alias Backend.Blocks

  test "GET /api/bootstrap requires authentication", %{conn: conn} do
    conn = get(conn, ~p"/api/bootstrap")

    assert %{"status" => "error", "error" => "authentication required"} =
             json_response(conn, 401)
  end

  test "GET /api/bootstrap loads an existing workspace without creating a system user", %{
    conn: conn
  } do
    %{conn: conn, user: user, workspace: workspace} = register_and_log_in_user(conn)
    root = Blocks.create_root_page!(workspace, user, "Workspace Root")

    conn = get(conn, ~p"/api/bootstrap")

    assert %{
             "access" => %{
               "capabilitySchema" => 1,
               "workspace" => workspace_mask,
               "resources" => resources
             },
             "workspace" => %{"id" => workspace_id},
             "actor" => %{"id" => actor_id},
             "root" => %{"id" => root_id}
           } = json_response(conn, 200)

    assert workspace_id == workspace.id
    assert actor_id == user.id
    assert root_id == root.id
    assert String.starts_with?(workspace_mask, "0x")
    assert String.starts_with?(resources[root.id], "0x")
  end
end
