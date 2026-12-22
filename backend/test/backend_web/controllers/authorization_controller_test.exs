defmodule BackendWeb.AuthorizationControllerTest do
  use BackendWeb.ConnCase

  alias Backend.{Blocks, Permissions}

  test "POST /api/authorization/:workspace_id/effective returns server-computed scope masks", %{
    conn: conn
  } do
    %{workspace: workspace, user: owner} =
      register_and_log_in_user(build_conn(), %{email: "access-owner@example.local"})

    page = Blocks.create_root_page!(workspace, owner, "Shared page")
    space = Permissions.first_shared_space!(workspace.id)
    page_id = page.id
    space_id = space.id

    %{conn: member_conn} =
      register_and_log_in_user(conn, %{
        workspace: workspace,
        email: "access-viewer@example.local",
        role: "member"
      })

    response =
      member_conn
      |> post(~p"/api/authorization/#{workspace.id}/effective", %{
        scopes: [
          %{type: "space", id: space.id},
          %{type: "resource", id: page.id}
        ]
      })
      |> json_response(200)

    assert %{
             "capabilitySchema" => 1,
             "spaces" => %{^space_id => "0x400001"},
             "resources" => %{^page_id => "0x400001"}
           } = response["access"]
  end

  test "effective scope lookup answers for table views", %{conn: conn} do
    %{conn: conn, workspace: workspace, user: owner} =
      register_and_log_in_user(conn, %{email: "access-views@example.local"})

    root = Blocks.create_root_page!(workspace, owner, "Root")
    table = Blocks.create_child!(root, owner, %{type: :table, text: "Table"})

    view =
      Blocks.create_child!(table, owner, %{
        type: :table_view,
        text: "View",
        properties: %{"viewType" => "grid", "tableBlockId" => table.id}
      })

    view_id = view.id

    response =
      conn
      |> post(~p"/api/authorization/#{workspace.id}/effective", %{
        scopes: [%{type: "resource", id: view.id}]
      })
      |> json_response(200)

    expected = Backend.Authz.effective_capability_mask(owner, view)
    assert Backend.Permissions.Capabilities.includes?(expected, :edit_content)
    assert response["access"]["resources"] == %{view_id => Backend.Authz.encode_mask(expected)}
  end

  test "effective scope lookup rejects resources from another workspace", %{conn: conn} do
    %{conn: conn, workspace: workspace} = register_and_log_in_user(conn)

    %{workspace: other_workspace, user: other_owner} =
      register_and_log_in_user(build_conn(), %{email: "other-access-owner@example.local"})

    other_page = Blocks.create_root_page!(other_workspace, other_owner, "Other page")

    response =
      conn
      |> post(~p"/api/authorization/#{workspace.id}/effective", %{
        scopes: [%{type: "resource", id: other_page.id}]
      })
      |> json_response(200)

    assert response["access"]["resources"] == %{}
  end
end
