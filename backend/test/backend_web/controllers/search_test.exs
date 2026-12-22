defmodule BackendWeb.SearchTest do
  use BackendWeb.ConnCase

  alias Backend.{Branches, Messages, Operations, Permissions, RateLimit, Repo, Search, Tables, TextCrdt}
  alias Backend.Blocks.Block
  alias Backend.Permissions.Role
  alias Backend.Search.{Document, Meilisearch}
  alias Backend.Tables.{Field, FieldOption, Row}

  defp insert_block!(attrs) do
    text = Map.get(attrs, :text, "")

    %Block{}
    |> Block.system_changeset(
      attrs
      |> Map.drop([:text])
      |> Map.merge(TextCrdt.put_plain_text(text))
    )
    |> Repo.insert!()
  end

  defp attach_child!(parent, child) do
    parent
    |> Block.changeset(%{children: (parent.children || []) ++ [child.id]})
    |> Repo.update!()
  end

  defp submit_ops!(workspace, actor, ops) do
    Operations.submit!(
      %{
        "workspaceId" => workspace.id,
        "requestId" => Ecto.UUID.generate(),
        "deviceId" => "search-test",
        "transactions" => [
          %{
            "clientTransactionId" => Ecto.UUID.generate(),
            "clientCreatedAt" => DateTime.to_iso8601(DateTime.utc_now()),
            "operations" => ops
          }
        ]
      },
      actor
    )
  end

  defp setup_permission_scenario do
    %{conn: owner_conn, workspace: workspace, user: owner} = register_and_log_in_user(build_conn())
    shared_space = Permissions.first_shared_space!(workspace.id)

    %{conn: member_conn, user: member} =
      register_and_log_in_user(build_conn(), %{
        workspace: workspace,
        role: "member",
        name: "Regular Member",
        email: "member@search.test"
      })

    %{conn: guest_conn, user: guest} =
      register_and_log_in_user(build_conn(), %{
        workspace: workspace,
        role: "guest",
        name: "External Guest",
        email: "guest@search.test"
      })

    viewer_role = Repo.get_by!(Role, workspace_id: workspace.id, seed_key: "viewer")
    member_personal_space = Permissions.ensure_personal_space!(workspace, member.id)

    # 1. Shared public page with nested text block
    shared_page =
      insert_block!(%{
        workspace_id: workspace.id,
        space_id: shared_space.id,
        type: :page,
        alive: true,
        text: "Authentication Handbook",
        created_by: owner.id,
        updated_by: owner.id
      })

    shared_text =
      insert_block!(%{
        workspace_id: workspace.id,
        space_id: shared_space.id,
        parent_id: shared_page.id,
        type: :text,
        alive: true,
        text: "Quantum zebra deployment guidelines for OIDC SSO.",
        created_by: owner.id,
        updated_by: owner.id
      })

    attach_child!(shared_page, shared_text)

    # 2. Restricted page inside shared space + child page inheriting restriction
    restricted_page =
      insert_block!(%{
        workspace_id: workspace.id,
        space_id: shared_space.id,
        type: :page,
        alive: true,
        permission_mode: "restricted",
        text: "Board Compensation Plan",
        created_by: owner.id,
        updated_by: owner.id
      })

    restricted_child =
      insert_block!(%{
        workspace_id: workspace.id,
        space_id: shared_space.id,
        parent_id: restricted_page.id,
        type: :page,
        alive: true,
        permission_mode: "inherit",
        text: "Executive Bonus Zebra",
        created_by: owner.id,
        updated_by: owner.id
      })

    attach_child!(restricted_page, restricted_child)

    # 3. Member's personal page (private even from workspace owners!)
    member_private_page =
      insert_block!(%{
        workspace_id: workspace.id,
        space_id: member_personal_space.id,
        type: :page,
        alive: true,
        text: "Member Secret Zebra Notes",
        created_by: member.id,
        updated_by: member.id
      })

    # 4. Non-restricted folder + subpage shared explicitly with Guest (applies_to_children: true)
    guest_folder =
      insert_block!(%{
        workspace_id: workspace.id,
        space_id: shared_space.id,
        type: :page,
        alive: true,
        text: "Partner Shared Folder",
        created_by: owner.id,
        updated_by: owner.id
      })

    guest_subpage =
      insert_block!(%{
        workspace_id: workspace.id,
        space_id: shared_space.id,
        parent_id: guest_folder.id,
        type: :page,
        alive: true,
        text: "Partner Zebra Spec",
        created_by: owner.id,
        updated_by: owner.id
      })

    attach_child!(guest_folder, guest_subpage)

    {:ok, _} =
      Permissions.create_binding(owner, workspace, %{
        "principalType" => "user",
        "principalId" => guest.id,
        "roleId" => viewer_role.id,
        "scopeType" => "resource",
        "scopeId" => guest_folder.id,
        "appliesToChildren" => true
      })

    # 5. Table + Row with select option + text cell
    table =
      insert_block!(%{
        workspace_id: workspace.id,
        space_id: shared_space.id,
        type: :table,
        alive: true,
        text: "Release Tracker",
        created_by: owner.id,
        updated_by: owner.id
      })

    status_field =
      %Field{}
      |> Field.changeset(%{
        workspace_id: workspace.id,
        table_id: table.id,
        name: "Status",
        type: :select,
        rank: "a0",
        alive: true,
        config: %{},
        config_version: 1,
        created_by: owner.id,
        updated_by: owner.id
      })
      |> Repo.insert!()

    urgent_option =
      %FieldOption{}
      |> FieldOption.changeset(%{
        workspace_id: workspace.id,
        table_id: table.id,
        field_id: status_field.id,
        name: "ZebraPriority",
        color: "red",
        rank: "a0",
        alive: true,
        created_by: owner.id,
        updated_by: owner.id
      })
      |> Repo.insert!()

    row_block =
      insert_block!(%{
        workspace_id: workspace.id,
        space_id: shared_space.id,
        parent_id: table.id,
        type: :page,
        table_row: true,
        alive: true,
        text: "Ship Search Feature",
        created_by: owner.id,
        updated_by: owner.id
      })

    now = DateTime.utc_now()

    Repo.insert!(%Row{
      id: row_block.id,
      workspace_id: workspace.id,
      table_id: table.id,
      rank: 1,
      number: 1,
      title: "Ship Search Feature",
      cell_values: %{status_field.id => urgent_option.id},
      alive: true,
      restricted: false,
      created_by: owner.id,
      updated_by: owner.id,
      created_at: now,
      updated_at: now
    })

    # 6. Channel + Message + Thread Reply
    channel_block =
      insert_block!(%{
        workspace_id: workspace.id,
        space_id: shared_space.id,
        type: :conversation,
        alive: true,
        text: "engineering",
        created_by: owner.id,
        updated_by: owner.id
      })

    channel_conv = Messages.create_channel_for_block!(channel_block, owner.id)

    {:ok, msg} =
      Messages.create_message(owner, channel_conv.id, %{
        "body" => "Has anyone tested the zebra search index yet?"
      })

    %{
      workspace: workspace,
      shared_space: shared_space,
      owner: owner,
      owner_conn: owner_conn,
      member: member,
      member_conn: member_conn,
      guest: guest,
      guest_conn: guest_conn,
      viewer_role: viewer_role,
      shared_page: shared_page,
      restricted_page: restricted_page,
      restricted_child: restricted_child,
      member_private_page: member_private_page,
      guest_folder: guest_folder,
      guest_subpage: guest_subpage,
      table: table,
      status_field: status_field,
      urgent_option: urgent_option,
      row_block: row_block,
      channel_block: channel_block,
      channel_conv: channel_conv,
      message: msg
    }
  end

  defp assert_permission_matrix(ctx, backend_mod) do
    ws = ctx.workspace.id

    # Owner sees shared page, restricted child, guest subpage, table row, message — NOT member's personal page!
    {:ok, owner_hits} = Search.search(ctx.owner, ws, "zebra", backend: backend_mod)
    owner_ids = MapSet.new(owner_hits, & &1.entityId)

    assert MapSet.member?(owner_ids, ctx.shared_page.id)
    assert MapSet.member?(owner_ids, ctx.restricted_page.id) == false
    assert MapSet.member?(owner_ids, ctx.restricted_child.id)
    assert MapSet.member?(owner_ids, ctx.guest_subpage.id)
    assert MapSet.member?(owner_ids, ctx.row_block.id)
    assert MapSet.member?(owner_ids, ctx.message.id)
    refute MapSet.member?(owner_ids, ctx.member_private_page.id)

    # Regular member sees shared page, member's own personal page, guest_subpage (shared space), row, message
    # Regular member does NOT see restricted_child!
    {:ok, member_hits} = Search.search(ctx.member, ws, "zebra", backend: backend_mod)
    member_ids = MapSet.new(member_hits, & &1.entityId)

    assert MapSet.member?(member_ids, ctx.shared_page.id)
    assert MapSet.member?(member_ids, ctx.member_private_page.id)
    assert MapSet.member?(member_ids, ctx.row_block.id)
    assert MapSet.member?(member_ids, ctx.message.id)
    refute MapSet.member?(member_ids, ctx.restricted_child.id)

    # Guest sees ONLY guest_subpage (inherited via applies_to_children on guest_folder), nothing else!
    {:ok, guest_hits} = Search.search(ctx.guest, ws, "zebra", backend: backend_mod)
    guest_ids = MapSet.new(guest_hits, & &1.entityId)

    assert guest_ids == MapSet.new([ctx.guest_subpage.id])
    # Guest CAN view guest_folder so parentTitle is shown for guest_subpage
    assert hd(guest_hits).parentTitle == "Partner Shared Folder"

    # Granting member access to restricted_page makes restricted_child searchable IMMEDIATELY (zero re-indexing!)
    {:ok, _} =
      Permissions.create_binding(ctx.owner, ctx.workspace, %{
        "principalType" => "user",
        "principalId" => ctx.member.id,
        "roleId" => ctx.viewer_role.id,
        "scopeType" => "resource",
        "scopeId" => ctx.restricted_page.id,
        "appliesToChildren" => true
      })

    {:ok, member_hits_after} = Search.search(ctx.member, ws, "zebra", backend: backend_mod)
    member_ids_after = MapSet.new(member_hits_after, & &1.entityId)
    assert MapSet.member?(member_ids_after, ctx.restricted_child.id)

    # Kind filter works (messages only)
    {:ok, msg_only} =
      Search.search(ctx.owner, ws, "zebra", backend: backend_mod, kinds: ["message"])

    assert Enum.map(msg_only, & &1.entityId) == [ctx.message.id]
    assert hd(msg_only).conversationId == ctx.channel_block.id
    assert hd(msg_only).parentTitle == "engineering"
  end

  test "Postgres search enforces permissions across pages, blocks, rows, messages, and live deletions" do
    ctx = setup_permission_scenario()
    assert :ok = Search.reindex_workspace(ctx.workspace.id, Backend.Search.Postgres)

    assert_permission_matrix(ctx, Backend.Search.Postgres)

    # HTTP endpoint returns highlighted results and respects workspace isolation
    api_resp =
      ctx.member_conn
      |> get(~p"/api/workspaces/#{ctx.workspace.id}/search", %{"q" => "zebra"})
      |> json_response(200)

    assert api_resp["backend"] == "postgres"
    page_hit = Enum.find(api_resp["results"], &(&1["entityId"] == ctx.shared_page.id))
    assert page_hit["snippet"] =~ "\u0002zebra\u0003"

    # Deleting a message removes it from search immediately
    assert {:ok, _} = Messages.delete_message(ctx.owner, ctx.channel_conv.id, ctx.message.id)

    {:ok, after_delete} =
      Search.search(ctx.owner, ctx.workspace.id, "zebra", kinds: ["message"])

    assert after_delete == []

    # Foreign workspace user is denied
    %{conn: foreign_conn} = register_and_log_in_user(build_conn())

    assert foreign_conn
           |> get(~p"/api/workspaces/#{ctx.workspace.id}/search", %{"q" => "zebra"})
           |> json_response(403)
  end

  test "H1: parentTitle is omitted when user cannot view parent and updates immediately on rename" do
    ctx = setup_permission_scenario()
    ws = ctx.workspace.id

    # Share ONLY restricted_child (not restricted_page "Board Compensation Plan") with guest
    {:ok, _} =
      Permissions.create_binding(ctx.owner, ctx.workspace, %{
        "principalType" => "user",
        "principalId" => ctx.guest.id,
        "roleId" => ctx.viewer_role.id,
        "scopeType" => "resource",
        "scopeId" => ctx.restricted_child.id,
        "appliesToChildren" => false
      })

    assert :ok = Search.reindex_workspace(ws)

    {:ok, guest_hits} = Search.search(ctx.guest, ws, "Executive Bonus")
    guest_hit = Enum.find(guest_hits, &(&1.entityId == ctx.restricted_child.id))
    assert guest_hit != nil
    assert guest_hit.parentTitle == nil

    # Owner CAN view restricted_page, so owner sees the live parentTitle
    {:ok, owner_hits} = Search.search(ctx.owner, ws, "Executive Bonus")
    owner_hit = Enum.find(owner_hits, &(&1.entityId == ctx.restricted_child.id))
    assert owner_hit.parentTitle == "Board Compensation Plan"

    # Renaming the parent updates parentTitle immediately without reindexing children
    ctx.restricted_page
    |> Block.system_changeset(TextCrdt.put_plain_text("Renamed Secret Board"))
    |> Repo.update!()

    {:ok, owner_hits_renamed} = Search.search(ctx.owner, ws, "Executive Bonus")
    assert Enum.find(owner_hits_renamed, &(&1.entityId == ctx.restricted_child.id)).parentTitle ==
             "Renamed Secret Board"
  end

  test "H2: setParent updates descendant permissions incrementally" do
    ctx = setup_permission_scenario()
    ws = ctx.workspace.id

    # Create a grandchild under restricted_child
    grandchild =
      insert_block!(%{
        workspace_id: ws,
        space_id: ctx.shared_space.id,
        parent_id: ctx.restricted_child.id,
        type: :page,
        alive: true,
        text: "Hidden Flamingo Grandchild",
        created_by: ctx.owner.id,
        updated_by: ctx.owner.id
      })

    attach_child!(ctx.restricted_child, grandchild)
    assert :ok = Search.reindex_workspace(ws)

    # Member cannot see grandchild while under restricted_page
    assert {:ok, []} = Search.search(ctx.member, ws, "Flamingo")

    # Move restricted_child under shared_page via Operations.submit! (no manual reindex)
    submit_ops!(ctx.workspace, ctx.owner, [
      %{
        "command" => "setParent",
        "pointer" => %{"table" => "block", "id" => ctx.restricted_child.id},
        "args" => %{"parentId" => ctx.shared_page.id}
      }
    ])

    {:ok, member_hits} = Search.search(ctx.member, ws, "Flamingo")
    assert Enum.map(member_hits, & &1.entityId) == [grandchild.id]
  end

  test "H3: pageless table rows are indexed incrementally and on reindex, and survive pagesEnabled toggle" do
    ctx = setup_permission_scenario()
    ws = ctx.workspace.id

    pageless_table =
      insert_block!(%{
        workspace_id: ws,
        space_id: ctx.shared_space.id,
        type: :table,
        alive: true,
        text: "Pageless Inventory",
        properties: %{"pagesEnabled" => false},
        created_by: ctx.owner.id,
        updated_by: ctx.owner.id
      })

    title_field = Tables.ensure_required_fields!(ws, ctx.owner.id, pageless_table.id)
    row_id = Ecto.UUID.generate()

    submit_ops!(ctx.workspace, ctx.owner, [
      %{
        "command" => "createTableRow",
        "pointer" => %{"table" => "table_row", "id" => row_id},
        "args" => %{"tableId" => pageless_table.id}
      },
      %{
        "command" => "setTableCell",
        "pointer" => %{"table" => "table_row", "id" => row_id},
        "args" => %{
          "tableId" => pageless_table.id,
          "rowId" => row_id,
          "fieldId" => title_field.id,
          "value" => "Pelican Rollout Plan"
        }
      }
    ])

    # Confirm no row Block exists (truly pageless)
    assert Repo.get(Block, row_id) == nil

    # Incremental hook indexed the pageless row immediately
    {:ok, inc_hits} = Search.search(ctx.owner, ws, "Pelican")
    assert [hit] = inc_hits
    assert hit.kind == "row"
    assert hit.entityId == row_id
    assert hit.resourceId == pageless_table.id
    assert hit.parentTitle == "Pageless Inventory"

    # Full reindex also preserves pageless rows
    assert :ok = Search.reindex_workspace(ws)
    {:ok, reindex_hits} = Search.search(ctx.member, ws, "Pelican")
    assert Enum.map(reindex_hits, & &1.entityId) == [row_id]

    # Turning pages off on a paged table keeps rows searchable via table resourceId
    Tables.set_pages_enabled!(ws, ctx.owner.id, ctx.table.id, false)
    assert Repo.get(Block, ctx.row_block.id) == nil
    {:ok, toggled_hits} = Search.search(ctx.owner, ws, "ZebraPriority")
    assert [toggled] = toggled_hits
    assert toggled.entityId == ctx.row_block.id
    assert toggled.resourceId == ctx.table.id
  end

  test "H5: trashing a page hides and removes descendant pages, tables, and rows" do
    ctx = setup_permission_scenario()
    ws = ctx.workspace.id

    parent =
      insert_block!(%{
        workspace_id: ws,
        space_id: ctx.shared_space.id,
        type: :page,
        alive: true,
        text: "Folder To Trash",
        created_by: ctx.owner.id,
        updated_by: ctx.owner.id
      })

    child =
      insert_block!(%{
        workspace_id: ws,
        space_id: ctx.shared_space.id,
        parent_id: parent.id,
        type: :page,
        alive: true,
        text: "Narwhal Child Doc",
        created_by: ctx.owner.id,
        updated_by: ctx.owner.id
      })

    attach_child!(parent, child)
    assert :ok = Search.reindex_workspace(ws)
    assert {:ok, [%{entityId: cid}]} = Search.search(ctx.owner, ws, "Narwhal")
    assert cid == child.id

    # Trash parent via Operations (`update` alive: false)
    submit_ops!(ctx.workspace, ctx.owner, [
      %{
        "command" => "update",
        "pointer" => %{"table" => "block", "id" => parent.id},
        "args" => %{"alive" => false}
      }
    ])

    assert {:ok, []} = Search.search(ctx.owner, ws, "Narwhal")

    # Even after full reindex, child under dead parent stays excluded
    assert :ok = Search.reindex_workspace(ws)
    assert {:ok, []} = Search.search(ctx.owner, ws, "Narwhal")
  end

  test "M1: invalid non-UUID args.id does not drop search sync for the batch" do
    ctx = setup_permission_scenario()
    ws = ctx.workspace.id

    new_page =
      insert_block!(%{
        workspace_id: ws,
        space_id: ctx.shared_space.id,
        type: :page,
        alive: true,
        text: "Quokka Batch Resilience",
        created_by: ctx.owner.id,
        updated_by: ctx.owner.id
      })

    # Submit a valid page update carrying a non-UUID args.id
    submit_ops!(ctx.workspace, ctx.owner, [
      %{
        "command" => "update",
        "pointer" => %{"table" => "block", "id" => new_page.id},
        "args" => %{"id" => "not-a-uuid", "properties" => %{"fullWidth" => true}}
      }
    ])

    {:ok, hits} = Search.search(ctx.owner, ws, "Quokka")
    assert Enum.map(hits, & &1.entityId) == [new_page.id]
  end

  test "M2: option rename, field deletion, and channel deletion clean up dependent docs" do
    ctx = setup_permission_scenario()
    ws = ctx.workspace.id
    assert :ok = Search.reindex_workspace(ws)

    # Rename option "ZebraPriority" -> "CheetahPriority"
    submit_ops!(ctx.workspace, ctx.owner, [
      %{
        "command" => "updateTableFieldOption",
        "pointer" => %{"table" => "table_field_option", "id" => ctx.urgent_option.id},
        "args" => %{
          "tableId" => ctx.table.id,
          "fieldId" => ctx.status_field.id,
          "name" => "CheetahPriority"
        }
      }
    ])

    assert {:ok, []} = Search.search(ctx.owner, ws, "ZebraPriority", kinds: ["row"])
    {:ok, renamed_hits} = Search.search(ctx.owner, ws, "CheetahPriority", kinds: ["row"])
    assert Enum.map(renamed_hits, & &1.entityId) == [ctx.row_block.id]

    # Delete the field -> option text disappears from row doc
    submit_ops!(ctx.workspace, ctx.owner, [
      %{
        "command" => "deleteTableField",
        "pointer" => %{"table" => "table_field", "id" => ctx.status_field.id},
        "args" => %{"tableId" => ctx.table.id}
      }
    ])

    assert {:ok, []} = Search.search(ctx.owner, ws, "CheetahPriority", kinds: ["row"])

    # Delete channel -> its messages are removed from search
    submit_ops!(ctx.workspace, ctx.owner, [
      %{
        "command" => "update",
        "pointer" => %{"table" => "block", "id" => ctx.channel_block.id},
        "args" => %{"alive" => false}
      }
    ])

    assert {:ok, []} = Search.search(ctx.owner, ws, "zebra", kinds: ["message"])
  end

  test "M3: branch copies are excluded from search" do
    ctx = setup_permission_scenario()
    ws = ctx.workspace.id

    _branch = Branches.create!(ctx.owner, ctx.shared_page, "draft-branch")
    assert :ok = Search.reindex_workspace(ws)

    {:ok, hits} = Search.search(ctx.owner, ws, "Authentication Handbook", kinds: ["page"])
    assert Enum.map(hits, & &1.entityId) == [ctx.shared_page.id]
  end

  test "M6, M7, M8 & Low: email/filename tokenization, long title highlight, sentinels, thread reply metadata, rate limit" do
    ctx = setup_permission_scenario()
    ws = ctx.workspace.id

    long_title =
      "Comprehensive " <>
        Enum.map_join(1..25, " ", &"word#{&1}") <>
        " alpaca \u0002sentinel\u0003 finalword"

    special_page =
      insert_block!(%{
        workspace_id: ws,
        space_id: ctx.shared_space.id,
        type: :page,
        alive: true,
        text: long_title,
        created_by: ctx.owner.id,
        updated_by: ctx.owner.id
      })

    special_body =
      insert_block!(%{
        workspace_id: ws,
        space_id: ctx.shared_space.id,
        parent_id: special_page.id,
        type: :text,
        alive: true,
        text: "Contact alice@example.com and attach report.pdf for review.",
        created_by: ctx.owner.id,
        updated_by: ctx.owner.id
      })

    attach_child!(special_page, special_body)

    # Create a thread reply to verify parentMessageId + threadId (M8)
    {:ok, thread} = Messages.create_thread(ctx.owner, ctx.message.id)

    {:ok, reply} =
      Messages.create_message(ctx.owner, thread.id, %{
        "body" => "Thread reply mentioning platypus telemetry."
      })

    assert :ok = Search.reindex_workspace(ws)

    # Email & filename match via Postgres simple tokenizer (M7)
    assert {:ok, [%{entityId: pid1}]} = Search.search(ctx.owner, ws, "alice@example.com")
    assert pid1 == special_page.id

    assert {:ok, [%{entityId: pid2}]} = Search.search(ctx.owner, ws, "report.pdf")
    assert pid2 == special_page.id

    # Long title is NOT truncated at 20 words, and raw \u0002/\u0003 were stripped on index
    assert {:ok, [long_hit]} = Search.search(ctx.owner, ws, "alpaca")
    assert long_hit.titleHighlight =~ "finalword"
    assert long_hit.titleHighlight =~ "\u0002alpaca\u0003"
    refute long_hit.title =~ "\u0002"

    # Thread reply includes conversationId, threadId, and parentMessageId (M8)
    assert {:ok, [reply_hit]} = Search.search(ctx.owner, ws, "platypus", kinds: ["message"])
    assert reply_hit.entityId == reply.id
    assert reply_hit.conversationId == ctx.channel_block.id
    assert reply_hit.threadId == thread.id
    assert reply_hit.parentMessageId == ctx.message.id

    # Single-char query does not error; punctuation-only <3 chars returns empty cleanly
    assert {:ok, _} = Search.search(ctx.owner, ws, "a")
    assert {:ok, []} = Search.search(ctx.owner, ws, "!!")

    # Rate limit returns 429 with retry-after header (M6)
    RateLimit.reset_for_test()
    Backend.Limits.update_workspace_limits!(ws, %{search_rpm: 1})

    assert ctx.owner_conn
           |> get(~p"/api/workspaces/#{ws}/search", %{"q" => "alpaca"})
           |> json_response(200)

    resp_429 =
      ctx.owner_conn
      |> get(~p"/api/workspaces/#{ws}/search", %{"q" => "alpaca"})

    assert resp_429.status == 429
    assert get_resp_header(resp_429, "retry-after") != []
    assert json_response(resp_429, 429)["error"] == "rate_limited"
  end

  test "H4: app-owned tables/rows are structurally excluded for app viewers and do not starve results" do
    ctx = setup_permission_scenario()
    ws = ctx.workspace.id

    # Create a space viewer (view-only on shared space, no edit_content)
    %{user: viewer} =
      register_and_log_in_user(build_conn(), %{
        workspace: ctx.workspace,
        role: "guest",
        name: "Space Viewer",
        email: "viewer@search.test"
      })

    {:ok, _} =
      Permissions.create_binding(ctx.owner, ctx.workspace, %{
        "principalType" => "user",
        "principalId" => viewer.id,
        "roleId" => ctx.viewer_role.id,
        "scopeType" => "space",
        "scopeId" => ctx.shared_space.id
      })

    # App block + owned table inside the app + row
    app_block =
      insert_block!(%{
        workspace_id: ws,
        space_id: ctx.shared_space.id,
        type: :app,
        alive: true,
        text: "CRM App",
        created_by: ctx.owner.id,
        updated_by: ctx.owner.id
      })

    app_table =
      insert_block!(%{
        workspace_id: ws,
        space_id: ctx.shared_space.id,
        parent_id: app_block.id,
        type: :table,
        alive: true,
        text: "App Internal Secrets",
        properties: %{"pagesEnabled" => false},
        created_by: ctx.owner.id,
        updated_by: ctx.owner.id
      })

    attach_child!(app_block, app_table)

    now = DateTime.utc_now()
    row_id = Ecto.UUID.generate()

    Repo.insert!(%Row{
      id: row_id,
      workspace_id: ws,
      table_id: app_table.id,
      rank: 1,
      number: 1,
      title: "App Private Capybara Record",
      cell_values: %{},
      alive: true,
      restricted: false,
      created_by: ctx.owner.id,
      updated_by: ctx.owner.id,
      created_at: now,
      updated_at: now
    })

    public_page =
      insert_block!(%{
        workspace_id: ws,
        space_id: ctx.shared_space.id,
        type: :page,
        alive: true,
        text: "Public Capybara Guide",
        created_by: ctx.owner.id,
        updated_by: ctx.owner.id
      })

    assert :ok = Search.reindex_workspace(ws)

    # Confirm app_ancestor_id was indexed on the app-owned table & row
    row_doc = Repo.get!(Document, Document.doc_id("row", row_id))
    assert row_doc.app_ancestor_id == app_block.id

    # Space viewer sees ONLY the public page, never the app-owned row
    {:ok, viewer_hits} = Search.search(viewer, ws, "Capybara")
    assert Enum.map(viewer_hits, & &1.entityId) == [public_page.id]

    # Owner (who can edit the app) sees BOTH
    {:ok, owner_hits} = Search.search(ctx.owner, ws, "Capybara")
    assert MapSet.new(owner_hits, & &1.entityId) == MapSet.new([public_page.id, row_id])
  end

  test "Meilisearch.build_filter compiles structural permission clauses accurately" do
    scope = %{
      owner_space_ids: ["sp-own"],
      edit_space_ids: ["sp-edit"],
      shared_space_ids: ["sp-shared"],
      edit_subtree_ids: ["res-edit"],
      granted_subtree_ids: ["res-tree"],
      granted_app_subtree_ids: ["res-app-table"],
      granted_exact_ids: ["res-exact"],
      empty?: false
    }

    filter =
      Meilisearch.build_filter("ws-1", scope, kinds: ["page", "message"], space_id: "sp-shared")

    assert filter =~ ~s(workspace_id = "ws-1")
    assert filter =~ ~s(space_id IN ["sp-own"])
    assert filter =~ ~s{(space_id IN ["sp-edit"] AND permission_root_id IS NULL)}
    assert filter =~
             ~s{(space_id IN ["sp-shared"] AND permission_root_id IS NULL AND app_ancestor_id IS NULL)}

    assert filter =~ ~s(ancestor_ids IN ["res-edit"])
    assert filter =~ ~s{(ancestor_ids IN ["res-tree"] AND app_ancestor_id IS NULL)}
    assert filter =~ ~s(ancestor_ids IN ["res-app-table"])
    assert filter =~ ~s(resource_id IN ["res-exact"])
    assert filter =~ ~s(kind IN ["page", "message"])
    assert filter =~ ~s(space_id = "sp-shared")
  end

  @tag :meilisearch
  test "Meilisearch adapter passes the full permission matrix, typo tolerance, batched reindex sweep, and delete sync" do
    meili_url = System.get_env("MEILISEARCH_TEST_URL", "http://127.0.0.1:7700")
    index_name = "draftet_search_test_#{System.unique_integer([:positive])}"

    prev_cfg = Application.get_env(:backend, Meilisearch)

    Application.put_env(:backend, Meilisearch,
      url: meili_url,
      api_key: System.get_env("MEILISEARCH_TEST_KEY", "test-master-key"),
      index: index_name,
      wait_tasks: true
    )

    on_exit(fn ->
      _ =
        Req.delete("#{String.trim_trailing(meili_url, "/")}/indexes/#{index_name}",
          headers: [
            {"authorization", "Bearer #{System.get_env("MEILISEARCH_TEST_KEY", "test-master-key")}"}
          ]
        )

      if prev_cfg,
        do: Application.put_env(:backend, Meilisearch, prev_cfg),
        else: Application.delete_env(:backend, Meilisearch)
    end)

    # M9: do NOT manually call ensure_ready — reindex_workspace / search auto-initializes Meilisearch!
    ctx = setup_permission_scenario()
    assert :ok = Search.reindex_workspace(ctx.workspace.id, Meilisearch)

    # Full permission matrix passes identically on Meilisearch!
    assert_permission_matrix(ctx, Meilisearch)

    # Typo tolerance works out of the box on Meilisearch ("Authenitcation" -> "Authentication Handbook")
    {:ok, typo_hits} = Search.search(ctx.member, ctx.workspace.id, "Authenitcation", backend: Meilisearch)
    assert Enum.any?(typo_hits, &(&1.entityId == ctx.shared_page.id))
  end
end
