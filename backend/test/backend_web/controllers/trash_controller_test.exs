defmodule BackendWeb.TrashControllerTest do
  use BackendWeb.ConnCase, async: false

  import Ecto.Query

  alias Backend.{Accounts, Blocks, Files, Messages, Operations, Permissions, Repo, Tables, Trash}
  alias Backend.Blocks.Block
  alias Backend.Tables.{Field, Row}

  setup %{conn: conn} do
    {:ok, {owner, workspace, _identity, root}} =
      Accounts.register_workspace(%{
        name: "Owner",
        email: "trash-owner-#{System.unique_integer([:positive])}@example.local",
        password: "very-secure-password",
        workspace_name: "Trash Test"
      })

    token = Accounts.generate_workspace_session(owner)
    authed = put_req_header(conn, "authorization", "Bearer #{token}")

    {:ok, conn: authed, owner: owner, workspace: workspace, root: root}
  end

  defp soft_delete_block!(workspace, user, block) do
    ops = [
      %{
        "command" => "update",
        "pointer" => %{"table" => "block", "id" => block.id, "workspaceId" => workspace.id},
        "path" => [],
        "args" => %{"alive" => false}
      }
    ]

    ops =
      if block.parent_id do
        ops ++
          [
            %{
              "command" => "listRemove",
              "pointer" => %{
                "table" => "block",
                "id" => block.parent_id,
                "workspaceId" => workspace.id
              },
              "path" => ["children"],
              "args" => %{"id" => block.id}
            }
          ]
      else
        ops
      end

    Operations.submit!(
      %{
        "workspaceId" => workspace.id,
        "requestId" => Ecto.UUID.generate(),
        "deviceId" => "test",
        "transactions" => [
          %{
            "clientTransactionId" => Ecto.UUID.generate(),
            "clientCreatedAt" => DateTime.to_iso8601(DateTime.utc_now()),
            "operations" => ops
          }
        ]
      },
      user
    )
  end

  test "lists trashed pages and rows, supports search/filter, and restores them", %{
    conn: conn,
    owner: owner,
    workspace: workspace,
    root: root
  } do
    parent = Repo.get!(Block, root.id)
    page = Blocks.create_child!(parent, owner, %{type: :page, text: "Q4 Planning"})
    table = Blocks.create_child!(parent, owner, %{type: :table, text: "Roadmap"})
    Tables.ensure_required_fields!(workspace.id, owner.id, table.id)

    row =
      Tables.create_row!(workspace.id, owner.id, Ecto.UUID.generate(), %{"tableId" => table.id})

    title_field =
      Repo.one!(
        from f in Field,
          where: f.workspace_id == ^workspace.id and f.table_id == ^table.id and f.type == :title
      )

    Tables.set_cell!(workspace.id, owner.id, %{
      "tableId" => table.id,
      "rowId" => row.id,
      "fieldId" => title_field.id,
      "value" => "Launch Trash UI"
    })

    soft_delete_block!(workspace, owner, page)
    Tables.delete_row!(workspace.id, owner.id, row.id, %{"tableId" => table.id})

    reloaded_page = Repo.get!(Block, page.id)
    assert reloaded_page.alive == false
    assert reloaded_page.deleted_at != nil
    assert reloaded_page.deleted_by == owner.id

    reloaded_row = Repo.get!(Row, row.id)
    assert reloaded_row.alive == false
    assert reloaded_row.deleted_at != nil
    assert reloaded_row.deleted_by == owner.id

    # List all trash
    res =
      conn
      |> get("/api/workspaces/#{workspace.id}/trash")
      |> json_response(200)

    assert res["settings"]["retentionDays"] == 30
    assert res["canManageWorkspace"] == true
    ids = MapSet.new(res["items"], & &1["id"])
    assert MapSet.member?(ids, page.id)
    assert MapSet.member?(ids, row.id)

    # Filter by kind=rows & search query
    filtered =
      conn
      |> get("/api/workspaces/#{workspace.id}/trash?kind=rows&q=launch")
      |> json_response(200)

    assert [row_item] = filtered["items"]
    assert row_item["kind"] == "row"
    assert row_item["id"] == row.id
    assert row_item["tableTitle"] == "Roadmap"
    assert row_item["expiresAt"] != nil

    # Restore page and verify reattached to parent
    conn
    |> post("/api/workspaces/#{workspace.id}/trash/block/#{page.id}/restore")
    |> json_response(200)

    restored_page = Repo.get!(Block, page.id)
    assert restored_page.alive == true
    assert restored_page.deleted_at == nil
    assert restored_page.parent_id == parent.id
    assert page.id in Repo.get!(Block, parent.id).children

    # Restore row
    conn
    |> post("/api/workspaces/#{workspace.id}/trash/row/#{row.id}/restore")
    |> json_response(200)

    restored_row = Repo.get!(Row, row.id)
    assert restored_row.alive == true
    assert restored_row.deleted_at == nil
  end

  test "updates workspace retention setting and enforces permissions and validation", %{
    conn: conn,
    workspace: workspace
  } do
    # Read workspace retention setting
    initial =
      conn
      |> get("/api/workspaces/#{workspace.id}/trash-settings")
      |> json_response(200)

    assert initial["retentionDays"] == 30

    # Update to 14 days
    res =
      conn
      |> patch("/api/workspaces/#{workspace.id}/trash-settings", %{"retentionDays" => 14})
      |> json_response(200)

    assert res["retentionDays"] == 14

    # Disable auto-delete (null)
    res2 =
      conn
      |> patch("/api/workspaces/#{workspace.id}/trash-settings", %{"retentionDays" => nil})
      |> json_response(200)

    assert res2["retentionDays"] == nil

    # Reject out-of-range value
    conn
    |> patch("/api/workspaces/#{workspace.id}/trash-settings", %{"retentionDays" => 0})
    |> json_response(422)

    # Non-admin member cannot change workspace retention
    {:ok, {member, _identity}} =
      Accounts.register_workspace_user(workspace, %{
        name: "Member",
        email: "trash-member-#{System.unique_integer([:positive])}@example.local",
        password: "very-secure-password",
        account_type: "member"
      })

    member_token = Accounts.generate_workspace_session(member)

    build_conn()
    |> put_req_header("authorization", "Bearer #{member_token}")
    |> patch("/api/workspaces/#{workspace.id}/trash-settings", %{"retentionDays" => 7})
    |> json_response(403)
  end

  test "permanent delete purges subtrees and respects permissions", %{
    conn: conn,
    owner: owner,
    workspace: workspace,
    root: root
  } do
    parent = Repo.get!(Block, root.id)
    page1 = Blocks.create_child!(parent, owner, %{type: :page, text: "Delete Me"})
    child_text = Blocks.create_child!(page1, owner, %{type: :text, text: "Inner body"})

    # Private page belonging to owner shouldn't be visible to or deletable by another member
    personal_space = Permissions.ensure_personal_space!(workspace, owner.id)

    private_page =
      %Block{}
      |> Block.system_changeset(%{
        id: Ecto.UUID.generate(),
        workspace_id: workspace.id,
        space_id: personal_space.id,
        type: :page,
        alive: true,
        text: "Owner Secret",
        created_by: owner.id,
        updated_by: owner.id
      })
      |> Repo.insert!()

    soft_delete_block!(workspace, owner, page1)
    soft_delete_block!(workspace, owner, private_page)

    {:ok, {member, _identity}} =
      Accounts.register_workspace_user(workspace, %{
        name: "Viewer",
        email: "trash-viewer-#{System.unique_integer([:positive])}@example.local",
        password: "very-secure-password",
        account_type: "member"
      })

    member_token = Accounts.generate_workspace_session(member)

    member_trash =
      build_conn()
      |> put_req_header("authorization", "Bearer #{member_token}")
      |> get("/api/workspaces/#{workspace.id}/trash")
      |> json_response(200)

    refute Enum.any?(member_trash["items"], &(&1["id"] == private_page.id))

    build_conn()
    |> put_req_header("authorization", "Bearer #{member_token}")
    |> delete("/api/workspaces/#{workspace.id}/trash/block/#{private_page.id}")
    |> json_response(403)

    # Permanently delete page1 (must remove child_text too)
    conn
    |> delete("/api/workspaces/#{workspace.id}/trash/block/#{page1.id}")
    |> json_response(200)

    assert Repo.get(Block, page1.id) == nil
    assert Repo.get(Block, child_text.id) == nil
    assert Repo.get(Block, private_page.id) != nil
  end

  test "periodic cleanup purges expired trash and keeps non-expired items, live-reply stubs, and trashed file references",
       %{owner: owner, workspace: workspace, root: root} do
    {:ok, workspace} = Trash.update_settings(workspace, %{"retentionDays" => 7})

    parent = Repo.get!(Block, root.id)
    old_page = Blocks.create_child!(parent, owner, %{type: :page, text: "Old Trashed"})
    fresh_page = Blocks.create_child!(parent, owner, %{type: :page, text: "Recent Trashed"})

    soft_delete_block!(workspace, owner, old_page)
    soft_delete_block!(workspace, owner, fresh_page)

    ten_days_ago = DateTime.add(DateTime.utc_now(), -10, :day)
    two_days_ago = DateTime.add(DateTime.utc_now(), -2, :day)

    Repo.update_all(
      from(b in Block, where: b.id == ^old_page.id),
      set: [deleted_at: ten_days_ago]
    )

    Repo.update_all(
      from(b in Block, where: b.id == ^fresh_page.id),
      set: [deleted_at: two_days_ago]
    )

    # Attach a file to fresh_page via an image block inside it; file GC must NOT delete it
    # while fresh_page is still in trash.
    asset_id = Ecto.UUID.generate()
    storage_key = "#{workspace.id}/#{asset_id}"
    :ok = Backend.Files.Storage.put_binary(storage_key, "png")

    asset =
      %Backend.Files.FileAsset{
        id: asset_id,
        workspace_id: workspace.id,
        space_id: fresh_page.space_id,
        created_by: owner.id,
        filename: "keep.png",
        content_type: "image/png",
        byte_size: 3,
        storage_backend: Backend.Files.Storage.backend_name(),
        storage_key: storage_key,
        checksum: Base.encode16(:crypto.hash(:sha256, "png"), case: :lower),
        status: "ready"
      }
      |> Repo.insert!()

    Repo.update_all(
      from(a in Backend.Files.FileAsset, where: a.id == ^asset.id),
      set: [inserted_at: ten_days_ago]
    )

    _img =
      Blocks.create_child!(fresh_page, owner, %{
        type: :image,
        properties: %{"fileAssetId" => asset.id}
      })

    # Soft-deleted standalone message older than retention gets purged, while one with a live reply stays.
    channel = Blocks.create_child!(parent, owner, %{type: :conversation, text: "General"})
    conv = Messages.create_channel_for_block!(channel, owner.id)
    {:ok, old_msg} = Messages.create_message(owner, conv.id, %{"body" => "bye"})
    {:ok, _} = Messages.delete_message(owner, conv.id, old_msg.id)

    Repo.update_all(
      from(m in Backend.Messages.Message, where: m.id == ^old_msg.id),
      set: [deleted_at: ten_days_ago]
    )

    # File cleanup runs first: asset referenced by trashed page survives!
    Files.Cleanup.run(grace_seconds: 60)
    assert Repo.get(Backend.Files.FileAsset, asset.id) != nil

    # Trash cleanup runs: purges old_page and old_msg, preserves fresh_page!
    stats = Trash.Cleanup.run(workspace_id: workspace.id)
    assert stats.blocks >= 1
    assert stats.messages >= 1
    assert Repo.get(Block, old_page.id) == nil
    assert Repo.get(Block, fresh_page.id) != nil
    assert Repo.get(Backend.Messages.Message, old_msg.id) == nil

    # Now permanently delete fresh_page -> file cleanup CAN collect the orphaned file!
    {:ok, _} = Trash.permanently_delete_block(owner, workspace, fresh_page.id)
    Files.Cleanup.run(grace_seconds: 60)
    assert Repo.get(Backend.Files.FileAsset, asset.id) == nil
  end

  test "trash enforces restricted row permissions, manage_apps for apps, and supports recover_content",
       %{owner: owner, workspace: workspace, root: root} do
    {:ok, {editor_user, _}} =
      Accounts.register_workspace_user(workspace, %{
        name: "Table Editor",
        email: "trash-table-editor@example.local",
        password: "very-secure-password",
        account_type: "member"
      })

    {:ok, {recoverer, _}} =
      Accounts.register_workspace_user(workspace, %{
        name: "Recoverer",
        email: "trash-recoverer@example.local",
        password: "very-secure-password",
        account_type: "member"
      })

    editor_role =
      Permissions.list_roles(workspace.id) |> Enum.find(&(&1.seed_key == "editor"))

    {:ok, recover_role} =
      Permissions.create_role(owner, workspace, %{
        "name" => "Trash Recoverer",
        "capabilities" => ["view", "recover_content"]
      })

    parent = Repo.get!(Block, root.id)
    table = Blocks.create_child!(parent, owner, %{type: :table, text: "Private Deals"})
    Tables.ensure_required_fields!(workspace.id, owner.id, table.id)

    {:ok, _} =
      Permissions.create_binding(owner, workspace, %{
        principalType: "user",
        principalId: editor_user.id,
        roleId: editor_role.id,
        scopeType: "resource",
        scopeId: table.id
      })

    row =
      Tables.create_row!(workspace.id, owner.id, Ecto.UUID.generate(), %{"tableId" => table.id})

    row_page = Tables.ensure_row_page!(workspace.id, row.id, owner)
    {:ok, _} = Permissions.update_resource(owner, row_page, %{permissionMode: "restricted"})
    Tables.delete_row!(workspace.id, owner.id, row.id, %{"tableId" => table.id})

    # Table editor cannot restore or permanently delete a restricted row they lack access to
    assert {:error, :forbidden} = Trash.restore_row(editor_user, workspace, row.id)
    assert {:error, :forbidden} = Trash.permanently_delete_row(editor_user, workspace, row.id)

    # Trashed app requires workspace :manage_apps to restore or permanently delete
    app_block = Blocks.create_child!(parent, owner, %{type: :app, text: "Internal App"})

    {:ok, _} =
      Permissions.create_binding(owner, workspace, %{
        principalType: "user",
        principalId: editor_user.id,
        roleId: editor_role.id,
        scopeType: "resource",
        scopeId: app_block.id
      })

    soft_delete_block!(workspace, owner, app_block)

    assert {:error, :forbidden} = Trash.restore_block(editor_user, workspace, app_block.id)

    assert {:error, :forbidden} =
             Trash.permanently_delete_block(editor_user, workspace, app_block.id)

    # :recover_content allows restoring a trashed page without :edit_content
    page = Blocks.create_child!(parent, owner, %{type: :page, text: "Recoverable Doc"})

    {:ok, _} =
      Permissions.create_binding(owner, workspace, %{
        principalType: "user",
        principalId: recoverer.id,
        roleId: recover_role.id,
        scopeType: "resource",
        scopeId: page.id
      })

    soft_delete_block!(workspace, owner, page)
    assert {:ok, %{id: restored_id}} = Trash.restore_block(recoverer, workspace, page.id)
    assert restored_id == page.id

    # Restoring from under an ALIVE restricted parent keeps the parent and never exposes to the Space
    {:ok, {outsider, _}} =
      Accounts.register_workspace_user(workspace, %{
        name: "Space Viewer",
        email: "trash-space-viewer@example.local",
        password: "very-secure-password",
        account_type: "member"
      })

    restricted_parent =
      Blocks.create_child!(parent, owner, %{type: :page, text: "Restricted Parent"})

    {:ok, restricted_parent} =
      Permissions.update_resource(owner, restricted_parent, %{permissionMode: "restricted"})

    secret_child =
      Blocks.create_child!(restricted_parent, owner, %{type: :page, text: "Secret Child"})

    {:ok, _} =
      Permissions.create_binding(owner, workspace, %{
        principalType: "user",
        principalId: recoverer.id,
        roleId: recover_role.id,
        scopeType: "resource",
        scopeId: secret_child.id
      })

    soft_delete_block!(workspace, owner, secret_child)

    assert {:ok, %{parentId: kept_parent_id}} =
             Trash.restore_block(recoverer, workspace, secret_child.id)

    assert kept_parent_id == restricted_parent.id
    refute Backend.Authz.can?(outsider, :view, Repo.get!(Block, secret_child.id))

    # Restoring when the restricted parent is DELETED refuses with :restore_parent_first
    # (preventing both space exposure and locking out the person restoring)
    soft_delete_block!(workspace, owner, secret_child)
    soft_delete_block!(workspace, owner, restricted_parent)

    assert {:error, :restore_parent_first} =
             Trash.restore_block(recoverer, workspace, secret_child.id)

    refute Backend.Authz.can?(outsider, :view, Repo.get!(Block, secret_child.id))

    # Restricted row whose page block is missing refuses restore/delete (no table fallback)
    orphan_row =
      Tables.create_row!(workspace.id, owner.id, Ecto.UUID.generate(), %{"tableId" => table.id})

    Repo.delete_all(from b in Block, where: b.id == ^orphan_row.id)

    Repo.update_all(
      from(r in Row, where: r.id == ^orphan_row.id),
      set: [restricted: true, alive: false, deleted_at: DateTime.utc_now()]
    )

    assert {:error, :forbidden} = Trash.restore_row(editor_user, workspace, orphan_row.id)

    assert {:error, :forbidden} =
             Trash.permanently_delete_row(editor_user, workspace, orphan_row.id)

    # Permanently deleting or restoring a page containing a nested app requires :manage_apps
    folder_page = Blocks.create_child!(parent, owner, %{type: :page, text: "App Container"})
    _nested_app = Blocks.create_child!(folder_page, owner, %{type: :app, text: "Nested App"})

    {:ok, _} =
      Permissions.create_binding(owner, workspace, %{
        principalType: "user",
        principalId: editor_user.id,
        roleId: editor_role.id,
        scopeType: "resource",
        scopeId: folder_page.id
      })

    soft_delete_block!(workspace, owner, folder_page)
    assert {:error, :forbidden} = Trash.restore_block(editor_user, workspace, folder_page.id)

    assert {:error, :forbidden} =
             Trash.permanently_delete_block(editor_user, workspace, folder_page.id)
  end

  test "Trash.list redacts Space names the viewer cannot view and avoids N+1 ancestor queries", %{
    workspace: workspace,
    owner: owner
  } do
    %{user: guest} =
      register_and_log_in_user(build_conn(), %{
        workspace: workspace,
        email: "trash-guest-space@example.local",
        role: "guest"
      })

    {:ok, secret_space} = Permissions.create_space(owner, workspace, %{name: "Layoffs 2027"})

    secret_page =
      Blocks.create_root_page_in_space!(workspace, owner, secret_space, "Shared Trashed Page")

    secret_table =
      Blocks.create_child!(secret_page, owner, %{type: :table, text: "Shared Table"})

    secret_row =
      Tables.create_row!(workspace.id, owner.id, Ecto.UUID.generate(), %{
        "tableId" => secret_table.id
      })

    viewer_role = Enum.find(Permissions.list_roles(workspace.id), &(&1.seed_key == "viewer"))

    {:ok, _} =
      Permissions.create_binding(owner, workspace, %{
        principalType: "user",
        principalId: guest.id,
        roleId: viewer_role.id,
        scopeType: "resource",
        scopeId: secret_page.id,
        appliesToChildren: true
      })

    # Soft-delete the row while its table is alive, plus a separate trashed page in secret_space
    other_page =
      Blocks.create_root_page_in_space!(workspace, owner, secret_space, "Other Trashed Page")

    {:ok, _} =
      Permissions.create_binding(owner, workspace, %{
        principalType: "user",
        principalId: guest.id,
        roleId: viewer_role.id,
        scopeType: "resource",
        scopeId: other_page.id
      })

    Repo.update_all(
      from(r in Row, where: r.id == ^secret_row.id),
      set: [alive: false, deleted_at: DateTime.utc_now()]
    )

    soft_delete_block!(workspace, owner, other_page)

    %{items: items} = Trash.list(guest, workspace)
    page_item = Enum.find(items, &(&1.id == other_page.id))
    row_item = Enum.find(items, &(&1.id == secret_row.id))

    assert page_item != nil
    assert page_item.spaceName == nil
    assert row_item != nil
    assert row_item.spaceName == nil

    # Owner who can view the Space still sees its name
    %{items: owner_items} = Trash.list(owner, workspace)
    assert Enum.find(owner_items, &(&1.id == other_page.id)).spaceName == "Layoffs 2027"
    assert Enum.find(owner_items, &(&1.id == secret_row.id)).spaceName == "Layoffs 2027"
  end
end
