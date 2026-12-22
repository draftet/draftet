defmodule BackendWeb.SidebarControllerTest do
  use BackendWeb.ConnCase

  alias Backend.{Blocks, Permissions, Repo, Sidebar}
  alias Backend.Blocks.Block

  test "GET /api/sidebar requires authentication", %{conn: conn} do
    conn = get(conn, ~p"/api/sidebar", %{workspaceId: Ecto.UUID.generate()})

    assert %{"status" => "error", "error" => "authentication required"} =
             json_response(conn, 401)
  end

  test "GET /api/sidebar returns a default private section", %{conn: conn} do
    %{conn: conn, workspace: workspace} = register_and_log_in_user(conn)

    conn = get(conn, ~p"/api/sidebar", %{workspaceId: workspace.id})

    response = json_response(conn, 200)
    sections = response["sections"]

    assert %{"capabilitySchema" => 1, "workspace" => "0x" <> _} = response["access"]
    assert map_size(response["access"]["spaces"]) == 2

    assert Enum.any?(
             sections,
             &match?(%{"kind" => "private", "title" => "Private", "items" => []}, &1)
           )

    assert Enum.any?(
             sections,
             &match?(%{"kind" => "space", "title" => "General", "items" => []}, &1)
           )

    assert Enum.any?(
             sections,
             &match?(%{"kind" => "recent", "title" => "Last opened", "items" => []}, &1)
           )
  end

  test "GET /api/sidebar leaves deleted pages out of the last opened", %{conn: conn} do
    %{conn: conn, workspace: workspace, user: user} =
      register_and_log_in_user(conn, %{email: "sidebar-recent@example.local"})

    space = Permissions.first_shared_space!(workspace.id)
    kept = Blocks.create_root_page_in_space!(workspace, user, space, "Kept")
    deleted = Blocks.create_root_page_in_space!(workspace, user, space, "Deleted")

    for page <- [kept, deleted],
        do: Sidebar.record_page_opened!(workspace, user, page.id, DateTime.utc_now())

    Repo.update!(Ecto.Changeset.change(Repo.get!(Block, deleted.id), alive: false))

    recent =
      conn
      |> get(~p"/api/sidebar", %{workspaceId: workspace.id})
      |> json_response(200)
      |> Map.fetch!("sections")
      |> Enum.find(&(&1["kind"] == "recent"))

    assert Enum.map(recent["items"], & &1["pageBlockId"]) == [kept.id]
  end

  test "GET /api/sidebar denies inaccessible workspaces", %{conn: conn} do
    %{workspace: workspace} =
      register_and_log_in_user(build_conn(), %{email: "owner@example.local"})

    %{conn: conn} = register_and_log_in_user(conn, %{email: "other@example.local"})

    conn = get(conn, ~p"/api/sidebar", %{workspaceId: workspace.id})

    assert %{"status" => "error", "error" => "workspace access denied"} =
             json_response(conn, 400)
  end

  test "GET /api/sidebar lists the sections' items, not the pages below them", %{conn: conn} do
    %{conn: conn, workspace: workspace, user: user} =
      register_and_log_in_user(conn, %{email: "sidebar-tree@example.local"})

    personal_space = Permissions.ensure_personal_space!(workspace, user.id)
    parent = Blocks.create_root_page_in_space!(workspace, user, personal_space, "Parent")

    child = Blocks.create_child!(Repo.get!(Block, parent.id), user, %{type: :page, text: "Child"})
    Sidebar.add_page_to_private!(workspace, user, parent.id)

    body = conn |> get(~p"/api/sidebar", %{workspaceId: workspace.id}) |> json_response(200)
    private = Enum.find(body["sections"], &(&1["kind"] == "private"))

    refute Map.has_key?(body, "blocks")
    assert Enum.map(private["items"], & &1["pageBlockId"]) == [parent.id]
    assert Map.has_key?(body["access"]["resources"], parent.id)
    refute Map.has_key?(body["access"]["resources"], child.id)
  end

  test "GET /api/sidebar exposes one section per visible shared Space", %{conn: conn} do
    %{conn: conn, workspace: workspace, user: user} = register_and_log_in_user(conn)
    root = Blocks.create_root_page!(workspace, user, "Root")

    sections =
      conn
      |> get(~p"/api/sidebar", %{workspaceId: workspace.id})
      |> json_response(200)
      |> Map.fetch!("sections")

    space_section = Enum.find(sections, &(&1["kind"] == "space"))
    assert space_section["title"] == "General"
    assert [%{"pageBlockId" => page_id}] = space_section["items"]
    assert page_id == root.id
  end

  test "GET /api/sidebar derives personal resources shared with the current user", %{conn: conn} do
    %{workspace: workspace, user: owner} =
      register_and_log_in_user(build_conn(), %{email: "shared-owner@example.local"})

    personal_space = Permissions.ensure_personal_space!(workspace, owner.id)

    personal_page =
      Blocks.create_root_page_in_space!(workspace, owner, personal_space, "Shared personal page")

    %{conn: member_conn, user: member} =
      register_and_log_in_user(conn, %{
        workspace: workspace,
        email: "shared-reader@example.local",
        role: "member"
      })

    viewer = Permissions.list_roles(workspace.id) |> Enum.find(&(&1.seed_key == "viewer"))

    {:ok, _binding} =
      Permissions.create_binding(owner, workspace, %{
        principalType: "user",
        principalId: member.id,
        roleId: viewer.id,
        scopeType: "resource",
        scopeId: personal_page.id,
        appliesToChildren: true
      })

    sections =
      member_conn
      |> get(~p"/api/sidebar", %{workspaceId: workspace.id})
      |> json_response(200)
      |> Map.fetch!("sections")

    shared = Enum.find(sections, &(&1["kind"] == "shared"))
    assert [%{"pageBlockId" => page_id}] = shared["items"]
    assert page_id == personal_page.id
  end
end
