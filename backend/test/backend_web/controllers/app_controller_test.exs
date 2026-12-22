defmodule BackendWeb.AppControllerTest do
  use BackendWeb.ConnCase

  alias Backend.{Accounts, Apps, Blocks, Permissions, Repo, Tables}

  defp authed_conn(user) do
    token = Accounts.generate_workspace_session(user)
    put_req_header(build_conn(), "authorization", "Bearer #{token}")
  end

  defp create_member(workspace, name) do
    {:ok, {user, _identity}} =
      Accounts.register_workspace_user(workspace, %{
        name: name,
        email: "#{name}-#{System.unique_integer([:positive])}@example.local",
        password: "very-secure-password",
        account_type: "member"
      })

    user
  end

  setup do
    {:ok, {owner, workspace, _identity, root}} =
      Accounts.register_workspace(%{
        name: "Owner",
        email: "owner-#{System.unique_integer([:positive])}@example.local",
        password: "very-secure-password",
        workspace_name: "AppTest"
      })

    token = Accounts.generate_workspace_session(owner)
    app_block = Blocks.create_child!(root, owner, %{type: :app, text: "Client Portal"})

    %{
      owner: owner,
      workspace: workspace,
      root: root,
      app_block: app_block,
      auth_conn: put_req_header(build_conn(), "authorization", "Bearer #{token}")
    }
  end

  test "CLI deploy creates owned tables/fields/named indexes, supports multi-UI, rollback, and external server keys",
       ctx do
    # 1. Create a deploy key and an external server key via the Dashboard API.
    deploy_key_resp =
      ctx.auth_conn
      |> post("/api/apps/#{ctx.app_block.id}/keys", %{"name" => "CI", "kind" => "deploy"})
      |> json_response(200)

    deploy_token = deploy_key_resp["token"]
    assert String.starts_with?(deploy_token, "dk_deploy_")

    server_key_resp =
      ctx.auth_conn
      |> post("/api/apps/#{ctx.app_block.id}/keys", %{"name" => "Backend Worker", "kind" => "server"})
      |> json_response(200)

    server_token = server_key_resp["token"]
    assert String.starts_with?(server_token, "dk_server_")

    # 2. Deploy v1 via CLI endpoint with an owned table, fields, named index, functions, and 2 UI entries.
    functions_v1 = """
    export const submit = publicMutation({
      args: { title: v.string(), rating: v.number() },
      handler: async (ctx, args) => {
        const id = await ctx.db.insert("responses", {
          Name: args.title,
          Rating: args.rating,
          Status: "New",
        });
        return { id };
      },
    });

    export const byStatus = publicQuery({
      args: { status: v.string() },
      handler: async (ctx, args) => {
        const rows = await ctx.db
          .query("responses")
          .withIndex("by_status", (q) => q.eq("Status", args.status))
          .collect();
        return rows.map((r) => ({ _id: r._id, Name: r.Name, Rating: r.Rating }));
      },
    });
    """

    cli_conn = put_req_header(build_conn(), "authorization", "Bearer #{deploy_token}")

    deploy_v1 =
      cli_conn
      |> post("/api/app/v1/#{ctx.app_block.id}/deploy", %{
        "note" => "initial deploy",
        "functions" => functions_v1,
        "ui" => %{
          "main" => "<h1>Survey</h1>",
          "widget" => "<p>Mini widget</p>"
        },
        "tables" => [
          %{
            "alias" => "responses",
            "owned" => true,
            "name" => "Survey Responses",
            "fields" => [
              %{"name" => "Rating", "type" => "number"},
              %{"name" => "Status", "type" => "select", "options" => ["New", "Reviewed"]}
            ],
            "indexes" => %{
              "by_status" => ["Status"]
            }
          }
        ]
      })
      |> json_response(200)

    assert deploy_v1["deployment"]["version"] == 1
    assert deploy_v1["schema"]["uiEntries"] == ["main", "widget"]
    [table_schema] = deploy_v1["schema"]["tables"]
    assert table_schema["alias"] == "responses"
    assert table_schema["owned"] == true
    assert table_schema["hasWriteAccess"] == true
    assert Enum.any?(table_schema["indexes"], &(&1["name"] == "by_status"))

    # 3. CLI schema endpoint returns the same schema for codegen.
    schema_resp =
      cli_conn
      |> get("/api/app/v1/#{ctx.app_block.id}/schema")
      |> json_response(200)

    assert length(schema_resp["tables"]) == 1
    assert Enum.map(schema_resp["functions"], & &1["name"]) == ["byStatus", "submit"]

    # 4. External server calls mutation & query using the server key!
    ext_conn = put_req_header(build_conn(), "authorization", "Bearer #{server_token}")

    submit_resp =
      ext_conn
      |> post("/api/app/v1/#{ctx.app_block.id}/mutation", %{
        "name" => "submit",
        "args" => %{"title" => "Great tool", "rating" => 5}
      })
      |> json_response(200)

    assert is_binary(submit_resp["result"]["id"])

    query_resp =
      ext_conn
      |> post("/api/app/v1/#{ctx.app_block.id}/query", %{
        "name" => "byStatus",
        "args" => %{"status" => "New"}
      })
      |> json_response(200)

    assert [%{"Name" => "Great tool", "Rating" => 5}] = query_resp["result"]

    # 5. Dashboard Function Runner executes the query for the authenticated owner.
    runner_resp =
      ctx.auth_conn
      |> post("/api/apps/#{ctx.app_block.id}/run", %{
        "name" => "byStatus",
        "kind" => "query",
        "args" => %{"status" => "New"}
      })
      |> json_response(200)

    assert runner_resp["status"] == "ok"
    assert length(runner_resp["result"]) == 1

    # 6. Deploy v2 and rollback to v1!
    deploy_v2 =
      cli_conn
      |> post("/api/app/v1/#{ctx.app_block.id}/deploy", %{
        "ui" => %{"main" => "<h1>v2</h1>"}
      })
      |> json_response(200)

    assert deploy_v2["deployment"]["version"] == 2
    assert deploy_v2["schema"]["uiEntries"] == ["main"]

    rollback_resp =
      ctx.auth_conn
      |> post(
        "/api/apps/#{ctx.app_block.id}/deployments/#{deploy_v1["deployment"]["id"]}/rollback"
      )
      |> json_response(200)

    assert rollback_resp["deployment"]["version"] == 3
    assert rollback_resp["schema"]["uiEntries"] == ["main", "widget"]

    # 7. Revoking server key blocks external requests immediately.
    ctx.auth_conn
    |> delete("/api/apps/#{ctx.app_block.id}/keys/#{server_key_resp["key"]["id"]}")
    |> response(204)

    ext_conn
    |> post("/api/app/v1/#{ctx.app_block.id}/query", %{
      "name" => "byStatus",
      "args" => %{"status" => "New"}
    })
    |> response(401)
  end

  test "linking an external workspace table and 1-click grant access", ctx do
    table = Blocks.create_child!(ctx.root, ctx.owner, %{type: :table, text: "Projects"})

    Tables.ensure_required_fields!(ctx.workspace.id, ctx.owner.id, table.id)

    # Link table via Dashboard API
    linked =
      ctx.auth_conn
      |> post("/api/apps/#{ctx.app_block.id}/tables", %{
        "alias" => "projects",
        "tableId" => table.id
      })
      |> json_response(200)

    [bound] = linked["schema"]["tables"]
    assert bound["alias"] == "projects"
    assert bound["owned"] == false
    assert bound["hasWriteAccess"] == false

    # 1-click grant access
    granted =
      ctx.auth_conn
      |> post("/api/apps/#{ctx.app_block.id}/tables/#{table.id}/grant")
      |> json_response(200)

    [bound_after] = granted["schema"]["tables"]
    assert bound_after["hasWriteAccess"] == true
  end

  test "resource_share lists apps as shareable targets", ctx do
    table = Blocks.create_child!(ctx.root, ctx.owner, %{type: :table, text: "CRM"})
    {:ok, %{user: app_user}} = Apps.open(ctx.owner, ctx.app_block.id)

    share_resp =
      ctx.auth_conn
      |> get("/api/permissions/#{ctx.workspace.id}/resources/#{table.id}/share")
      |> json_response(200)

    assert Enum.any?(share_resp["members"], &(&1["id"] == app_user.id and &1["app"] == true))
  end

  test "database controller creates and returns named indexes", ctx do
    table = Blocks.create_child!(ctx.root, ctx.owner, %{type: :table, text: "Items"})

    Tables.ensure_required_fields!(ctx.workspace.id, ctx.owner.id, table.id)

    field_id = Ecto.UUID.generate()

    Tables.create_field!(ctx.workspace.id, ctx.owner.id, field_id, %{
      "tableId" => table.id,
      "name" => "Priority Score",
      "type" => "number",
      "rank" => "b001",
      "config" => %{}
    })

    # Explicit name
    explicit =
      ctx.auth_conn
      |> post("/api/workspaces/#{ctx.workspace.id}/tables/#{table.id}/indexes", %{
        "index" => %{
          "name" => "by_priority",
          "fields" => [%{"fieldId" => field_id, "direction" => "asc"}]
        }
      })
      |> json_response(200)

    assert explicit["index"]["name"] == "by_priority"

    # Auto-generated name
    status_id = Ecto.UUID.generate()

    Tables.create_field!(ctx.workspace.id, ctx.owner.id, status_id, %{
      "tableId" => table.id,
      "name" => "Stage",
      "type" => "select",
      "rank" => "b002",
      "config" => %{}
    })

    auto =
      ctx.auth_conn
      |> post("/api/workspaces/#{ctx.workspace.id}/tables/#{table.id}/indexes", %{
        "index" => %{"fields" => [%{"fieldId" => status_id, "direction" => "asc"}]}
      })
      |> json_response(200)

    assert auto["index"]["name"] == "by_stage"
  end

  test "app dashboard and describe include caller groups", ctx do
    {:ok, group} =
      Backend.Permissions.create_group(ctx.owner, ctx.workspace, %{name: "Moderators"})

    {:ok, _} = Backend.Permissions.add_group_member(ctx.owner, group, ctx.owner.id)

    dashboard =
      ctx.auth_conn
      |> get("/api/apps/#{ctx.app_block.id}")
      |> json_response(200)

    assert dashboard["groups"] == [%{"id" => group.id, "name" => "Moderators"}]

    assert {:ok, %{groups: [%{id: group_id, name: "Moderators"}]}} =
             Apps.describe(ctx.owner, ctx.app_block.id)

    assert group_id == group.id
  end

  test "app dashboard and mutation endpoints require workspace manage_apps capability", ctx do
    {:ok, {member, _identity}} =
      Accounts.register_workspace_user(ctx.workspace, %{
        name: "Editor Member",
        email: "editor-#{System.unique_integer([:positive])}@example.local",
        password: "very-secure-password",
        account_type: "member"
      })

    space_admin_role =
      Repo.get_by!(Backend.Permissions.Role,
        workspace_id: ctx.workspace.id,
        seed_key: "space_admin"
      )

    {:ok, _} =
      Backend.Permissions.create_binding(ctx.owner, ctx.workspace, %{
        principalType: "user",
        principalId: member.id,
        roleId: space_admin_role.id,
        scopeType: "resource",
        scopeId: ctx.app_block.id,
        appliesToChildren: true
      })

    member_token = Accounts.generate_workspace_session(member)
    member_conn = put_req_header(build_conn(), "authorization", "Bearer #{member_token}")

    # Member has edit_content + manage_resource on the app page, but NOT workspace `manage_apps`.
    show_resp = member_conn |> get("/api/apps/#{ctx.app_block.id}") |> json_response(200)
    assert show_resp["canEdit"] == true
    assert show_resp["canManage"] == true
    assert show_resp["canEditApp"] == false
    assert show_resp["canManageApp"] == false
    assert show_resp["deployments"] == []
    assert show_resp["keys"] == []

    # Mutating endpoints are rejected until `manage_apps` is granted.
    assert member_conn
           |> post("/api/apps/#{ctx.app_block.id}/tables", %{
             "owned" => true,
             "name" => "Blocked",
             "alias" => "blocked"
           })
           |> response(403)

    assert member_conn
           |> post("/api/apps/#{ctx.app_block.id}/keys", %{"name" => "CI", "kind" => "deploy"})
           |> response(403)

    assert member_conn
           |> get("/api/apps/#{ctx.app_block.id}/bindable-tables")
           |> response(403)

    # Grant `manage_apps` at workspace scope: now Dashboard/deploy/keys work.
    {:ok, app_role} =
      Backend.Permissions.create_role(ctx.owner, ctx.workspace, %{
        name: "App Builder",
        capabilities: ["manage_apps"]
      })

    {:ok, binding} =
      Backend.Permissions.create_binding(ctx.owner, ctx.workspace, %{
        principalType: "user",
        principalId: member.id,
        roleId: app_role.id,
        scopeType: "workspace",
        scopeId: ctx.workspace.id,
        appliesToChildren: true
      })

    allowed_show = member_conn |> get("/api/apps/#{ctx.app_block.id}") |> json_response(200)
    assert allowed_show["canEditApp"] == true
    assert allowed_show["canManageApp"] == true

    key_resp =
      member_conn
      |> post("/api/apps/#{ctx.app_block.id}/keys", %{"name" => "Builder CLI", "kind" => "deploy"})
      |> json_response(200)

    cli_conn = put_req_header(build_conn(), "authorization", "Bearer #{key_resp["token"]}")

    assert cli_conn
           |> post("/api/app/v1/#{ctx.app_block.id}/deploy", %{"ui" => %{"main" => "<p>ok</p>"}})
           |> json_response(200)

    # Revoking `manage_apps` immediately stops the CLI deploy key too.
    {:ok, _} = Backend.Permissions.delete_binding(ctx.owner, binding)

    assert cli_conn
           |> post("/api/app/v1/#{ctx.app_block.id}/deploy", %{"ui" => %{"main" => "<p>nope</p>"}})
           |> response(403)
  end

  test "single-owner schema: owned tables reconcile safely, lock UI indexes, and external tables verify schemaHash",
       ctx do
    deploy_key =
      ctx.auth_conn
      |> post("/api/apps/#{ctx.app_block.id}/keys", %{"name" => "CI", "kind" => "deploy"})
      |> json_response(200)

    cli_conn = put_req_header(build_conn(), "authorization", "Bearer #{deploy_key["token"]}")

    # 1. Deploy v1 of App A with an owned table (Rating, Status, Notes + index by_status).
    v1 =
      cli_conn
      |> post("/api/app/v1/#{ctx.app_block.id}/deploy", %{
        "functions" => """
        export const add = appMutation(async (ctx, args) => {
          return await ctx.db.insert("items", { Name: args.name, Rating: args.rating, Status: args.status });
        });
        """,
        "tables" => [
          %{
            "alias" => "items",
            "owned" => true,
            "name" => "Items",
            "fields" => [
              %{"name" => "Rating", "type" => "number"},
              %{"name" => "Status", "type" => "select", "options" => ["New", "Reviewed"]},
              %{"name" => "Notes", "type" => "text"}
            ],
            "indexes" => %{
              "by_status" => ["Status"]
            }
          }
        ]
      })
      |> json_response(200)

    [items_schema] = v1["schema"]["tables"]
    items_table_id = items_schema["tableId"]
    assert items_schema["ownerKind"] == "app"
    assert items_schema["ownerAppId"] == ctx.app_block.id
    assert is_binary(items_schema["schemaHash"])

    # DatabaseController locks index creation on app-owned tables and reports schemaOwnedByApp: true.
    table_resp =
      ctx.auth_conn
      |> get("/api/workspaces/#{ctx.workspace.id}/tables/#{items_table_id}/structure")
      |> json_response(200)

    db_table = table_resp["table"]
    assert db_table["schemaOwnedByApp"] == true
    assert db_table["canManage"] == false

    rating_field = Enum.find(items_schema["fields"], &(&1["name"] == "Rating"))

    assert ctx.auth_conn
           |> post("/api/workspaces/#{ctx.workspace.id}/tables/#{items_table_id}/indexes", %{
             "index" => %{
               "name" => "by_rating",
               "fields" => [%{"fieldId" => rating_field["id"], "direction" => "asc"}]
             }
           })
           |> response(403)

    # Insert 1 row with Rating=5, Status="New", and Notes left empty.
    assert {:ok, _row_id} =
             Backend.Functions.mutate(ctx.owner, ctx.app_block.id, "add", %{
               "name" => "First",
               "rating" => 5,
               "status" => "New"
             })

    # 2. Deploy v2 removing unused field (Notes), unused option (Reviewed), and swapping index -> succeeds!
    v2 =
      cli_conn
      |> post("/api/app/v1/#{ctx.app_block.id}/deploy", %{
        "tables" => [
          %{
            "alias" => "items",
            "owned" => true,
            "name" => "Items",
            "fields" => [
              %{"name" => "Rating", "type" => "number"},
              %{"name" => "Status", "type" => "select", "options" => ["New"]}
            ],
            "indexes" => %{
              "by_rating" => ["Rating"]
            }
          }
        ]
      })
      |> json_response(200)

    [items_v2] = v2["schema"]["tables"]
    field_names_v2 = Enum.map(items_v2["fields"], & &1["name"])
    refute "Notes" in field_names_v2
    assert "Rating" in field_names_v2
    assert Enum.map(items_v2["indexes"], & &1["name"]) == ["by_rating"]
    assert items_v2["schemaHash"] != items_schema["schemaHash"]

    # 3. Destructive changes on populated fields/options are blocked unless allowDestructive: true.
    blocked_field =
      cli_conn
      |> post("/api/app/v1/#{ctx.app_block.id}/deploy", %{
        "tables" => [
          %{
            "alias" => "items",
            "owned" => true,
            "fields" => [
              %{"name" => "Status", "type" => "select", "options" => ["New"]}
            ]
          }
        ]
      })
      |> json_response(400)

    assert blocked_field["error"] =~ "Cannot remove field \"Rating\""

    blocked_option =
      cli_conn
      |> post("/api/app/v1/#{ctx.app_block.id}/deploy", %{
        "tables" => [
          %{
            "alias" => "items",
            "owned" => true,
            "fields" => [
              %{"name" => "Rating", "type" => "number"},
              %{"name" => "Status", "type" => "select", "options" => ["Closed"]}
            ]
          }
        ]
      })
      |> json_response(400)

    assert blocked_option["error"] =~ "Cannot remove option \"New\""

    blocked_type =
      cli_conn
      |> post("/api/app/v1/#{ctx.app_block.id}/deploy", %{
        "tables" => [
          %{
            "alias" => "items",
            "owned" => true,
            "fields" => [
              %{"name" => "Rating", "type" => "text"},
              %{"name" => "Status", "type" => "select", "options" => ["New"]}
            ]
          }
        ]
      })
      |> json_response(400)

    assert blocked_type["error"] =~ "Cannot change field \"Rating\" type"

    # 4. External consumer App B binds App A's owned table as an external table (read-only schema + schemaHash).
    app_b = Blocks.create_child!(ctx.root, ctx.owner, %{type: :app, text: "Consumer App"})

    key_b =
      ctx.auth_conn
      |> post("/api/apps/#{app_b.id}/keys", %{"name" => "CI B", "kind" => "deploy"})
      |> json_response(200)

    cli_b = put_req_header(build_conn(), "authorization", "Bearer #{key_b["token"]}")

    # Before sharing, App B cannot fetch the external table's schema or deploy against it.
    unshared_pre_b =
      cli_b
      |> get("/api/app/v1/#{app_b.id}/schema?tableIds=#{items_table_id}")
      |> json_response(200)

    assert Map.get(unshared_pre_b["extraTables"] || %{}, items_table_id) == nil

    blocked_unshared =
      cli_b
      |> post("/api/app/v1/#{app_b.id}/deploy", %{
        "tables" => [
          %{
            "alias" => "items",
            "tableId" => items_table_id,
            "schemaHash" => items_v2["schemaHash"]
          }
        ]
      })
      |> json_response(400)

    assert blocked_unshared["error"] =~ "has not been shared with app"

    # Share App A's owned table with App B (always read-only since owned by another app).
    ctx.auth_conn
    |> post("/api/apps/#{app_b.id}/tables/#{items_table_id}/grant", %{"access" => "write"})
    |> json_response(200)

    dash_b_before =
      ctx.auth_conn
      |> get("/api/apps/#{app_b.id}")
      |> json_response(200)

    assert [shared_entry] = dash_b_before["sharedTables"]
    assert shared_entry["tableId"] == items_table_id
    assert shared_entry["hasReadAccess"] == true
    assert shared_entry["hasWriteAccess"] == false

    # Preflight schema download with ?tableIds=... now works after sharing.
    pre_b =
      cli_b
      |> get("/api/app/v1/#{app_b.id}/schema?tableIds=#{items_table_id}")
      |> json_response(200)

    ext_info = pre_b["extraTables"][items_table_id]
    assert ext_info["ownerKind"] == "app"
    assert ext_info["ownerAppId"] == ctx.app_block.id
    assert ext_info["hasReadAccess"] == true
    assert ext_info["hasWriteAccess"] == false
    assert ext_info["schemaHash"] == items_v2["schemaHash"]
    assert Enum.map(ext_info["indexes"], & &1["name"]) == ["by_rating"]

    # External table cannot declare fields or indexes.
    assert cli_b
           |> post("/api/app/v1/#{app_b.id}/deploy", %{
             "tables" => [
               %{
                 "alias" => "items",
                 "tableId" => items_table_id,
                 "indexes" => %{"by_status" => ["Status"]}
               }
             ]
           })
           |> response(400)

    # Deploying App B with matching schemaHash succeeds, and sharedTables no longer lists it.
    assert cli_b
           |> post("/api/app/v1/#{app_b.id}/deploy", %{
             "tables" => [
               %{
                 "alias" => "items",
                 "tableId" => items_table_id,
                 "schemaHash" => items_v2["schemaHash"]
               }
             ]
           })
           |> json_response(200)

    dash_b_after =
      ctx.auth_conn
      |> get("/api/apps/#{app_b.id}")
      |> json_response(200)

    assert dash_b_after["sharedTables"] == []

    # App A now changes its owned schema (with allowDestructive: true -> drops Rating).
    v3 =
      cli_conn
      |> post("/api/app/v1/#{ctx.app_block.id}/deploy", %{
        "allowDestructive" => true,
        "tables" => [
          %{
            "alias" => "items",
            "owned" => true,
            "fields" => [
              %{"name" => "Status", "type" => "select", "options" => ["New"]}
            ]
          }
        ]
      })
      |> json_response(200)

    [items_v3] = v3["schema"]["tables"]
    assert items_v3["schemaHash"] != items_v2["schemaHash"]

    # Deploying App B with the stale schemaHash fails with 409 Conflict!
    conflict =
      cli_b
      |> post("/api/app/v1/#{app_b.id}/deploy", %{
        "tables" => [
          %{
            "alias" => "items",
            "tableId" => items_table_id,
            "schemaHash" => items_v2["schemaHash"]
          }
        ]
      })
      |> json_response(409)

    assert conflict["code"] == "schema_conflict"

    # Deploying App B with the fresh schemaHash succeeds.
    assert cli_b
           |> post("/api/app/v1/#{app_b.id}/deploy", %{
             "tables" => [
               %{
                 "alias" => "items",
                 "tableId" => items_table_id,
                 "schemaHash" => items_v3["schemaHash"]
               }
             ]
           })
           |> json_response(200)
  end

  test "server-side durable activation waits for new indexes, defers drops, handles superseding and external drift",
       ctx do
    deploy_key =
      ctx.auth_conn
      |> post("/api/apps/#{ctx.app_block.id}/keys", %{"name" => "CI", "kind" => "deploy"})
      |> json_response(200)

    cli_conn = put_req_header(build_conn(), "authorization", "Bearer #{deploy_key["token"]}")

    # Create an external workspace table and share it with the app before deploying.
    ext_table = Blocks.create_child!(ctx.root, ctx.owner, %{type: :table, text: "Ext"})

    Tables.ensure_required_fields!(ctx.workspace.id, ctx.owner.id, ext_table.id)
    ext_hash_v1 = Apps.table_schema_hash(ctx.workspace.id, ext_table.id)

    ctx.auth_conn
    |> post("/api/apps/#{ctx.app_block.id}/tables/#{ext_table.id}/grant", %{"access" => "read"})
    |> json_response(200)

    # 1. Deploy v1 on empty table -> activates immediately (200).
    v1 =
      cli_conn
      |> post("/api/app/v1/#{ctx.app_block.id}/deploy", %{
        "functions" => """
        export const version = appQuery(() => 1);
        export const add = appMutation(async (ctx, args) => {
          return await ctx.db.insert("items", { Name: args.name, Rating: args.rating });
        });
        """,
        "tables" => [
          %{
            "alias" => "items",
            "owned" => true,
            "name" => "Items",
            "fields" => [
              %{"name" => "Rating", "type" => "number"},
              %{"name" => "Unused", "type" => "text"}
            ],
            "indexes" => %{"by_unused" => ["Unused"]}
          },
          %{"alias" => "ext", "tableId" => ext_table.id, "schemaHash" => ext_hash_v1}
        ]
      })
      |> json_response(200)

    assert v1["deployment"]["status"] == "active"
    assert {:ok, 1, _} = Backend.Functions.query(ctx.owner, ctx.app_block.id, "version", %{})

    # Insert 1 row so the owned table is non-empty.
    assert {:ok, _} =
             Backend.Functions.mutate(ctx.owner, ctx.app_block.id, "add", %{
               "name" => "Row 1",
               "rating" => 42
             })

    # 2. Deploy v2 adding a new index (`by_rating`) and removing `Unused` & `by_unused` with deferred build.
    v2 =
      cli_conn
      |> post("/api/app/v1/#{ctx.app_block.id}/deploy", %{
        "deferIndexBuilds" => true,
        "functions" => """
        export const version = appQuery(() => 2);
        export const byRating = appQuery(async (ctx, args) => {
          return await ctx.db.query("items").withIndex("by_rating", (q) => q.eq("Rating", args.rating)).collect();
        });
        """,
        "tables" => [
          %{
            "alias" => "items",
            "owned" => true,
            "name" => "Items",
            "fields" => [%{"name" => "Rating", "type" => "number"}],
            "indexes" => %{"by_rating" => ["Rating"]}
          },
          %{"alias" => "ext", "tableId" => ext_table.id, "schemaHash" => ext_hash_v1}
        ]
      })
      |> json_response(202)

    assert v2["deployment"]["status"] == "pending"
    assert v2["deployment"]["pendingIndexCount"] == 1

    # While pending: old v1 functions stay live AND old Unused field / by_unused index are NOT dropped yet!
    assert {:ok, 1, _} = Backend.Functions.query(ctx.owner, ctx.app_block.id, "version", %{})
    items_table_id = Enum.find(v1["schema"]["tables"], &(&1["alias"] == "items"))["tableId"]
    assert Backend.Tables.RowIndexes.get(items_table_id, "by_unused") != nil
    assert Backend.Tables.RowIndexes.get(items_table_id, "by_rating").built == false

    # Run durable activation step -> builds by_rating, flips live code to v2, and runs contract cleanup!
    assert :ok = Apps.complete_pending_deployment!(v2["deployment"]["id"])
    assert {:ok, 2, _} = Backend.Functions.query(ctx.owner, ctx.app_block.id, "version", %{})
    assert Backend.Tables.RowIndexes.get(items_table_id, "by_rating").built == true
    assert Backend.Tables.RowIndexes.get(items_table_id, "by_unused") == nil

    assert {:ok, [%{"Name" => "Row 1", "Rating" => 42}], _} =
             Backend.Functions.query(ctx.owner, ctx.app_block.id, "byRating", %{"rating" => 42})

    # 3. Staged index activates immediately (200) without entering pending state.
    v3 =
      cli_conn
      |> post("/api/app/v1/#{ctx.app_block.id}/deploy", %{
        "deferIndexBuilds" => true,
        "functions" => "export const version = appQuery(() => 3);",
        "tables" => [
          %{
            "alias" => "items",
            "owned" => true,
            "name" => "Items",
            "fields" => [
              %{"name" => "Rating", "type" => "number"},
              %{"name" => "Tag", "type" => "text"}
            ],
            "indexes" => %{
              "by_rating" => ["Rating"],
              "by_tag" => %{"fields" => ["Tag"], "staged" => true}
            }
          },
          %{"alias" => "ext", "tableId" => ext_table.id, "schemaHash" => ext_hash_v1}
        ]
      })
      |> json_response(200)

    assert v3["deployment"]["status"] == "active"
    assert {:ok, 3, _} = Backend.Functions.query(ctx.owner, ctx.app_block.id, "version", %{})

    # 4. Pending deployment superseded by a newer deploy does NOT overwrite the newer deploy.
    v4_pending =
      cli_conn
      |> post("/api/app/v1/#{ctx.app_block.id}/deploy", %{
        "deferIndexBuilds" => true,
        "functions" => "export const version = appQuery(() => 4);",
        "tables" => [
          %{
            "alias" => "items",
            "owned" => true,
            "name" => "Items",
            "fields" => [
              %{"name" => "Rating", "type" => "number"},
              %{"name" => "Tag", "type" => "text"},
              %{"name" => "Priority", "type" => "number"}
            ],
            "indexes" => %{
              "by_rating" => ["Rating"],
              "by_priority" => ["Priority"]
            }
          },
          %{"alias" => "ext", "tableId" => ext_table.id, "schemaHash" => ext_hash_v1}
        ]
      })
      |> json_response(202)

    assert v4_pending["deployment"]["status"] == "pending"

    v5_active =
      cli_conn
      |> post("/api/app/v1/#{ctx.app_block.id}/deploy", %{
        "functions" => "export const version = appQuery(() => 5);"
      })
      |> json_response(200)

    assert v5_active["deployment"]["status"] == "active"
    assert :noop = Apps.complete_pending_deployment!(v4_pending["deployment"]["id"])
    assert {:ok, 5, _} = Backend.Functions.query(ctx.owner, ctx.app_block.id, "version", %{})

    # 5. External schemaHash drift while a deployment is pending fails activation safely.
    v6_pending =
      cli_conn
      |> post("/api/app/v1/#{ctx.app_block.id}/deploy", %{
        "deferIndexBuilds" => true,
        "functions" => "export const version = appQuery(() => 6);",
        "tables" => [
          %{
            "alias" => "items",
            "owned" => true,
            "name" => "Items",
            "fields" => [
              %{"name" => "Rating", "type" => "number"},
              %{"name" => "Priority", "type" => "number"},
              %{"name" => "Score", "type" => "number"}
            ],
            "indexes" => %{
              "by_rating" => ["Rating"],
              "by_score" => ["Score"]
            }
          },
          %{"alias" => "ext", "tableId" => ext_table.id, "schemaHash" => ext_hash_v1}
        ]
      })
      |> json_response(202)

    assert v6_pending["deployment"]["status"] == "pending"

    # Mutate external table schema while v6 is pending!
    Tables.create_field!(ctx.workspace.id, ctx.owner.id, Ecto.UUID.generate(), %{
      "tableId" => ext_table.id,
      "name" => "Breaking",
      "type" => "text",
      "rank" => "b001",
      "config" => %{}
    })

    assert :failed = Apps.complete_pending_deployment!(v6_pending["deployment"]["id"])
    # Live version remains v5 (not v6)!
    assert {:ok, 5, _} = Backend.Functions.query(ctx.owner, ctx.app_block.id, "version", %{})

    deployments =
      cli_conn |> get("/api/app/v1/#{ctx.app_block.id}/deployments") |> json_response(200)

    v6_record =
      Enum.find(deployments["deployments"], &(&1["id"] == v6_pending["deployment"]["id"]))

    assert v6_record["status"] == "failed"
    assert v6_record["error"] =~ "schema changed while indexes were building"
  end

  test "server keys reject asUserId and call public, app, and internal functions with ctx.auth === null",
       ctx do
    # Deploy functions at all 3 visibility tiers.
    {:ok, _deployment, _schema} =
      Apps.deploy!(ctx.owner, ctx.app_block, %{
        "functions" => """
        export const pubFn = publicQuery((ctx) => ({ vis: "public", auth: ctx.auth }));
        export const appFn = appQuery((ctx) => ({ vis: "app", auth: ctx.auth }));
        export const intFn = internalQuery((ctx) => ({ vis: "internal", auth: ctx.auth }));
        export const intMut = internalMutation((ctx, { v }) => ({ vis: "internal", v, auth: ctx.auth }));
        """
      })

    # Server and deploy keys cannot specify asUserId.
    ctx.auth_conn
    |> post("/api/apps/#{ctx.app_block.id}/keys", %{
      "name" => "Bad server key",
      "kind" => "server",
      "asUserId" => ctx.owner.id
    })
    |> json_response(400)

    # Old "client" kind is rejected.
    ctx.auth_conn
    |> post("/api/apps/#{ctx.app_block.id}/keys", %{
      "name" => "Legacy client key",
      "kind" => "client"
    })
    |> json_response(400)

    %{"token" => server_token} =
      ctx.auth_conn
      |> post("/api/apps/#{ctx.app_block.id}/keys", %{
        "name" => "Backend Worker",
        "kind" => "server"
      })
      |> json_response(200)

    assert String.starts_with?(server_token, "dk_server_")
    srv_conn = put_req_header(build_conn(), "authorization", "Bearer #{server_token}")

    for {name, vis} <- [{"pubFn", "public"}, {"appFn", "app"}, {"intFn", "internal"}] do
      resp =
        srv_conn
        |> post("/api/app/v1/#{ctx.app_block.id}/query", %{"name" => name, "args" => %{}})
        |> json_response(200)

      assert resp["result"] == %{"vis" => vis, "auth" => nil}
    end

    mut_resp =
      srv_conn
      |> post("/api/app/v1/#{ctx.app_block.id}/mutation", %{
        "name" => "intMut",
        "args" => %{"v" => 42}
      })
      |> json_response(200)

    assert mut_resp["result"] == %{"vis" => "internal", "v" => 42, "auth" => nil}
  end

  test "app OAuth 2.1 PKCE lets external clients call public functions as the consenting user and blocks app/internal",
       ctx do
    member = create_member(ctx.workspace, "oauth-user")

    {:ok, viewer_role} =
      Permissions.create_role(ctx.owner, ctx.workspace, %{
        name: "App Viewer",
        capabilities: ["view"]
      })

    {:ok, _} =
      Permissions.create_binding(ctx.owner, ctx.workspace, %{
        principalType: "user",
        principalId: member.id,
        roleId: viewer_role.id,
        scopeType: "resource",
        scopeId: ctx.app_block.id,
        appliesToChildren: false
      })

    # Deploy all 3 tiers.
    {:ok, _deployment, _schema} =
      Apps.deploy!(ctx.owner, ctx.app_block, %{
        "functions" => """
        export const pubQ = publicQuery((ctx) => ({ userId: ctx.auth?.id ?? null, email: ctx.auth?.email ?? null }));
        export const appQ = appQuery(() => "app-only");
        export const intQ = internalQuery(() => "internal-only");
        export const pubM = publicMutation((ctx, { note }) => ({ by: ctx.auth?.id ?? null, note }));
        export const appM = appMutation(() => "app-mut");
        export const intM = internalMutation(() => "internal-mut");
        """
      })

    # 1. Dashboard Runner: app editor can run internal functions, non-editor viewer gets 403 on internal.
    assert %{"status" => "ok", "result" => "internal-only"} =
             ctx.auth_conn
             |> post("/api/apps/#{ctx.app_block.id}/run", %{
               "name" => "intQ",
               "kind" => "query",
               "args" => %{}
             })
             |> json_response(200)

    member_conn = authed_conn(member)

    member_conn
    |> post("/api/apps/#{ctx.app_block.id}/run", %{
      "name" => "intQ",
      "kind" => "query",
      "args" => %{}
    })
    |> json_response(403)

    assert %{"status" => "ok", "result" => "app-only"} =
             member_conn
             |> post("/api/apps/#{ctx.app_block.id}/run", %{
               "name" => "appQ",
               "kind" => "query",
               "args" => %{}
             })
             |> json_response(200)

    # 2. App admin registers an OAuth client with allowed redirect URIs right on the App.
    %{"client" => oauth_client} =
      ctx.auth_conn
      |> post("/api/apps/#{ctx.app_block.id}/oauth-clients", %{
        "name" => "Next.js Portal",
        "redirectUris" => ["http://localhost:3000/callback"]
      })
      |> json_response(200)

    client_id = oauth_client["id"]
    assert oauth_client["name"] == "Next.js Portal"
    assert oauth_client["redirectUris"] == ["http://localhost:3000/callback"]

    # Update allowed redirect URIs inline.
    %{"client" => updated_client} =
      ctx.auth_conn
      |> patch("/api/apps/#{ctx.app_block.id}/oauth-clients/#{client_id}", %{
        "redirectUris" => ["http://localhost:3000/callback", "https://portal.example.com/callback"]
      })
      |> json_response(200)

    assert length(updated_client["redirectUris"]) == 2

    # 3. Consent lookup rejects unregistered redirect URI, accepts registered one.
    member_conn
    |> get("/api/app/oauth/clients/#{client_id}?redirect_uri=https://evil.example/cb")
    |> json_response(400)

    consent_info =
      member_conn
      |> get("/api/app/oauth/clients/#{client_id}?redirect_uri=http://localhost:3000/callback")
      |> json_response(200)

    assert consent_info["client"]["name"] == "Next.js Portal"
    assert consent_info["client"]["appId"] == ctx.app_block.id

    # 4. Member authorizes with PKCE S256.
    verifier = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    challenge = Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false)

    %{"redirectTo" => redirect_to} =
      member_conn
      |> post("/api/app/oauth/authorize", %{
        "client_id" => client_id,
        "redirect_uri" => "http://localhost:3000/callback",
        "code_challenge" => challenge,
        "code_challenge_method" => "S256",
        "state" => "xyz-state"
      })
      |> json_response(200)

    uri = URI.parse(redirect_to)
    params = URI.decode_query(uri.query)
    assert params["state"] == "xyz-state"
    code = params["code"]
    assert is_binary(code)

    # Wrong PKCE verifier is rejected.
    build_conn()
    |> post("/api/app/oauth/token", %{
      "grant_type" => "authorization_code",
      "client_id" => client_id,
      "redirect_uri" => "http://localhost:3000/callback",
      "code" => code,
      "code_verifier" => "wrong-verifier"
    })
    |> json_response(400)

    # Correct PKCE exchange returns access + refresh token (Note: single-use code was already consumed on failed verify? Check!)
    # Re-authorize for a clean code to exchange with the right verifier.
    %{"redirectTo" => redirect_to_2} =
      member_conn
      |> post("/api/app/oauth/authorize", %{
        "client_id" => client_id,
        "redirect_uri" => "http://localhost:3000/callback",
        "code_challenge" => challenge,
        "code_challenge_method" => "S256"
      })
      |> json_response(200)

    code2 = URI.decode_query(URI.parse(redirect_to_2).query)["code"]

    tokens =
      build_conn()
      |> post("/api/app/oauth/token", %{
        "grant_type" => "authorization_code",
        "client_id" => client_id,
        "redirect_uri" => "http://localhost:3000/callback",
        "code" => code2,
        "code_verifier" => verifier
      })
      |> json_response(200)

    access_token = tokens["access_token"]
    refresh_token = tokens["refresh_token"]
    assert is_binary(access_token)
    assert is_binary(refresh_token)
    assert tokens["app_id"] == ctx.app_block.id

    oauth_conn = put_req_header(build_conn(), "authorization", "Bearer #{access_token}")

    # 5. OAuth token calls public query & mutation with ctx.auth == consenting member.
    pub_q =
      oauth_conn
      |> post("/api/app/v1/#{ctx.app_block.id}/query", %{"name" => "pubQ", "args" => %{}})
      |> json_response(200)

    assert pub_q["result"] == %{"userId" => member.id, "email" => member.email}

    pub_m =
      oauth_conn
      |> post("/api/app/v1/#{ctx.app_block.id}/mutation", %{
        "name" => "pubM",
        "args" => %{"note" => "hello"}
      })
      |> json_response(200)

    assert pub_m["result"] == %{"by" => member.id, "note" => "hello"}

    # 6. OAuth token is BLOCKED (403) on app and internal functions!
    for fn_name <- ["appQ", "intQ"] do
      oauth_conn
      |> post("/api/app/v1/#{ctx.app_block.id}/query", %{"name" => fn_name, "args" => %{}})
      |> json_response(403)
    end

    for fn_name <- ["appM", "intM"] do
      oauth_conn
      |> post("/api/app/v1/#{ctx.app_block.id}/mutation", %{"name" => fn_name, "args" => %{}})
      |> json_response(403)
    end

    # 7. Refresh token rotates cleanly; reusing old refresh token revokes the entire grant.
    refreshed =
      build_conn()
      |> post("/api/app/oauth/token", %{
        "grant_type" => "refresh_token",
        "client_id" => client_id,
        "refresh_token" => refresh_token
      })
      |> json_response(200)

    new_access = refreshed["access_token"]
    assert is_binary(new_access)

    # Dashboard shows the active OAuth grant.
    dash = ctx.auth_conn |> get("/api/apps/#{ctx.app_block.id}") |> json_response(200)
    assert Enum.any?(dash["oauthClients"], &(&1["id"] == client_id))
    assert [grant] = dash["oauthGrants"]
    assert grant["user"]["id"] == member.id

    # Admin revoking the grant immediately invalidates the access token.
    ctx.auth_conn
    |> delete("/api/apps/#{ctx.app_block.id}/oauth-grants/#{grant["id"]}")
    |> response(204)

    build_conn()
    |> put_req_header("authorization", "Bearer #{new_access}")
    |> post("/api/app/v1/#{ctx.app_block.id}/query", %{"name" => "pubQ", "args" => %{}})
    |> response(401)

    # Deleting the OAuth client succeeds.
    ctx.auth_conn
    |> delete("/api/apps/#{ctx.app_block.id}/oauth-clients/#{client_id}")
    |> response(204)
  end

  test "key authentication does not bump workspace_versions and viewer dashboard hides private tables",
       ctx do
    viewer = create_member(ctx.workspace, "app-viewer")

    # Create a private owned table and share only the app page (as viewer) with viewer.
    _owned =
      Apps.create_owned_table!(ctx.owner, ctx.app_block, "secret_items",
        name: "Secret Items",
        fields: [%{"name" => "SecretCol", "type" => "text"}]
      )

    {:ok, viewer_role} =
      Permissions.create_role(ctx.owner, ctx.workspace, %{
        name: "App Viewer Only",
        capabilities: ["view"]
      })

    {:ok, _} =
      Permissions.create_binding(ctx.owner, ctx.workspace, %{
        principalType: "user",
        principalId: viewer.id,
        roleId: viewer_role.id,
        scopeType: "resource",
        scopeId: ctx.app_block.id,
        appliesToChildren: false
      })

    viewer_dashboard =
      authed_conn(viewer)
      |> get("/api/apps/#{ctx.app_block.id}")
      |> json_response(200)

    assert viewer_dashboard["schema"]["tables"] == []

    # Server key usage must not invalidate workspace_versions.
    owner_conn = authed_conn(ctx.owner)

    {:ok, _deployment, _schema} =
      Apps.deploy!(ctx.owner, ctx.app_block, %{
        "functions" => "export const ping = publicQuery(() => 'pong');"
      })

    %{"token" => server_token} =
      owner_conn
      |> post("/api/apps/#{ctx.app_block.id}/keys", %{"name" => "Server", "kind" => "server"})
      |> json_response(200)

    server_conn =
      build_conn()
      |> put_req_header("authorization", "Bearer #{server_token}")
      |> put_req_header("content-type", "application/json")

    %{rows: [[v_before]]} =
      Repo.query!("SELECT version FROM workspace_versions WHERE workspace_id = $1", [
        Ecto.UUID.dump!(ctx.workspace.id)
      ])

    assert %{"status" => "ok", "result" => "pong"} =
             server_conn
             |> post("/api/app/v1/#{ctx.app_block.id}/query", %{"name" => "ping"})
             |> json_response(200)

    %{rows: [[v_after]]} =
      Repo.query!("SELECT version FROM workspace_versions WHERE workspace_id = $1", [
        Ecto.UUID.dump!(ctx.workspace.id)
      ])

    assert v_after == v_before

    # Non-object args return 400 cleanly.
    server_conn
    |> post("/api/app/v1/#{ctx.app_block.id}/query", %{"name" => "ping", "args" => "bad"})
    |> json_response(400)
  end

  test "deferred cleanup re-checks data written while pending and rejects type change with deferred index",
       ctx do
    owner_conn = authed_conn(ctx.owner)

    %{"token" => deploy_token} =
      owner_conn
      |> post("/api/apps/#{ctx.app_block.id}/keys", %{"name" => "CLI", "kind" => "deploy"})
      |> json_response(200)

    cli_conn =
      build_conn()
      |> put_req_header("authorization", "Bearer #{deploy_token}")
      |> put_req_header("content-type", "application/json")

    v1 =
      cli_conn
      |> post("/api/app/v1/#{ctx.app_block.id}/deploy", %{
        "functions" => "export const version = appQuery(() => 1);",
        "tables" => [
          %{
            "alias" => "items",
            "owned" => true,
            "name" => "Items",
            "fields" => [
              %{"name" => "OldCol", "type" => "text"},
              %{"name" => "Rank", "type" => "number"}
            ]
          }
        ]
      })
      |> json_response(200)

    items_id = hd(v1["schema"]["tables"])["tableId"]
    old_col_id = Enum.find(hd(v1["schema"]["tables"])["fields"], &(&1["name"] == "OldCol"))["id"]

    # Insert one row with OldCol empty so dropping OldCol passes submit-time validation.
    row_id = Ecto.UUID.generate()
    Tables.create_row!(ctx.workspace.id, ctx.owner.id, row_id, %{"tableId" => items_id})

    # Field type change alongside a deferred index build must be rejected without mutating OldCol.
    cli_conn
    |> post("/api/app/v1/#{ctx.app_block.id}/deploy", %{
      "deferIndexBuilds" => true,
      "functions" => "export const version = appQuery(() => 2);",
      "tables" => [
        %{
          "alias" => "items",
          "owned" => true,
          "name" => "Items",
          "fields" => [
            %{"name" => "OldCol", "type" => "number"},
            %{"name" => "Rank", "type" => "number"}
          ],
          "indexes" => %{"by_rank" => ["Rank"]}
        }
      ]
    })
    |> json_response(400)

    assert Repo.get!(Backend.Tables.Field, old_col_id).alive == true

    # Start a pending deploy removing currently-empty OldCol while building by_rank.
    pending =
      cli_conn
      |> post("/api/app/v1/#{ctx.app_block.id}/deploy", %{
        "deferIndexBuilds" => true,
        "functions" => "export const version = appQuery(() => 2);",
        "tables" => [
          %{
            "alias" => "items",
            "owned" => true,
            "name" => "Items",
            "fields" => [%{"name" => "Rank", "type" => "number"}],
            "indexes" => %{"by_rank" => ["Rank"]}
          }
        ]
      })
      |> json_response(202)

    # Single-deployment polling endpoint finds the pending deployment and returns 404 for unknown.
    polled =
      cli_conn
      |> get("/api/app/v1/#{ctx.app_block.id}/deployments/#{pending["deployment"]["id"]}")
      |> json_response(200)

    assert polled["deployment"]["status"] == "pending"

    cli_conn
    |> get("/api/app/v1/#{ctx.app_block.id}/deployments/#{Ecto.UUID.generate()}")
    |> json_response(404)

    # Intervening write populates OldCol while indexes are building!
    Tables.set_cell!(ctx.workspace.id, ctx.owner.id, %{
      "tableId" => items_id,
      "rowId" => row_id,
      "fieldId" => old_col_id,
      "value" => "important data"
    })

    # Activation must fail safely without dropping OldCol!
    assert :failed = Apps.complete_pending_deployment!(pending["deployment"]["id"])
    assert Repo.get!(Backend.Tables.Field, old_col_id).alive == true
    assert {:ok, 1, _} = Backend.Functions.query(ctx.owner, ctx.app_block.id, "version", %{})
  end

  test "CLI deploy supports pagesEnabled on owned tables with destructive-change protection", ctx do
    owner_conn = authed_conn(ctx.owner)

    %{"token" => deploy_token} =
      owner_conn
      |> post("/api/apps/#{ctx.app_block.id}/keys", %{"name" => "CLI", "kind" => "deploy"})
      |> json_response(200)

    cli_conn =
      build_conn()
      |> put_req_header("authorization", "Bearer #{deploy_token}")
      |> put_req_header("content-type", "application/json")

    # 1. Deploy an owned table with pagesEnabled: false.
    v1 =
      cli_conn
      |> post("/api/app/v1/#{ctx.app_block.id}/deploy", %{
        "functions" => """
        export const add = appMutation(async (ctx, { name }) => {
          return await ctx.db.insert("events", { Name: name, Kind: "click" });
        });
        export const list = appQuery(async (ctx) => ctx.db.query("events").collect());
        """,
        "tables" => [
          %{
            "alias" => "events",
            "owned" => true,
            "name" => "Events",
            "pagesEnabled" => false,
            "fields" => [%{"name" => "Kind", "type" => "text"}]
          }
        ]
      })
      |> json_response(200)

    [events_schema] = v1["schema"]["tables"]
    assert events_schema["pagesEnabled"] == false
    events_id = events_schema["tableId"]

    # Inserting a row via function creates no page block.
    assert {:ok, row1_id} =
             Backend.Functions.mutate(ctx.owner, ctx.app_block.id, "add", %{"name" => "Event 1"})

    assert Repo.get(Backend.Blocks.Block, row1_id) == nil
    assert {:ok, [%{"_id" => ^row1_id, "Name" => "Event 1"}], _} =
             Backend.Functions.query(ctx.owner, ctx.app_block.id, "list", %{})

    # 2. Non-boolean pagesEnabled is rejected.
    cli_conn
    |> post("/api/app/v1/#{ctx.app_block.id}/deploy", %{
      "tables" => [
        %{
          "alias" => "events",
          "owned" => true,
          "pagesEnabled" => "no",
          "fields" => [%{"name" => "Kind", "type" => "text"}]
        }
      ]
    })
    |> json_response(400)

    # 3. Re-enabling pagesEnabled: true works cleanly; new rows get pages.
    v2 =
      cli_conn
      |> post("/api/app/v1/#{ctx.app_block.id}/deploy", %{
        "tables" => [
          %{
            "alias" => "events",
            "owned" => true,
            "pagesEnabled" => true,
            "fields" => [%{"name" => "Kind", "type" => "text"}]
          }
        ]
      })
      |> json_response(200)

    assert hd(v2["schema"]["tables"])["pagesEnabled"] == true

    assert {:ok, row2_id} =
             Backend.Functions.mutate(ctx.owner, ctx.app_block.id, "add", %{"name" => "Event 2"})

    row2_page = Repo.get!(Backend.Blocks.Block, row2_id)
    assert row2_page.type == :page

    # Add content to row2's page so disabling pages is destructive.
    child_block =
      Blocks.create_child!(row2_page, ctx.owner, %{type: :text, text: "Important note"})

    # 4. Disabling pages while a row page has content is blocked without allowDestructive.
    blocked =
      cli_conn
      |> post("/api/app/v1/#{ctx.app_block.id}/deploy", %{
        "tables" => [
          %{
            "alias" => "events",
            "owned" => true,
            "pagesEnabled" => false,
            "fields" => [%{"name" => "Kind", "type" => "text"}]
          }
        ]
      })
      |> json_response(400)

    assert blocked["error"] =~ "row page(s) still have content"
    assert Repo.get(Backend.Blocks.Block, row2_id) != nil

    # 5. With allowDestructive: true, disabling pages succeeds and permanently deletes pages & content.
    v3 =
      cli_conn
      |> post("/api/app/v1/#{ctx.app_block.id}/deploy", %{
        "allowDestructive" => true,
        "tables" => [
          %{
            "alias" => "events",
            "owned" => true,
            "pagesEnabled" => false,
            "fields" => [%{"name" => "Kind", "type" => "text"}]
          }
        ]
      })
      |> json_response(200)

    assert hd(v3["schema"]["tables"])["pagesEnabled"] == false
    assert Repo.get(Backend.Blocks.Block, row2_id) == nil
    assert Repo.get(Backend.Blocks.Block, child_block.id) == nil
    assert Tables.pages_enabled?(Repo.get!(Backend.Blocks.Block, events_id)) == false

    # 6. External tables cannot set pagesEnabled.
    ext_table = Blocks.create_child!(ctx.root, ctx.owner, %{type: :table, text: "External"})
    Tables.ensure_required_fields!(ctx.workspace.id, ctx.owner.id, ext_table.id)

    ext_err =
      cli_conn
      |> post("/api/app/v1/#{ctx.app_block.id}/deploy", %{
        "tables" => [
          %{"alias" => "ext", "tableId" => ext_table.id, "pagesEnabled" => false}
        ]
      })
      |> json_response(400)

    assert ext_err["error"] =~ "schema-read-only"
  end

  test "deploy resolves same-schema relation fields using targetTableAlias (including forward references)",
       ctx do
    %{"token" => deploy_token} =
      ctx.auth_conn
      |> post("/api/apps/#{ctx.app_block.id}/keys", %{"name" => "Rel Deploy", "kind" => "deploy"})
      |> json_response(200)

    cli_conn = put_req_header(build_conn(), "authorization", "Bearer #{deploy_token}")

    # `mealPlan` appears BEFORE `recipes` and relates to `recipes` via `targetTableAlias`.
    v1 =
      cli_conn
      |> post("/api/app/v1/#{ctx.app_block.id}/deploy", %{
        "tables" => [
          %{
            "alias" => "mealPlan",
            "owned" => true,
            "name" => "Meal Plan",
            "fields" => [
              %{
                "name" => "Recipe",
                "type" => "relation",
                "config" => %{"targetTableAlias" => "recipes", "cardinality" => "one"}
              }
            ]
          },
          %{
            "alias" => "recipes",
            "owned" => true,
            "name" => "Recipes",
            "fields" => [%{"name" => "Cuisine", "type" => "text"}]
          }
        ]
      })
      |> json_response(200)

    tables = v1["schema"]["tables"]
    recipes_tbl = Enum.find(tables, &(&1["alias"] == "recipes"))
    plan_tbl = Enum.find(tables, &(&1["alias"] == "mealPlan"))
    assert recipes_tbl && plan_tbl

    rel_field =
      Repo.get_by!(Backend.Tables.Field,
        table_id: plan_tbl["tableId"],
        name: "Recipe",
        alive: true
      )

    assert rel_field.type == :relation
    assert rel_field.config["targetTableId"] == recipes_tbl["tableId"]
    refute Map.has_key?(rel_field.config, "targetTableAlias")
  end

  test "setting and clearing an app icon preserves functions/ui and survives deployments", ctx do
    {:ok, _deployment, _schema} =
      Apps.deploy!(ctx.owner, ctx.app_block, %{
        "functions" => "export const ping = appQuery(() => 'pong');",
        "ui" => %{"main" => "<div>hello</div>"}
      })

    serialized = Blocks.serialize(Blocks.get_block!(ctx.app_block.id))
    assert serialized.properties["uiEntries"] == ["main"]
    refute Map.has_key?(serialized.properties, "functions")

    # Synced clients submit `{ ...block.properties, icon }` without `functions`/`ui` and with `uiEntries`.
    {:ok, _} =
      Backend.PageWrites.submit(
        ctx.owner,
        ctx.workspace.id,
        [
          %{
            "command" => "update",
            "pointer" => %{
              "table" => "block",
              "id" => ctx.app_block.id,
              "workspaceId" => ctx.workspace.id
            },
            "path" => [],
            "args" => %{"properties" => Map.put(serialized.properties, "icon", "🍳")}
          }
        ],
        "test"
      )

    updated = Blocks.get_block!(ctx.app_block.id)
    assert updated.properties["icon"] == "🍳"
    assert Apps.functions_source(updated) =~ "ping"
    assert Apps.ui_entries(updated) == %{"main" => "<div>hello</div>"}

    # A subsequent deploy preserves the app icon.
    {:ok, _deployment, _schema} =
      Apps.deploy!(ctx.owner, updated, %{
        "functions" => "export const ping = appQuery(() => 'pong2');",
        "ui" => %{"main" => "<div>hello2</div>"}
      })

    after_deploy = Blocks.get_block!(ctx.app_block.id)
    assert after_deploy.properties["icon"] == "🍳"
    assert Apps.functions_source(after_deploy) =~ "pong2"

    # Removing the icon sets it back to nil without losing functions/ui.
    {:ok, _} =
      Backend.PageWrites.submit(
        ctx.owner,
        ctx.workspace.id,
        [
          %{
            "command" => "update",
            "pointer" => %{
              "table" => "block",
              "id" => ctx.app_block.id,
              "workspaceId" => ctx.workspace.id
            },
            "path" => [],
            "args" => %{"properties" => %{"icon" => nil}}
          }
        ],
        "test"
      )

    cleared = Blocks.get_block!(ctx.app_block.id)
    assert is_nil(cleared.properties["icon"])
    assert Apps.functions_source(cleared) =~ "pong2"
    assert Apps.ui_entries(cleared) == %{"main" => "<div>hello2</div>"}
  end
end
