defmodule BackendWeb.CliControllerTest do
  use BackendWeb.ConnCase

  alias Backend.{Accounts, Blocks, Permissions, Tables}

  defp authed_conn(user) do
    token = Accounts.generate_workspace_session(user)
    put_req_header(build_conn(), "authorization", "Bearer #{token}")
  end

  defp cli_conn(token) do
    put_req_header(build_conn(), "authorization", "Bearer #{token}")
  end

  setup do
    {:ok, {owner, workspace, _identity, root}} =
      Accounts.register_workspace(%{
        name: "CLI Owner",
        email: "cli-owner-#{System.unique_integer([:positive])}@example.local",
        password: "very-secure-password",
        workspace_name: "CliTest"
      })

    {:ok, {member, _member_identity}} =
      Accounts.register_workspace_user(workspace, %{
        name: "CLI Member",
        email: "cli-member-#{System.unique_integer([:positive])}@example.local",
        password: "very-secure-password",
        account_type: "member"
      })

    {:ok,
     owner: owner,
     member: member,
     workspace: workspace,
     root: root,
     owner_conn: authed_conn(owner),
     member_conn: authed_conn(member)}
  end

  test "device authorization flow mints a single-use CLI token, lists and revokes sessions",
       ctx do
    device =
      build_conn()
      |> post("/api/cli/device-code", %{"label" => "draftet-app on laptop"})
      |> json_response(200)

    assert is_binary(device["deviceCode"])
    assert device["userCode"] =~ ~r/^[A-Z0-9]{4}-[A-Z0-9]{4}$/
    assert device["verificationPath"] =~ "/cli/auth?code="

    # Pending poll returns 202.
    pending =
      build_conn()
      |> post("/api/cli/device-token", %{"deviceCode" => device["deviceCode"]})
      |> json_response(202)

    assert pending["status"] == "pending"

    # Web user inspects the pending request.
    shown =
      ctx.owner_conn
      |> get("/api/cli/device-code/#{device["userCode"]}")
      |> json_response(200)

    assert shown["request"]["label"] == "draftet-app on laptop"
    assert shown["workspace"]["id"] == ctx.workspace.id
    assert shown["canManageApps"] == true

    # Web user approves the code.
    assert %{"status" => "approved"} =
             ctx.owner_conn
             |> post("/api/cli/device-code/#{device["userCode"]}/approve")
             |> json_response(200)

    # First poll after approval issues the dk_cli_ token once.
    issued =
      build_conn()
      |> post("/api/cli/device-token", %{"deviceCode" => device["deviceCode"]})
      |> json_response(200)

    assert issued["status"] == "approved"
    assert String.starts_with?(issued["token"], "dk_cli_")
    assert issued["workspace"]["id"] == ctx.workspace.id
    assert issued["user"]["id"] == ctx.owner.id

    # Second poll of the consumed device code returns 410 Gone.
    assert build_conn()
           |> post("/api/cli/device-token", %{"deviceCode" => device["deviceCode"]})
           |> json_response(410)

    # Token shows up in user's CLI logins list.
    %{"tokens" => [listed]} =
      ctx.owner_conn
      |> get("/api/cli/tokens")
      |> json_response(200)

    assert listed["id"] == issued["tokenId"]
    assert listed["label"] == "draftet-app on laptop"

    # whoami works with the issued token.
    who =
      cli_conn(issued["token"])
      |> get("/api/cli/v1/whoami")
      |> json_response(200)

    assert who["user"]["id"] == ctx.owner.id
    assert who["canManageApps"] == true

    # Revoking the token from Settings immediately invalidates it.
    assert ctx.owner_conn
           |> delete("/api/cli/tokens/#{listed["id"]}")
           |> json_response(200)

    assert cli_conn(issued["token"])
           |> get("/api/cli/v1/whoami")
           |> json_response(401)
  end

  test "denying a device code returns 403 access_denied to the polling CLI", ctx do
    device =
      build_conn()
      |> post("/api/cli/device-code", %{"label" => "draftet-app on unknown"})
      |> json_response(200)

    assert %{"status" => "denied"} =
             ctx.owner_conn
             |> post("/api/cli/device-code/#{device["userCode"]}/deny")
             |> json_response(200)

    denied =
      build_conn()
      |> post("/api/cli/device-token", %{"deviceCode" => device["deviceCode"]})
      |> json_response(403)

    assert denied["code"] == "access_denied"
  end

  test "CLI token can create apps, share tables, deploy, call functions, and log out", ctx do
    device =
      build_conn()
      |> post("/api/cli/device-code", %{"label" => "devbox"})
      |> json_response(200)

    ctx.owner_conn
    |> post("/api/cli/device-code/#{device["userCode"]}/approve")
    |> json_response(200)

    %{"token" => token} =
      build_conn()
      |> post("/api/cli/device-token", %{"deviceCode" => device["deviceCode"]})
      |> json_response(200)

    # Create a workspace table to share later.
    ext_table = Blocks.create_child!(ctx.root, ctx.owner, %{type: :table, text: "Inventory"})
    Tables.ensure_required_fields!(ctx.workspace.id, ctx.owner.id, ext_table.id)

    # Create a new app via CLI with emoji icon.
    %{"app" => app} =
      cli_conn(token)
      |> post("/api/cli/v1/apps", %{"name" => "Warehouse App", "icon" => "📦"})
      |> json_response(201)

    assert app["name"] == "Warehouse App"
    assert app["icon"] == "📦"
    assert Blocks.get_block!(app["id"]).properties["icon"] == "📦"

    # List apps includes the newly created app.
    %{"apps" => apps} =
      cli_conn(token)
      |> get("/api/cli/v1/apps")
      |> json_response(200)

    assert Enum.any?(apps, &(&1["id"] == app["id"] and &1["canEdit"] == true))

    # Share the workspace table read-only with the app via CLI.
    %{"tables" => shareable} =
      cli_conn(token)
      |> get("/api/cli/v1/apps/#{app["id"]}/tables")
      |> json_response(200)

    assert Enum.any?(shareable, &(&1["tableId"] == ext_table.id))

    assert %{"status" => "ok", "access" => "read"} =
             cli_conn(token)
             |> post("/api/cli/v1/apps/#{app["id"]}/tables/#{ext_table.id}/share", %{
               "access" => "read"
             })
             |> json_response(200)

    # Deploy using the CLI token directly (no DRAFTET_DEPLOY_KEY needed).
    deploy =
      cli_conn(token)
      |> post("/api/app/v1/#{app["id"]}/deploy", %{
        "functions" => """
        export const who = appQuery((ctx) => ctx.auth?.email ?? null);
        export const secret = internalQuery(() => "ok");
        """
      })
      |> json_response(200)

    assert deploy["deployment"]["version"] == 1

    # Call both app and internal functions with the CLI token (`ctx.auth` = owner).
    who_res =
      cli_conn(token)
      |> post("/api/app/v1/#{app["id"]}/query", %{"name" => "who", "args" => %{}})
      |> json_response(200)

    assert who_res["result"] == ctx.owner.email

    int_res =
      cli_conn(token)
      |> post("/api/app/v1/#{app["id"]}/query", %{"name" => "secret", "args" => %{}})
      |> json_response(200)

    assert int_res["result"] == "ok"

    # Logout revokes the CLI token server-side.
    assert cli_conn(token) |> post("/api/cli/v1/logout") |> json_response(200)
    assert cli_conn(token) |> get("/api/cli/v1/whoami") |> json_response(401)
  end

  test "CLI token enforces live :manage_apps permission", ctx do
    # Remove any manage_apps capability from regular member (ensure member cannot manage apps).
    {:ok, viewer_role} =
      Permissions.create_role(ctx.owner, ctx.workspace, %{
        name: "Plain Viewer",
        capabilities: ["view"]
      })

    assert viewer_role

    device =
      build_conn()
      |> post("/api/cli/device-code", %{"label" => "member-laptop"})
      |> json_response(200)

    ctx.member_conn
    |> post("/api/cli/device-code/#{device["userCode"]}/approve")
    |> json_response(200)

    %{"token" => member_token, "canManageApps" => can_manage} =
      build_conn()
      |> post("/api/cli/device-token", %{"deviceCode" => device["deviceCode"]})
      |> json_response(200)

    refute can_manage

    assert cli_conn(member_token)
           |> post("/api/cli/v1/apps", %{"name" => "Blocked App"})
           |> json_response(403)
  end

  test "CLI list_apps redacts Space names the viewer cannot view", ctx do
    %{conn: guest_conn, user: guest} =
      register_and_log_in_user(build_conn(), %{
        workspace: ctx.workspace,
        email: "cli-guest@example.local",
        role: "guest"
      })

    {:ok, secret_space} =
      Permissions.create_space(ctx.owner, ctx.workspace, %{name: "Layoffs 2027"})

    secret_root =
      Blocks.create_root_page_in_space!(ctx.workspace, ctx.owner, secret_space, "Secret Root")

    app_block =
      Blocks.create_child!(secret_root, ctx.owner, %{type: :app, text: "Shared App"})

    viewer_role = Enum.find(Permissions.list_roles(ctx.workspace.id), &(&1.seed_key == "viewer"))

    {:ok, _} =
      Permissions.create_binding(ctx.owner, ctx.workspace, %{
        "principalType" => "user",
        "principalId" => guest.id,
        "roleId" => viewer_role.id,
        "scopeType" => "resource",
        "scopeId" => app_block.id
      })

    device =
      build_conn()
      |> post("/api/cli/device-code", %{"label" => "guest-laptop"})
      |> json_response(200)

    guest_conn
    |> post("/api/cli/device-code/#{device["userCode"]}/approve")
    |> json_response(200)

    %{"token" => guest_token} =
      build_conn()
      |> post("/api/cli/device-token", %{"deviceCode" => device["deviceCode"]})
      |> json_response(200)

    %{"apps" => apps} =
      cli_conn(guest_token)
      |> get("/api/cli/v1/apps")
      |> json_response(200)

    listed = Enum.find(apps, &(&1["id"] == app_block.id))
    assert listed != nil
    refute listed["spaceName"] == "Layoffs 2027"
    assert listed["spaceName"] == "Workspace space"
  end
end
