defmodule BackendWeb.ViewSettingsControllerTest do
  @moduledoc "Presentation view settings, usable views, view state, and table-level view access."
  use BackendWeb.ConnCase

  alias Backend.{Accounts, Blocks, Permissions, Repo, Tables}
  alias Backend.Blocks.Block
  alias Backend.Permissions.Role

  setup do
    {:ok, {owner, workspace, _identity, root}} =
      Accounts.register_workspace(%{
        name: "Owner",
        email: "owner-#{System.unique_integer([:positive])}@example.local",
        password: "very-secure-password",
        workspace_name: "ViewSettings"
      })

    {:ok, _} = Permissions.update_resource(owner, root, %{permissionMode: "restricted"})
    table = Blocks.create_child!(root, owner, %{type: :table, text: "Items"})
    Tables.ensure_required_fields!(workspace.id, owner.id, table.id)

    view =
      Blocks.create_child!(Repo.get!(Block, table.id), owner, %{
        type: :table_view,
        text: "All items",
        properties: %{"viewType" => "grid", "tableBlockId" => table.id}
      })

    {:ok, {member, _}} =
      Accounts.register_workspace_user(workspace, %{
        name: "Member",
        email: "member-#{System.unique_integer([:positive])}@example.local",
        password: "very-secure-password",
        account_type: "member"
      })

    owner_token = Accounts.generate_workspace_session(owner)
    member_token = Accounts.generate_workspace_session(member)

    %{
      owner: owner,
      member: member,
      workspace: workspace,
      table: Repo.get!(Block, table.id),
      view: Repo.get!(Block, view.id),
      owner_conn: put_req_header(build_conn(), "authorization", "Bearer #{owner_token}"),
      member_conn: put_req_header(build_conn(), "authorization", "Bearer #{member_token}")
    }
  end

  test "show returns index status for editors and forbids non-editors", ctx do
    body =
      ctx.owner_conn
      |> get("/api/permissions/#{ctx.workspace.id}/views/#{ctx.view.id}")
      |> json_response(200)

    assert body["viewId"] == ctx.view.id
    assert body["tableId"] == ctx.table.id
    assert is_map(body["index"])

    ctx.member_conn
    |> get("/api/permissions/#{ctx.workspace.id}/views/#{ctx.view.id}")
    |> response(403)
  end

  test "usable and state reflect table permissions", ctx do
    # Member has no access yet.
    assert %{"views" => []} =
             ctx.member_conn
             |> get("/api/workspaces/#{ctx.workspace.id}/views")
             |> json_response(200)

    assert %{"state" => "no_access"} =
             ctx.member_conn
             |> get("/api/workspaces/#{ctx.workspace.id}/views/#{ctx.view.id}/state")
             |> json_response(200)

    # Share the table as Viewer: member sees the view in usable and state == usable.
    viewer = Repo.get_by!(Role, workspace_id: ctx.workspace.id, seed_key: "viewer")

    {:ok, _} =
      Permissions.create_binding(ctx.owner, ctx.workspace, %{
        principalType: "user",
        principalId: ctx.member.id,
        roleId: viewer.id,
        scopeType: "resource",
        scopeId: ctx.table.id,
        appliesToChildren: true
      })

    assert %{"views" => [%{"id" => id, "tableId" => table_id}]} =
             ctx.member_conn
             |> get("/api/workspaces/#{ctx.workspace.id}/views")
             |> json_response(200)

    assert id == ctx.view.id
    assert table_id == ctx.table.id

    assert %{"state" => "usable"} =
             ctx.member_conn
             |> get("/api/workspaces/#{ctx.workspace.id}/views/#{ctx.view.id}/state")
             |> json_response(200)

    # Soft-deleting the view reports state == deleted.
    ctx.view |> Block.system_changeset(%{alive: false}) |> Repo.update!()

    assert %{"state" => "deleted"} =
             ctx.member_conn
             |> get("/api/workspaces/#{ctx.workspace.id}/views/#{ctx.view.id}/state")
             |> json_response(200)
  end
end
