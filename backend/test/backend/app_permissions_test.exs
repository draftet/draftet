defmodule Backend.AppPermissionsTest do
  use Backend.DataCase

  alias Backend.{Accounts, Apps, Authz, Blocks, Functions, PageWrites, Permissions, Repo, Tables}
  alias Backend.Blocks.Block
  alias Backend.Permissions.Role

  setup do
    {:ok, {owner, workspace, _identity, root}} =
      Accounts.register_workspace(%{
        name: "AppPerm",
        email: "app-perm-#{System.unique_integer([:positive])}@example.local",
        password: "very-secure-password",
        workspace_name: "AppPerm"
      })

    {:ok, _} = Permissions.update_resource(owner, root, %{permissionMode: "restricted"})
    table = Blocks.create_child!(root, owner, %{type: :table, text: "T"})
    Tables.ensure_required_fields!(workspace.id, owner.id, table.id)

    page = Blocks.create_root_page!(workspace, owner, "Tools")

    user = fn name ->
      {:ok, {user, _identity}} =
        Accounts.register_workspace_user(workspace, %{
          name: name,
          email: "#{name}-#{System.unique_integer([:positive])}@example.local",
          password: "very-secure-password",
          account_type: "member"
        })

      user
    end

    page_editor = user.("page-editor")
    viewer = user.("viewer")
    editor_role = Repo.get_by!(Role, workspace_id: workspace.id, seed_key: "editor")
    viewer_role = Repo.get_by!(Role, workspace_id: workspace.id, seed_key: "viewer")

    {:ok, _} =
      Permissions.create_binding(owner, workspace, %{
        principalType: "user",
        principalId: page_editor.id,
        roleId: editor_role.id,
        scopeType: "resource",
        scopeId: page.id,
        appliesToChildren: true
      })

    %{
      workspace: workspace,
      owner: owner,
      root: Repo.get!(Block, root.id),
      table: Repo.get!(Block, table.id),
      page: Repo.get!(Block, page.id),
      page_editor: page_editor,
      viewer: viewer,
      editor_role: editor_role,
      viewer_role: viewer_role
    }
  end

  describe "an app page" do
    test "requires workspace manage_apps capability to create, update, or delete apps", ctx do
      id = Ecto.UUID.generate()
      create = app_set(id, ctx.page.id, "<p>hi</p>", [])

      # Regular editor without workspace `manage_apps` cannot create an app (even in their own space).
      assert {:error, {:forbidden, %{capability: "manage_apps"}}} =
               write(ctx, ctx.page_editor, [create])

      personal = Permissions.ensure_personal_space!(ctx.workspace, ctx.page_editor.id)

      personal_create = %{
        "command" => "set",
        "pointer" => pointer(Ecto.UUID.generate()),
        "path" => [],
        "args" => %{
          "id" => Ecto.UUID.generate(),
          "type" => "app",
          "space_id" => personal.id,
          "properties" => %{"tables" => []}
        }
      }

      assert {:error, {:forbidden, %{capability: "manage_apps"}}} =
               write(ctx, ctx.page_editor, [personal_create])

      # Owner has `manage_apps` by default and can create the app.
      assert {:ok, _} = write(ctx, ctx.owner, [create])

      # Editor on the app's parent page still cannot update, deploy, or delete it without `manage_apps`.
      assert {:error, {:forbidden, %{capability: "manage_apps"}}} =
               write(ctx, ctx.page_editor, [
                 update_op(id, %{
                   "properties" => %{"tables" => []}
                 })
               ])

      assert {:error, {:forbidden, %{capability: "manage_apps"}}} =
               write(ctx, ctx.page_editor, [update_op(id, %{"alive" => false})])

      app_block = Repo.get!(Block, id)

      assert_raise BackendWeb.ForbiddenError, fn ->
        Apps.deploy!(ctx.page_editor, app_block, %{"ui" => %{"main" => "<p>nope</p>"}})
      end

      # Granting a workspace role with `manage_apps` allows creating and updating apps.
      {:ok, builder_role} =
        Permissions.create_role(ctx.owner, ctx.workspace, %{
          name: "App Builder",
          capabilities: ["manage_apps"]
        })

      {:ok, _binding} =
        Permissions.create_binding(ctx.owner, ctx.workspace, %{
          principalType: "user",
          principalId: ctx.page_editor.id,
          roleId: builder_role.id,
          scopeType: "workspace",
          scopeId: ctx.workspace.id,
          appliesToChildren: true
        })

      # Client update ops can update tables/icon, but `functionsHash` and `uiHashes` are stripped
      # so clients cannot bypass `Apps.deploy!` or mount arbitrary blob hashes.
      forged_hash = Backend.Apps.Blobs.sha256_hex("<p>forged</p>")

      assert {:ok, _} =
               write(ctx, ctx.page_editor, [
                 update_op(id, %{
                   "properties" => %{
                     "functionsHash" => forged_hash,
                     "uiHashes" => %{"main" => forged_hash},
                     "tables" => []
                   }
                 })
               ])

      reloaded_after_update = Repo.get!(Block, id)
      assert reloaded_after_update.properties["functionsHash"] == nil
      assert reloaded_after_update.properties["uiHashes"] == %{}

      assert {:ok, _deployment, _schema} =
               Apps.deploy!(ctx.page_editor, Repo.get!(Block, id), %{
                 "ui" => %{"main" => "<p>deployed</p>"}
               })
    end

    test "binds external tables only when the writer can edit those tables", ctx do
      # Grant `manage_apps` to `page_editor` so this test isolates external table binding rules.
      {:ok, builder_role} =
        Permissions.create_role(ctx.owner, ctx.workspace, %{
          name: "App Builder",
          capabilities: ["manage_apps"]
        })

      {:ok, _} =
        Permissions.create_binding(ctx.owner, ctx.workspace, %{
          principalType: "user",
          principalId: ctx.page_editor.id,
          roleId: builder_role.id,
          scopeType: "workspace",
          scopeId: ctx.workspace.id,
          appliesToChildren: true
        })

      id = Ecto.UUID.generate()

      create =
        app_set(id, ctx.page.id, "<p>hi</p>", [%{"alias" => "t", "tableId" => ctx.table.id}])

      assert {:error, {:forbidden, %{capability: "edit_content"}}} =
               write(ctx, ctx.page_editor, [create])

      assert {:ok, _} = write(ctx, ctx.owner, [create])

      change =
        update_op(id, %{
          "properties" => %{
            "tables" => [%{"alias" => "t", "tableId" => ctx.table.id}]
          }
        })

      assert {:error, {:forbidden, _}} = write(ctx, ctx.page_editor, [change])

      # Without external tables, the page's own editor can save.
      empty =
        update_op(id, %{
          "properties" => %{"tables" => []}
        })

      assert {:ok, _} = write(ctx, ctx.page_editor, [empty])
      assert {:ok, _} = write(ctx, ctx.owner, [change])

      # Deleting takes the page alone; restoring checks its bound tables again.
      assert {:ok, _} = write(ctx, ctx.page_editor, [update_op(id, %{"alive" => false})])

      assert {:error, {:forbidden, _}} =
               write(ctx, ctx.page_editor, [update_op(id, %{"alive" => true})])

      assert {:ok, _} = write(ctx, ctx.owner, [update_op(id, %{"alive" => true})])
    end

    test "owned tables are private from app viewers, accessible to app editors and app user",
         ctx do
      app_block = Blocks.create_child!(ctx.page, ctx.owner, %{type: :app, text: "Survey"})
      owned_table = Apps.create_owned_table!(ctx.owner, app_block, "responses", name: "Responses")

      # Share the app as Viewer with `ctx.viewer` (like a survey respondent).
      {:ok, _} =
        Permissions.create_binding(ctx.owner, ctx.workspace, %{
          principalType: "user",
          principalId: ctx.viewer.id,
          roleId: ctx.viewer_role.id,
          scopeType: "resource",
          scopeId: app_block.id,
          appliesToChildren: true
        })

      {:ok, %{user: app_user}} = Apps.open(ctx.owner, app_block.id)

      # Viewer can use the app, CANNOT view or edit its owned table.
      assert Authz.can?(ctx.viewer, :view, app_block)
      refute Authz.can?(ctx.viewer, :view, owned_table)

      # App editor (`page_editor` has edit_content on `page` -> inherits to `app_block`) CAN edit owned tables.
      assert Authz.can?(ctx.page_editor, :edit_content, app_block)
      assert Authz.can?(ctx.page_editor, :edit_content, owned_table)

      # The app's own service user automatically has full access to its owned tables.
      assert Authz.can?(app_user, :view, owned_table)
      assert Authz.can?(app_user, :edit_content, owned_table)
      assert Authz.can?(app_user, :delete_content, owned_table)
    end

    test "app-owned table schema is locked against UI/table-admin mutations even for workspace owners",
         ctx do
      app_block = Blocks.create_child!(ctx.page, ctx.owner, %{type: :app, text: "Locked App"})

      owned_table =
        Apps.create_owned_table!(ctx.owner, app_block, "items",
          name: "Items",
          fields: [%{"name" => "Score", "type" => "number"}]
        )

      # Schema mutations (adding a field) on an app-owned table are blocked even for the owner.
      create_field_op = %{
        "command" => "createTableField",
        "pointer" => pointer(Ecto.UUID.generate()),
        "path" => [],
        "args" => %{
          "tableId" => owned_table.id,
          "name" => "Rogue",
          "type" => "text",
          "rank" => "b999",
          "config" => %{}
        }
      }

      assert {:error, {:forbidden, %{capability: "schema_owned_by_app"}}} =
               write(ctx, ctx.owner, [create_field_op])

      # Row creation on the app-owned table still works normally for editors/owners.
      row_id = Ecto.UUID.generate()

      create_row_op = %{
        "command" => "createTableRow",
        "pointer" => pointer(row_id),
        "path" => [],
        "args" => %{"tableId" => owned_table.id}
      }

      assert {:ok, _} = write(ctx, ctx.owner, [create_row_op])
    end
  end

  describe "embed-granted app access" do
    test "host-page viewers can interact with an embedded app entry without access to the private app page",
         ctx do
      # Private app lives under restricted `ctx.root`: `ctx.viewer` has NO access to it.
      app_block =
        Blocks.create_child!(ctx.root, ctx.owner, %{
          type: :app,
          text: "Private Survey App"
        })

      {:ok, _, _} =
        Apps.deploy!(ctx.owner, app_block, %{
          "ui" => %{"main" => "<h1>Admin</h1>", "form" => "<h1>Survey Form</h1>"},
          "functions" => """
          export const whoami = appQuery(async (ctx) => ({
            id: ctx.auth?.id ?? null,
            canEdit: ctx.auth?.canEdit ?? false
          }));
          export const ping = appMutation(async (ctx, { msg }) => ({
            by: ctx.auth?.id ?? null,
            msg
          }));
          """
        })

      host_page = Blocks.create_root_page!(ctx.workspace, ctx.owner, "Public Survey Host")

      {:ok, _} =
        Permissions.update_resource(ctx.owner, host_page, %{permissionMode: "restricted"})

      {:ok, _} =
        Permissions.create_binding(ctx.owner, ctx.workspace, %{
          principalType: "user",
          principalId: ctx.viewer.id,
          roleId: ctx.viewer_role.id,
          scopeType: "resource",
          scopeId: host_page.id,
          appliesToChildren: true
        })

      embed =
        Blocks.create_child!(host_page, ctx.owner, %{
          type: :app_embed,
          properties: %{"appId" => app_block.id, "entry" => "form", "props" => %{}}
        })

      # Viewer cannot view or open the app page directly.
      refute Authz.can?(ctx.viewer, :view, app_block)
      assert :forbidden = Apps.open(ctx.viewer, app_block.id)
      assert :forbidden = Apps.describe(ctx.viewer, app_block.id)
      assert :forbidden = Functions.query(ctx.viewer, app_block.id, "whoami", %{})

      # Via the embed on `host_page`, viewer gets ONLY the embedded UI entry (`form`), never `main`.
      assert {:ok, desc} = Apps.describe(ctx.viewer, app_block.id, embed_block_id: embed.id)
      assert desc.ui == %{"form" => "<h1>Survey Form</h1>"}
      assert desc.entries == ["form"]
      assert desc.canEdit == false
      assert desc.canManage == false
      assert desc.canEmbed == false

      # Direct viewer/owner sees all entries and `canEmbed: true`.
      assert {:ok, owner_desc} = Apps.describe(ctx.owner, app_block.id, embed_block_id: embed.id)
      assert owner_desc.entries == ["form", "main"]
      assert owner_desc.canEmbed == true

      # Queries run with caller's `ctx.auth` when passing `embed_block_id`.
      assert {:ok, %{"id" => viewer_id, "canEdit" => false}, _read} =
               Functions.query(ctx.viewer, app_block.id, "whoami", %{}, embed_block_id: embed.id)

      assert viewer_id == ctx.viewer.id

      # Deleting the embed block immediately revokes embed-granted access.
      assert {:ok, _} = write(ctx, ctx.owner, [update_op(embed.id, %{"alive" => false})])
      assert :forbidden = Apps.open(ctx.viewer, app_block.id, embed_block_id: embed.id)

      assert :forbidden =
               Functions.query(ctx.viewer, app_block.id, "whoami", %{}, embed_block_id: embed.id)

      # Soft-deleting the host page also revokes embed-granted access even if embed stays alive.
      embed2 =
        Blocks.create_child!(host_page, ctx.owner, %{
          type: :app_embed,
          properties: %{"appId" => app_block.id, "entry" => "form", "props" => %{}}
        })

      assert {:ok, _} = Apps.open(ctx.viewer, app_block.id, embed_block_id: embed2.id)
      assert {:ok, _} = write(ctx, ctx.owner, [update_op(host_page.id, %{"alive" => false})])
      assert :forbidden = Apps.open(ctx.viewer, app_block.id, embed_block_id: embed2.id)
    end

    test "creating, editing, moving, or restoring an app_embed requires :share_resource on the target app",
         ctx do
      app_block =
        Blocks.create_child!(ctx.root, ctx.owner, %{
          type: :app,
          text: "Secret App"
        })

      {:ok, _, _} =
        Apps.deploy!(ctx.owner, app_block, %{
          "ui" => %{"main" => "<h1>Admin</h1>", "form" => "<h1>Form</h1>"}
        })

      other_page = Blocks.create_root_page!(ctx.workspace, ctx.owner, "Other Page")

      {:ok, _} =
        Permissions.create_binding(ctx.owner, ctx.workspace, %{
          principalType: "user",
          principalId: ctx.page_editor.id,
          roleId: ctx.editor_role.id,
          scopeType: "resource",
          scopeId: other_page.id,
          appliesToChildren: true
        })

      # Only users with :share_resource on the app see it in embeddable list.
      assert Enum.any?(Apps.list_embeddable_apps(ctx.owner), &(&1.block_id == app_block.id))
      refute Enum.any?(Apps.list_embeddable_apps(ctx.page_editor), &(&1.block_id == app_block.id))

      # Page editor without access to `app_block` cannot create an embed pointing to it.
      rogue_embed_id = Ecto.UUID.generate()

      assert {:error, {:forbidden, %{capability: "share_resource"}}} =
               write(ctx, ctx.page_editor, [
                 embed_set(rogue_embed_id, ctx.page.id, app_block.id, "form")
               ])

      # Even Viewer access on the app is not enough to embed it for others.
      {:ok, _} =
        Permissions.create_binding(ctx.owner, ctx.workspace, %{
          principalType: "user",
          principalId: ctx.page_editor.id,
          roleId: ctx.viewer_role.id,
          scopeType: "resource",
          scopeId: app_block.id
        })

      refute Enum.any?(Apps.list_embeddable_apps(ctx.page_editor), &(&1.block_id == app_block.id))

      assert {:error, {:forbidden, %{capability: "share_resource"}}} =
               write(ctx, ctx.page_editor, [
                 embed_set(rogue_embed_id, ctx.page.id, app_block.id, "form")
               ])

      # Owner embeds the app with entry "form" on `ctx.page`.
      embed_id = Ecto.UUID.generate()

      assert {:ok, _} =
               write(ctx, ctx.owner, [embed_set(embed_id, ctx.page.id, app_block.id, "form")])

      # Page editor cannot switch the embed's entry from "form" to "main".
      assert {:error, {:forbidden, %{capability: "share_resource"}}} =
               write(ctx, ctx.page_editor, [
                 update_op(embed_id, %{
                   "properties" => %{"appId" => app_block.id, "entry" => "main", "props" => %{}}
                 })
               ])

      # Page editor cannot move the embed onto another page.
      assert {:error, {:forbidden, %{capability: "share_resource"}}} =
               write(ctx, ctx.page_editor, [
                 %{
                   "command" => "setParent",
                   "pointer" => pointer(embed_id),
                   "path" => [],
                   "args" => %{"parentId" => other_page.id}
                 }
               ])

      # Page editor CAN remove the embed from their own page, and CANNOT restore it afterwards.
      assert {:ok, _} = write(ctx, ctx.page_editor, [update_op(embed_id, %{"alive" => false})])

      assert {:error, {:forbidden, %{capability: "share_resource"}}} =
               write(ctx, ctx.page_editor, [update_op(embed_id, %{"alive" => true})])
    end
  end

  defp write(ctx, user, operations),
    do: PageWrites.submit(user, ctx.workspace.id, operations, Ecto.UUID.generate())

  defp pointer(id), do: %{"table" => "block", "id" => id}

  defp app_set(id, parent_id, _html, tables) do
    %{
      "command" => "set",
      "pointer" => pointer(id),
      "path" => [],
      "args" => %{
        "id" => id,
        "type" => "app",
        "parent_id" => parent_id,
        "properties" => %{"tables" => tables}
      }
    }
  end

  defp update_op(id, args),
    do: %{"command" => "update", "pointer" => pointer(id), "path" => [], "args" => args}

  defp embed_set(id, parent_id, app_id, entry) do
    %{
      "command" => "set",
      "pointer" => pointer(id),
      "path" => [],
      "args" => %{
        "id" => id,
        "type" => "app_embed",
        "parent_id" => parent_id,
        "properties" => %{"appId" => app_id, "entry" => entry, "props" => %{}}
      }
    }
  end
end
