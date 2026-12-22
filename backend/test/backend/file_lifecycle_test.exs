defmodule Backend.FileLifecycleTest do
  use BackendWeb.ConnCase, async: false

  alias Backend.{Accounts, Apps, Blocks, Files, Functions, Permissions, Repo, Tables}
  alias Backend.Files.{Cleanup, FileAsset, Storage}

  # Minimal valid 1x1 transparent PNG.
  @tiny_png <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82, 0, 0, 0, 1, 0, 0, 0,
              1, 8, 6, 0, 0, 0, 31, 21, 196, 137, 0, 0, 0, 13, 73, 68, 65, 84, 120, 156, 99, 96,
              0, 0, 0, 2, 0, 1, 226, 33, 188, 51, 0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130>>

  setup do
    {:ok, {owner, workspace, _identity, root}} =
      Accounts.register_workspace(%{
        name: "Owner",
        email: "file-gc-owner-#{System.unique_integer([:positive])}@example.local",
        password: "very-secure-password",
        workspace_name: "FileGcTest"
      })

    app_block = Blocks.create_child!(root, owner, %{type: :app, text: "Gallery App"})
    orig_storage_cfg = Application.get_env(:backend, Backend.Files.Storage)

    on_exit(fn ->
      Application.put_env(:backend, Backend.Files.Storage, orig_storage_cfg)
    end)

    %{
      owner: owner,
      workspace: workspace,
      root: root,
      app_block: app_block,
      storage_cfg: orig_storage_cfg
    }
  end

  test "typed :file column validates assets, enforces cardinality, blocks premature deletion, and sweeps orphans",
       ctx do
    functions_src = """
    export const storeImage = appAction({
      args: { base64: v.string(), filename: v.string() },
      handler: async (ctx, args) => ctx.files.store({ base64: args.base64, filename: args.filename }),
    });

    export const deleteImage = appAction({
      args: { fileId: v.string() },
      handler: async (ctx, args) => ctx.files.delete(args.fileId),
    });

    export const createItem = appMutation({
      args: { name: v.string(), cover: v.array(v.string()) },
      handler: async (ctx, args) => {
        const id = await ctx.db.insert("items", { Name: args.name, Cover: args.cover });
        return { id };
      },
    });

    export const updateCover = appMutation({
      args: { id: v.id(), cover: v.array(v.string()) },
      handler: async (ctx, args) => {
        await ctx.db.patch(args.id, { Cover: args.cover });
        return { ok: true };
      },
    });

    export const removeItem = appMutation({
      args: { id: v.id() },
      handler: async (ctx, args) => {
        await ctx.db.delete(args.id);
        return { ok: true };
      },
    });
    """

    {:ok, _dep, _schema} =
      Apps.deploy!(ctx.owner, ctx.app_block, %{
        "source" => "cli",
        "tables" => [
          %{
            "alias" => "items",
            "owned" => true,
            "name" => "Items",
            "fields" => [
              %{"name" => "Cover", "type" => "file", "config" => %{"cardinality" => "one"}}
            ]
          }
        ],
        "functions" => functions_src
      })

    b64 = Base.encode64(@tiny_png)

    # 1. Store three images via action.
    {:ok, img1} =
      Functions.action(ctx.owner, ctx.app_block.id, "storeImage", %{
        "base64" => b64,
        "filename" => "one.png"
      })

    {:ok, img2} =
      Functions.action(ctx.owner, ctx.app_block.id, "storeImage", %{
        "base64" => b64,
        "filename" => "two.png"
      })

    {:ok, orphan} =
      Functions.action(ctx.owner, ctx.app_block.id, "storeImage", %{
        "base64" => b64,
        "filename" => "abandoned.png"
      })

    # 2. Invalid file UUID and cardinality violations are rejected by the :file column.
    assert {:error, bad_ref} =
             Functions.mutate(ctx.owner, ctx.app_block.id, "createItem", %{
               "name" => "Bad",
               "cover" => [Ecto.UUID.generate()]
             })

    assert bad_ref =~ "file asset is unavailable"

    assert {:error, card_err} =
             Functions.mutate(ctx.owner, ctx.app_block.id, "createItem", %{
               "name" => "TooMany",
               "cover" => [img1["id"], img2["id"]]
             })

    assert card_err =~ "at most one file"

    # 3. Attach img1 to a live row; img1 is now referenced and cannot be deleted yet.
    {:ok, %{"id" => row_id}} =
      Functions.mutate(ctx.owner, ctx.app_block.id, "createItem", %{
        "name" => "Pasta",
        "cover" => [img1["id"]]
      })

    asset1 = Repo.get!(FileAsset, img1["id"])
    orphan_asset = Repo.get!(FileAsset, orphan["id"])
    assert Files.referenced?(asset1)
    refute Files.referenced?(orphan_asset)

    assert {:error, in_use_err} =
             Functions.action(ctx.owner, ctx.app_block.id, "deleteImage", %{
               "fileId" => img1["id"]
             })

    assert in_use_err =~ "still referenced"

    # 4. Cleanup with default 24h grace period does NOT sweep the brand-new orphan yet.
    assert %{deleted: 0} = Cleanup.run(grace_seconds: 86_400)
    assert Repo.get(FileAsset, orphan["id"]) != nil

    # 5. Cleanup with grace_seconds: 0 sweeps abandoned orphan & removes blob, while keeping img1!
    assert %{deleted: 2} = Cleanup.run(grace_seconds: 0)
    assert Repo.get(FileAsset, img1["id"]) != nil
    assert Repo.get(FileAsset, orphan["id"]) == nil
    assert Repo.get(FileAsset, img2["id"]) == nil
    assert {:error, :enoent} = Storage.fetch(orphan_asset.storage_key)

    # 6. Upload a replacement image, swap Cover, then explicitly delete the old img1 via ctx.files.delete!
    {:ok, img3} =
      Functions.action(ctx.owner, ctx.app_block.id, "storeImage", %{
        "base64" => b64,
        "filename" => "three.png"
      })

    {:ok, _} =
      Functions.mutate(ctx.owner, ctx.app_block.id, "updateCover", %{
        "id" => row_id,
        "cover" => [img3["id"]]
      })

    refute Files.referenced?(asset1)

    assert {:ok, %{"deleted" => true}} =
             Functions.action(ctx.owner, ctx.app_block.id, "deleteImage", %{
               "fileId" => img1["id"]
             })

    assert Repo.get(FileAsset, img1["id"]) == nil
    assert {:error, :enoent} = Storage.fetch(asset1.storage_key)

    # 7. Deleting the row moves it to Trash (preserving img3 while recoverable); purging the row
    # makes img3 unreferenced so Cleanup sweeps it automatically!
    {:ok, _} = Functions.mutate(ctx.owner, ctx.app_block.id, "removeItem", %{"id" => row_id})
    asset3 = Repo.get!(FileAsset, img3["id"])
    assert Files.referenced?(asset3)
    Repo.delete!(Repo.get!(Backend.Tables.Row, row_id))
    refute Files.referenced?(asset3)
    assert %{deleted: 1} = Cleanup.run(grace_seconds: 0)
    assert Repo.get(FileAsset, img3["id"]) == nil
    assert {:error, :enoent} = Storage.fetch(asset3.storage_key)
  end

  test "storage quotas reject uploads past app and workspace limits", ctx do
    Application.put_env(
      :backend,
      Backend.Files.Storage,
      Keyword.merge(ctx.storage_cfg, max_app_bytes: 100, max_workspace_bytes: 150)
    )

    {_block, app_user} = Apps.get_app_with_user!(ctx.workspace.id, ctx.app_block.id)

    # @tiny_png is 67 bytes: first upload fits in 100-byte app quota, second exceeds it.
    assert {:ok, first} = Files.create_image_bytes(ctx.workspace.id, app_user, @tiny_png, "a.png")
    assert {:error, :app_quota_exceeded} =
             Files.create_image_bytes(ctx.workspace.id, app_user, @tiny_png, "b.png")

    # Owner upload still fits inside 150-byte workspace quota (67 + 67 = 134 <= 150), third exceeds workspace quota.
    assert {:ok, _second} = Files.create_image_bytes(ctx.workspace.id, ctx.owner, @tiny_png, "c.png")
    assert {:error, :workspace_quota_exceeded} =
             Files.create_image_bytes(ctx.workspace.id, ctx.owner, @tiny_png, "d.png")

    # Deleting the first file frees quota again.
    assert :ok = Files.delete_app_file(app_user, first.id)
    assert {:ok, _third} = Files.create_image_bytes(ctx.workspace.id, app_user, @tiny_png, "e.png")
  end

  test "GET /api/files/:id authorizes readers via a table's :file column", ctx do
    {:ok, {member, _}} =
      Accounts.register_workspace_user(ctx.workspace, %{
        name: "Viewer",
        email: "viewer-#{System.unique_integer([:positive])}@example.local",
        password: "very-secure-password",
        account_type: "member"
      })

    table = Blocks.create_child!(ctx.root, ctx.owner, %{type: :table, text: "Assets"})
    field_id = Ecto.UUID.generate()

    Tables.create_field!(ctx.workspace.id, ctx.owner.id, field_id, %{
      "tableId" => table.id,
      "name" => "Photo",
      "type" => "file",
      "rank" => "b000010",
      "config" => %{"cardinality" => "one"}
    })

    {:ok, asset} = Files.create_image_bytes(ctx.workspace.id, ctx.owner, @tiny_png, "photo.png")
    row_id = Ecto.UUID.generate()
    Tables.create_row!(ctx.workspace.id, ctx.owner.id, row_id, %{"tableId" => table.id})

    Tables.set_cell!(ctx.workspace.id, ctx.owner.id, %{
      "tableId" => table.id,
      "rowId" => row_id,
      "fieldId" => field_id,
      "value" => [asset.id]
    })

    # Grant member view access on the table.
    viewer_role =
      Repo.get_by!(Backend.Permissions.Role, workspace_id: ctx.workspace.id, seed_key: "viewer")

    {:ok, _binding} =
      Permissions.create_binding(ctx.owner, ctx.workspace, %{
        "principalType" => "user",
        "principalId" => member.id,
        "roleId" => viewer_role.id,
        "scopeType" => "resource",
        "scopeId" => table.id
      })

    member_token = Accounts.generate_workspace_session(member)
    member_conn = put_req_header(build_conn(), "authorization", "Bearer #{member_token}")

    resp = get(member_conn, "/api/files/#{asset.id}")
    assert resp.status == 200
    assert resp.resp_body == @tiny_png
  end

  test "app UI file uploads require single-use uploadToken for viewers and enforce rate limiting",
       ctx do
    Backend.Apps.Uploads.reset_for_test()
    orig_upload_cfg = Application.get_env(:backend, Backend.Apps.Uploads, [])

    on_exit(fn ->
      Application.put_env(:backend, Backend.Apps.Uploads, orig_upload_cfg)
      Backend.Apps.Uploads.reset_for_test()
    end)

    {:ok, {viewer, _}} =
      Accounts.register_workspace_user(ctx.workspace, %{
        name: "AppViewer",
        email: "app-viewer-#{System.unique_integer([:positive])}@example.local",
        password: "very-secure-password",
        account_type: "member"
      })

    viewer_role =
      Repo.get_by!(Backend.Permissions.Role, workspace_id: ctx.workspace.id, seed_key: "viewer")

    {:ok, _binding} =
      Permissions.create_binding(ctx.owner, ctx.workspace, %{
        "principalType" => "user",
        "principalId" => viewer.id,
        "roleId" => viewer_role.id,
        "scopeType" => "resource",
        "scopeId" => ctx.app_block.id
      })

    {:ok, _dep, _schema} =
      Apps.deploy!(ctx.owner, ctx.app_block, %{
        "source" => "cli",
        "functions" => """
        export const requestUpload = appMutation(async (ctx) => {
          return ctx.files.generateUploadUrl();
        });
        """
      })

    viewer_token = Accounts.generate_workspace_session(viewer)
    viewer_conn = put_req_header(build_conn(), "authorization", "Bearer #{viewer_token}")

    tmp = Path.join(System.tmp_dir!(), "n-upload-test-#{System.unique_integer([:positive])}.png")
    File.write!(tmp, @tiny_png)
    on_exit(fn -> File.rm(tmp) end)

    make_upload = fn ->
      %Plug.Upload{path: tmp, filename: "pic.png", content_type: "image/png"}
    end

    # 1. Read-only viewer without an upload token is rejected (403).
    no_tok =
      viewer_conn
      |> post("/api/apps/#{ctx.app_block.id}/files", %{"file" => make_upload.()})
      |> json_response(403)

    assert no_tok["error"] =~ "upload token"

    # 2. Mint a single-use token via ctx.files.generateUploadUrl() -> upload succeeds (201).
    {:ok, %{"uploadToken" => token1}} =
      Functions.mutate(viewer, ctx.app_block.id, "requestUpload", %{})

    ok_resp =
      viewer_conn
      |> post("/api/apps/#{ctx.app_block.id}/files", %{
        "file" => make_upload.(),
        "uploadToken" => token1
      })
      |> json_response(201)

    assert is_binary(ok_resp["file"]["id"])

    # 3. Replaying the same single-use token is rejected (403).
    replay =
      viewer_conn
      |> post("/api/apps/#{ctx.app_block.id}/files", %{
        "file" => make_upload.(),
        "uploadToken" => token1
      })
      |> json_response(403)

    assert replay["error"] =~ "already been used"

    # 4. Rate limit kicks in cleanly (429).
    Application.put_env(:backend, Backend.Apps.Uploads, max_uploads_per_minute: 2)

    {:ok, %{"uploadToken" => token2}} =
      Functions.mutate(viewer, ctx.app_block.id, "requestUpload", %{})

    assert viewer_conn
           |> post("/api/apps/#{ctx.app_block.id}/files", %{
             "file" => make_upload.(),
             "uploadToken" => token2
           })
           |> response(201)

    {:ok, %{"uploadToken" => token3}} =
      Functions.mutate(viewer, ctx.app_block.id, "requestUpload", %{})

    rate_resp =
      viewer_conn
      |> post("/api/apps/#{ctx.app_block.id}/files", %{
        "file" => make_upload.(),
        "uploadToken" => token3
      })
      |> json_response(429)

    assert rate_resp["error"] =~ "too many file uploads"
  end

  test "orphan GC preserves files referenced by page history edits until history is trimmed", ctx do
    page = Blocks.create_child!(ctx.root, ctx.owner, %{type: :page, text: "Docs"})
    {:ok, asset} = Files.create_image_bytes(ctx.workspace.id, ctx.owner, @tiny_png, "hist.png")

    img_block =
      Blocks.create_child!(page, ctx.owner, %{
        type: :image,
        properties: %{"fileAssetId" => asset.id}
      })

    # Record a Page History edit referencing this image block, then permanently remove the block
    # so only page_edits retains a reference to the file.
    deleted_block =
      img_block
      |> Ecto.Changeset.change(alive: false)
      |> Repo.update!()

    Backend.Activities.record!(ctx.workspace.id, ctx.owner.id, %{
      img_block.id => {img_block, deleted_block}
    })

    Repo.delete!(deleted_block)

    # Even with grace_seconds: 0, the file is preserved while page_edits references it!
    assert Files.referenced?(asset)
    assert %{deleted: 0} = Cleanup.run(grace_seconds: 0)
    assert Repo.get(FileAsset, asset.id) != nil

    # Once history is trimmed (page_edits removed), Cleanup sweeps the orphan file and its blob.
    Repo.delete_all(Backend.Activities.Edit)
    refute Files.referenced?(asset)
    assert %{deleted: 1} = Cleanup.run(grace_seconds: 0)
    assert Repo.get(FileAsset, asset.id) == nil
    assert {:error, :enoent} = Storage.fetch(asset.storage_key)
  end
end
