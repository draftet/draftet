defmodule Backend.LimitsAndUsageTest do
  use BackendWeb.ConnCase, async: false

  alias Backend.Apps
  alias Backend.Blocks
  alias Backend.Files
  alias Backend.Limits
  alias Backend.Operations
  alias Backend.Permissions
  alias Backend.RateLimit
  alias Backend.Tables
  alias Backend.Usage
  alias Backend.Usage.{QuotaExceededError, Tracker, WorkspaceStateError}
  alias Backend.Workspaces.HistorySettings

  # Valid minimal 1x1 transparent PNG.
  @tiny_png <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82, 0, 0, 0, 1, 0, 0, 0, 1,
              8, 6, 0, 0, 0, 31, 21, 196, 137, 0, 0, 0, 13, 73, 68, 65, 84, 120, 156, 99, 96, 0,
              0, 0, 2, 0, 1, 226, 33, 188, 51, 0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130>>

  setup do
    Limits.clear_cache()
    RateLimit.reset_for_test()
    Tracker.reset_for_test()

    orig_secret = Application.get_env(:backend, :cell_control_secret)

    on_exit(fn ->
      Limits.clear_cache()
      RateLimit.reset_for_test()
      Tracker.reset_for_test()

      if orig_secret == nil do
        Application.delete_env(:backend, :cell_control_secret)
      else
        Application.put_env(:backend, :cell_control_secret, orig_secret)
      end
    end)

    :ok
  end

  defp shared_space!(workspace) do
    import Ecto.Query
    Permissions.ensure_bootstrapped!(workspace)

    Backend.Repo.one!(
      from s in Backend.Permissions.Space,
        where: s.workspace_id == ^workspace.id and s.kind == "shared",
        limit: 1
    )
  end

  defp connect_agent_token(owner_conn, name \\ "Rate Limited Agent") do
    redirect = "http://127.0.0.1/callback"

    client =
      build_conn()
      |> post("/api/oauth/register", %{client_name: "Runner", redirect_uris: [redirect]})
      |> json_response(201)

    verifier = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    challenge = Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false)
    redirect_uri = "http://127.0.0.1:53111/callback"

    %{"redirectTo" => redirect_to} =
      owner_conn
      |> post("/api/oauth/authorize", %{
        "agentName" => name,
        "client_id" => client["client_id"],
        "redirect_uri" => redirect_uri,
        "code_challenge" => challenge,
        "code_challenge_method" => "S256",
        "state" => "xyz"
      })
      |> json_response(200)

    %{"code" => code} = URI.decode_query(URI.parse(redirect_to).query)

    %{"access_token" => token} =
      build_conn()
      |> post("/api/oauth/token", %{
        grant_type: "authorization_code",
        code: code,
        code_verifier: verifier,
        client_id: client["client_id"],
        redirect_uri: redirect_uri
      })
      |> json_response(200)

    token
  end

  defp submit_tx!(workspace_id, actor, ops) do
    Operations.submit!(
      %{
        "workspaceId" => workspace_id,
        "requestId" => Ecto.UUID.generate(),
        "deviceId" => "test-device",
        "transactions" => [
          %{
            "clientTransactionId" => Ecto.UUID.generate(),
            "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
            "operations" => ops
          }
        ]
      },
      actor
    )
  end

  describe "Phase 1: Backend.Limits, HistorySettings clamping, and Backend.RateLimit" do
    test "defaults are self-host friendly and invariants are immutable", %{conn: conn} do
      %{workspace: workspace} = register_and_log_in_user(conn)

      invariants = Limits.invariants()
      assert invariants.v8_heap_bytes == 64 * 1024 * 1024
      assert invariants.action_wall_timeout_ms == 60_000

      resolved = Limits.for_workspace(workspace.id)
      assert resolved.max_db_bytes == nil
      assert resolved.max_file_bytes == nil
      assert resolved.app_api_rpm == 300
      assert resolved.mcp_rpm == 120
      assert Limits.workspace_state(workspace.id) == "active"

      # Update via Limits and verify cache invalidates immediately.
      Limits.update_workspace_limits!(workspace.id, %{
        "maxDbBytes" => 10_000_000,
        "appApiRpm" => 42
      })

      assert Limits.get(workspace.id, :max_db_bytes) == 10_000_000
      assert Limits.get(workspace.id, :app_api_rpm) == 42

      # "unlimited" overrides a non-nil default back to nil.
      Limits.update_workspace_limits!(workspace.id, %{"appApiRpm" => "unlimited"})
      assert Limits.get(workspace.id, :app_api_rpm) == nil
    end

    test "HistorySettings clamps and validates against max_history_window_days", %{conn: conn} do
      %{conn: conn, workspace: workspace} = register_and_log_in_user(conn)

      Limits.update_workspace_limits!(workspace.id, %{"maxHistoryWindowDays" => 7})

      assert HistorySettings.for_workspace(workspace.id).history_window_days == 7

      assert %{
               "historyWindowDays" => 7,
               "maximums" => %{"historyWindowDays" => 7}
             } =
               conn
               |> get(~p"/api/workspaces/#{workspace.id}/history-settings")
               |> json_response(200)

      assert %{"errors" => %{"historyWindowDays" => ["cannot exceed 7"]}} =
               conn
               |> patch(~p"/api/workspaces/#{workspace.id}/history-settings", %{
                 historyWindowDays: 14
               })
               |> json_response(422)

      assert %{"historyWindowDays" => 5} =
               conn
               |> patch(~p"/api/workspaces/#{workspace.id}/history-settings", %{
                 historyWindowDays: 5
               })
               |> json_response(200)
    end

    test "RateLimit enforces per-minute limits on App API and Agent MCP with 429 + retry-after",
         %{conn: conn} do
      %{conn: owner_conn, workspace: workspace, user: owner} = register_and_log_in_user(conn)
      shared = shared_space!(workspace)
      root = Blocks.create_root_page_in_space!(workspace, owner, shared, "Root")

      # Set tight rate limits for both external app API and MCP.
      Limits.update_workspace_limits!(workspace.id, %{"appApiRpm" => 2, "mcpRpm" => 2})

      # 1) External App API rate limit
      app_block = Blocks.create_child!(root, owner, %{type: :app, text: "Rate Limited App"})

      {:ok, _deployment, _schema} =
        Apps.deploy!(owner, app_block, %{
          "functions" => """
          export const ping = publicQuery({
            handler: async () => "pong"
          });
          """,
          "tables" => [],
          "source" => "cli"
        })

      {_key, server_token} =
        Apps.create_key!(owner, app_block, %{"name" => "srv", "kind" => "server"})

      app_conn = fn ->
        build_conn()
        |> put_req_header("authorization", "Bearer #{server_token}")
        |> post(~p"/api/app/v1/#{app_block.id}/query", %{"name" => "ping", "args" => %{}})
      end

      assert %{"status" => "ok", "result" => "pong"} = json_response(app_conn.(), 200)
      assert %{"status" => "ok", "result" => "pong"} = json_response(app_conn.(), 200)

      third = app_conn.()
      assert %{"code" => "rate_limited"} = json_response(third, 429)
      assert [retry_after] = get_resp_header(third, "retry-after")
      assert String.to_integer(retry_after) >= 1

      # 2) Agent MCP rate limit
      mcp_token = connect_agent_token(owner_conn)

      mcp_call = fn ->
        build_conn()
        |> put_req_header("authorization", "Bearer #{mcp_token}")
        |> post(~p"/api/agent/v1/mcp", %{"jsonrpc" => "2.0", "id" => 1, "method" => "ping"})
      end

      assert %{"result" => %{}} = json_response(mcp_call.(), 200)
      assert %{"result" => %{}} = json_response(mcp_call.(), 200)

      third_mcp = mcp_call.()
      assert %{"error" => %{"code" => -32029}} = json_response(third_mcp, 429)
      assert [mcp_retry] = get_resp_header(third_mcp, "retry-after")
      assert String.to_integer(mcp_retry) >= 1
    end
  end

  describe "Phase 2: Size-based Usage, Reconciliation, Quotas, Privacy, and Workspace API" do
    test "reconciles categories, shared spaces, private spaces without leaking private titles, and skips idle workspaces",
         %{conn: conn} do
      %{conn: owner_conn, workspace: workspace, user: owner} = register_and_log_in_user(conn)

      %{conn: member_conn, user: member} =
        register_and_log_in_user(build_conn(), %{
          workspace: workspace,
          role: "member",
          email: "bob@example.com",
          name: "Bob Member"
        })

      shared = shared_space!(workspace)
      bob_space = Permissions.ensure_personal_space!(workspace, member.id)

      # Shared table with a live row and a soft-deleted row
      shared_root = Blocks.create_root_page_in_space!(workspace, owner, shared, "Shared Home")
      table = Blocks.create_child!(shared_root, owner, %{type: :table, text: "Shared Roadmap"})
      Tables.create_row!(workspace.id, owner.id, Ecto.UUID.generate(), %{"tableId" => table.id})

      deleted_block =
        Blocks.create_child!(shared_root, owner, %{type: :text, text: "Soft deleted note"})

      submit_tx!(workspace.id, owner, [
        %{
          "command" => "update",
          "pointer" => %{"table" => "block", "id" => deleted_block.id},
          "path" => [],
          "args" => %{"alive" => false}
        }
      ])

      # Shared file (unreferenced) + Bob's private file (must never appear in topSharedFiles)
      {:ok, shared_file} =
        Files.create_image_bytes(workspace.id, owner, @tiny_png, "shared-banner.png",
          space_id: shared.id
        )

      # Bob's private page with a sensitive title + uploaded file in Bob's personal space
      _bob_secret_page =
        Blocks.create_root_page_in_space!(workspace, member, bob_space, "SUPER SECRET SALARY NOTES")

      {:ok, bob_file} =
        Files.create_image_bytes(workspace.id, member, @tiny_png, "secret.png",
          space_id: bob_space.id
        )

      assert bob_file.space_id == bob_space.id

      # Reconcile via API as owner
      owner_body =
        owner_conn
        |> post(~p"/api/workspaces/#{workspace.id}/usage/reconcile")
        |> json_response(200)

      assert owner_body["canManage"] == true
      assert owner_body["dbBytes"] > 0
      assert owner_body["fileBytes"] == byte_size(@tiny_png) * 2
      assert owner_body["categories"]["tablesBytes"] > 0
      assert owner_body["categories"]["pagesBytes"] > 0
      assert owner_body["categories"]["deletedBytes"] > 0
      assert owner_body["deletedSummary"]["blocksCount"] >= 1
      assert owner_body["categories"]["filesBytes"] == byte_size(@tiny_png) * 2

      # File breakdown separates private vs unreferenced without leaking private filenames.
      assert owner_body["fileBreakdown"]["privateBytes"] == byte_size(@tiny_png)
      assert owner_body["fileBreakdown"]["unreferencedBytes"] == byte_size(@tiny_png)
      assert owner_body["fileBreakdown"]["unreferencedCount"] == 1

      top_file_names = Enum.map(owner_body["topSharedFiles"], & &1["filename"])
      assert shared_file.filename in top_file_names
      refute "secret.png" in top_file_names

      # Shared table appears in topSharedResources with itemCount and dbBytes/fileBytes;
      # Bob's private page title MUST NEVER appear.
      roadmap = Enum.find(owner_body["topSharedResources"], &(&1["name"] == "Shared Roadmap"))
      assert roadmap != nil
      assert roadmap["itemCount"] == 1
      assert roadmap["dbBytes"] > 0
      assert roadmap["bytes"] == roadmap["dbBytes"] + roadmap["fileBytes"]
      refute Enum.any?(owner_body["topSharedResources"], &(&1["name"] == "SUPER SECRET SALARY NOTES"))

      # Owner sees aggregate totals for Bob's personal space (no page titles).
      bob_summary =
        Enum.find(owner_body["personalSpaces"], &(&1["ownerUserId"] == member.id))

      assert bob_summary != nil
      assert bob_summary["dbBytes"] > 0
      assert bob_summary["fileBytes"] == byte_size(@tiny_png)
      refute Jason.encode!(owner_body) =~ "SUPER SECRET SALARY NOTES"
      refute Jason.encode!(owner_body) =~ "secret.png"

      # Regular member sees workspace totals + ONLY their own personal space.
      member_body =
        member_conn
        |> get(~p"/api/workspaces/#{workspace.id}/usage")
        |> json_response(200)

      assert member_body["canManage"] == false
      assert member_body["categories"] == nil
      assert member_body["fileBreakdown"] == nil
      assert member_body["topSharedFiles"] == []
      assert member_body["sharedSpaces"] == []
      assert member_body["topSharedResources"] == []
      assert length(member_body["personalSpaces"]) == 1
      assert hd(member_body["personalSpaces"])["ownerUserId"] == member.id

      # Member cannot trigger reconcile or edit personal space caps.
      assert member_conn
             |> post(~p"/api/workspaces/#{workspace.id}/usage/reconcile")
             |> json_response(403)

      assert member_conn
             |> patch(~p"/api/workspaces/#{workspace.id}/personal-space-limits", %{
               maxPersonalSpaceDbBytes: 1_000_000
             })
             |> json_response(403)

      # Idle workspace is skipped on subsequent dirty reconciliation (its reconciled_at is unchanged).
      before_reconciled_at = Backend.Repo.get!(Backend.Usage.WorkspaceUsage, workspace.id).reconciled_at
      Usage.reconcile_dirty_workspaces()
      after_reconciled_at = Backend.Repo.get!(Backend.Usage.WorkspaceUsage, workspace.id).reconciled_at
      assert before_reconciled_at == after_reconciled_at

      # A second pass skips every workspace cleanly.
      %{reconciled: reconciled, skipped: skipped} = Usage.reconcile_dirty_workspaces()
      assert reconciled == 0
      assert skipped >= 1

      # Bootstrap includes lightweight usage summary.
      bootstrap =
        owner_conn
        |> get(~p"/api/bootstrap")
        |> json_response(200)

      assert bootstrap["usage"]["state"] == "active"
      assert bootstrap["usage"]["dbBytes"] == owner_body["dbBytes"]
      assert bootstrap["usage"]["fileBytes"] == byte_size(@tiny_png) * 2
    end

    test "over-quota DB blocks new writes while always allowing deletes, and personal space caps isolate personal writes",
         %{conn: conn} do
      %{conn: owner_conn, workspace: workspace, user: owner} = register_and_log_in_user(conn)
      shared = shared_space!(workspace)
      personal_space = Permissions.ensure_personal_space!(workspace, owner.id)

      shared_page = Blocks.create_root_page_in_space!(workspace, owner, shared, "Shared Page")

      personal_page =
        Blocks.create_root_page_in_space!(workspace, owner, personal_space, "Personal Page")

      usage = Usage.reconcile_workspace!(workspace.id)

      # 1) Cap workspace DB right at current size -> creating a new block raises QuotaExceededError.
      Limits.update_workspace_limits!(workspace.id, %{"maxDbBytes" => usage.db_bytes})

      new_block_id = Ecto.UUID.generate()

      assert_raise QuotaExceededError, ~r/database storage quota exceeded/i, fn ->
        submit_tx!(workspace.id, owner, [
          %{
            "command" => "set",
            "pointer" => %{"table" => "block", "id" => new_block_id},
            "path" => [],
            "args" => %{
              "id" => new_block_id,
              "type" => "text",
              "parent_id" => shared_page.id,
              "text" => "Should be rejected when over quota"
            }
          }
        ])
      end

      # Deleting an existing block MUST STILL SUCCEED even while over quota!
      deletable = Blocks.create_child!(shared_page, owner, %{type: :text, text: "To delete"})

      assert [_tx] =
               submit_tx!(workspace.id, owner, [
                 %{
                   "command" => "update",
                   "pointer" => %{"table" => "block", "id" => deletable.id},
                   "path" => [],
                   "args" => %{"alive" => false}
                 }
               ])

      # 2) Lift workspace DB cap and set tight personal-space caps via the owner endpoint.
      Limits.update_workspace_limits!(workspace.id, %{
        "maxDbBytes" => 10_000_000,
        "maxFileBytes" => 10_000_000
      })

      # Owner cannot set personal cap above workspace cap (422).
      assert %{"errors" => %{"maxPersonalSpaceDbBytes" => _}} =
               owner_conn
               |> patch(~p"/api/workspaces/#{workspace.id}/personal-space-limits", %{
                 maxPersonalSpaceDbBytes: 20_000_000
               })
               |> json_response(422)

      # Set tight personal caps (1 byte DB, 10 bytes file).
      assert owner_conn
             |> patch(~p"/api/workspaces/#{workspace.id}/personal-space-limits", %{
               maxPersonalSpaceDbBytes: 1,
               maxPersonalSpaceFileBytes: 10
             })
             |> json_response(200)

      # Writing inside personal space is blocked...
      assert_raise QuotaExceededError, ~r/personal space database storage quota exceeded/i, fn ->
        personal_child_id = Ecto.UUID.generate()

        submit_tx!(workspace.id, owner, [
          %{
            "command" => "set",
            "pointer" => %{"table" => "block", "id" => personal_child_id},
            "path" => [],
            "args" => %{
              "id" => personal_child_id,
              "type" => "text",
              "parent_id" => personal_page.id,
              "text" => "Blocked in personal space"
            }
          }
        ])
      end

      # ...uploading a file to personal space is blocked...
      assert {:error, :personal_space_quota_exceeded} =
               Files.create_image_bytes(workspace.id, owner, @tiny_png, "personal.png",
                 space_id: personal_space.id
               )

      # ...while writing AND uploading in the shared space succeeds!
      shared_child_id = Ecto.UUID.generate()

      assert [_tx] =
               submit_tx!(workspace.id, owner, [
                 %{
                   "command" => "set",
                   "pointer" => %{"table" => "block", "id" => shared_child_id},
                   "path" => [],
                   "args" => %{
                     "id" => shared_child_id,
                     "type" => "text",
                     "parent_id" => shared_page.id,
                     "text" => "Allowed in shared space"
                   }
                 }
               ])

      assert {:ok, _asset} =
               Files.create_image_bytes(workspace.id, owner, @tiny_png, "shared.png",
                 space_id: shared.id
               )
    end

    test "workspace states read_only and suspended block writes and uploads", %{conn: conn} do
      %{workspace: workspace, user: owner} = register_and_log_in_user(conn)
      shared = shared_space!(workspace)
      page = Blocks.create_root_page_in_space!(workspace, owner, shared, "State Page")

      Limits.update_workspace_state!(workspace.id, "read_only")

      assert_raise WorkspaceStateError, ~r/read-only/i, fn ->
        submit_tx!(workspace.id, owner, [
          %{
            "command" => "update",
            "pointer" => %{"table" => "block", "id" => page.id},
            "path" => [],
            "args" => %{"alive" => false}
          }
        ])
      end

      assert {:error, :workspace_read_only} =
               Files.create_image_bytes(workspace.id, owner, @tiny_png, "blocked.png",
                 space_id: shared.id
               )

      Limits.update_workspace_state!(workspace.id, "suspended")

      assert {:error, :workspace_suspended} =
               Files.create_image_bytes(workspace.id, owner, @tiny_png, "suspended.png",
                 space_id: shared.id
               )

      assert_raise WorkspaceStateError, ~r/suspended/i, fn ->
        submit_tx!(workspace.id, owner, [
          %{
            "command" => "pageOpened",
            "pointer" => %{"table" => "block", "id" => page.id},
            "path" => [],
            "args" => %{}
          }
        ])
      end
    end
  end

  describe "Phase 3: Cell Control API (/internal/cell/v1/*)" do
    test "returns 404 when CELL_CONTROL_SECRET is unset and 401 on invalid token", %{conn: conn} do
      Application.delete_env(:backend, :cell_control_secret)

      assert conn
             |> get("/internal/cell/v1/health")
             |> json_response(404)

      Application.put_env(:backend, :cell_control_secret, "super-secret-cell-token")

      assert build_conn()
             |> get("/internal/cell/v1/health")
             |> json_response(401)

      assert build_conn()
             |> put_req_header("authorization", "Bearer wrong-token")
             |> get("/internal/cell/v1/health")
             |> json_response(401)
    end

    test "control plane can inspect health & usage and push workspace limits & state", %{
      conn: conn
    } do
      %{workspace: workspace} = register_and_log_in_user(conn)
      secret = "cell-control-test-secret"
      Application.put_env(:backend, :cell_control_secret, secret)

      ctrl = fn ->
        build_conn()
        |> put_req_header("authorization", "Bearer #{secret}")
      end

      # 1. Health
      health = ctrl.() |> get("/internal/cell/v1/health") |> json_response(200)
      assert health["status"] == "ok"
      assert health["workspacesCount"] >= 1

      # 2. Push limits
      updated =
        ctrl.()
        |> put("/internal/cell/v1/workspaces/#{workspace.id}/limits", %{
          "limits" => %{
            "maxDbBytes" => 524_288_000,
            "maxFileBytes" => 1_073_741_824,
            "maxHistoryWindowDays" => 14,
            "appApiRpm" => 600
          }
        })
        |> json_response(200)

      assert updated["limits"]["maxDbBytes"] == 524_288_000
      assert updated["limits"]["maxFileBytes"] == 1_073_741_824
      assert updated["limits"]["maxHistoryWindowDays"] == 14
      assert updated["limits"]["appApiRpm"] == 600

      # Verify immediately reflected in ETS cache.
      assert Limits.get(workspace.id, :max_db_bytes) == 524_288_000

      # 3. Get limits
      fetched =
        ctrl.()
        |> get("/internal/cell/v1/workspaces/#{workspace.id}/limits")
        |> json_response(200)

      assert fetched["limits"]["maxDbBytes"] == 524_288_000

      # 4. Update state
      state_resp =
        ctrl.()
        |> put("/internal/cell/v1/workspaces/#{workspace.id}/state", %{"state" => "read_only"})
        |> json_response(200)

      assert state_resp["state"] == "read_only"
      assert Limits.workspace_state(workspace.id) == "read_only"

      # 5. Usage with on-demand reconcile
      usage =
        ctrl.()
        |> get("/internal/cell/v1/workspaces/#{workspace.id}/usage?reconcile=true")
        |> json_response(200)

      assert usage["workspaceId"] == workspace.id
      assert usage["state"] == "read_only"
      assert usage["reconciledAt"] != nil
      assert is_integer(usage["dbBytes"])
      assert is_map(usage["categories"])

      # 6. Unknown workspace returns 404
      assert ctrl.()
             |> get("/internal/cell/v1/workspaces/#{Ecto.UUID.generate()}/limits")
             |> json_response(404)
    end
  end

  describe "App deployment retention auto-prune and manual deletion" do
    test "auto-prunes older deployments on settings update and future deploys, and allows manual deletion except active",
         %{conn: conn} do
      %{conn: owner_conn, workspace: workspace, user: owner} = register_and_log_in_user(conn)
      shared = shared_space!(workspace)
      root = Blocks.create_root_page_in_space!(workspace, owner, shared, "App Root")
      app_block = Blocks.create_child!(root, owner, %{type: :app, text: "Pruned App"})

      deploy_ver = fn n ->
        {:ok, dep, _schema} =
          Apps.deploy!(owner, app_block, %{
            "functions" => "export const v = publicQuery({ handler: async () => #{n} });",
            "tables" => [],
            "source" => "cli",
            "note" => "release #{n}"
          })

        dep
      end

      d1 = deploy_ver.(1)
      d2 = deploy_ver.(2)
      d3 = deploy_ver.(3)
      d4 = deploy_ver.(4)

      # Manual delete refuses deleting the currently live deployment (d4).
      assert owner_conn
             |> delete(~p"/api/apps/#{app_block.id}/deployments/#{d4.id}")
             |> json_response(400)

      # Manual delete succeeds for an older deployment (d1).
      assert owner_conn
             |> delete(~p"/api/apps/#{app_block.id}/deployments/#{d1.id}")
             |> response(204)

      remaining = Apps.list_deployments(app_block.id)
      assert Enum.map(remaining, & &1.id) == [d4.id, d3.id, d2.id]
      assert Enum.all?(remaining, &(&1.byteSize > 0))

      # Enable auto-prune (keep last 2) -> immediately prunes d2.
      resp =
        owner_conn
        |> patch(~p"/api/apps/#{app_block.id}/settings", %{deploymentRetentionCount: 2})
        |> json_response(200)

      assert resp["settings"]["deploymentRetentionCount"] == 2
      assert Enum.map(Apps.list_deployments(app_block.id), & &1.id) == [d4.id, d3.id]

      # Deploying v5 automatically prunes d3, keeping only v5 and v4.
      d5 = deploy_ver.(5)
      assert Enum.map(Apps.list_deployments(app_block.id), & &1.id) == [d5.id, d4.id]
    end
  end
end
