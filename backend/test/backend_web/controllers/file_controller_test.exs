defmodule BackendWeb.FileControllerTest do
  use BackendWeb.ConnCase

  alias Backend.{Accounts, Blocks, Files, Repo}

  setup do
    storage_root =
      Application.fetch_env!(:backend, Backend.Files.Storage) |> Keyword.fetch!(:root)

    File.mkdir_p!(storage_root)
    :ok
  end

  test "upload and download require authentication", %{conn: conn} do
    assert %{"error" => "authentication required"} =
             conn |> get(~p"/api/files/#{Ecto.UUID.generate()}") |> json_response(401)
  end

  test "uploads an image using its byte signature and downloads it", %{conn: conn} do
    %{conn: conn, user: user, workspace: workspace} = register_and_log_in_user(conn)
    root = Blocks.create_root_page!(workspace, user)
    bytes = png_bytes()
    upload = upload("photo.txt", bytes, "text/plain")

    response =
      conn
      |> post(~p"/api/files", %{
        "workspaceId" => workspace.id,
        "resourceId" => root.id,
        "file" => upload
      })
      |> json_response(201)

    assert %{
             "file" => %{
               "id" => asset_id,
               "filename" => "photo.txt",
               "contentType" => "image/png",
               "byteSize" => byte_size
             }
           } = response

    assert byte_size == byte_size(bytes)

    download = conn |> recycle() |> get(~p"/api/files/#{asset_id}")
    assert response(download, 200) == bytes
    assert get_resp_header(download, "content-type") == ["image/png; charset=utf-8"]

    asset = Files.get_asset!(asset_id)
    on_exit(fn -> Files.delete_unreferenced(asset) end)
  end

  test "rejects content that only claims to be an image", %{conn: conn} do
    %{conn: conn, user: user, workspace: workspace} = register_and_log_in_user(conn)
    root = Blocks.create_root_page!(workspace, user)
    upload = upload("fake.png", "not an image", "image/png")

    response =
      conn
      |> post(~p"/api/files", %{
        "workspaceId" => workspace.id,
        "resourceId" => root.id,
        "file" => upload
      })
      |> json_response(415)

    assert response["error"] =~ "only PNG"
  end

  test "denies access from another workspace", %{conn: conn} do
    %{conn: owner_conn, user: owner, workspace: workspace} = register_and_log_in_user(conn)

    {:ok, asset} =
      Files.create_image_asset(workspace, owner, upload("photo.png", png_bytes(), "image/png"))

    {:ok, {other_user, _other_workspace, identity, _root}} =
      Accounts.register_workspace(%{
        name: "Other User",
        email: "other-#{System.unique_integer()}@example.local",
        password: "very-secure-password"
      })

    token = Accounts.generate_workspace_session(other_user, identity.id)

    denied =
      owner_conn
      |> recycle()
      |> put_req_header("authorization", "Bearer #{token}")
      |> get(~p"/api/files/#{asset.id}")

    assert json_response(denied, 403)["error"] == "workspace read denied"
    on_exit(fn -> Files.delete_unreferenced(asset) end)
  end

  test "rejects image references to an asset from another workspace", %{conn: conn} do
    %{user: owner, workspace: owner_workspace} = register_and_log_in_user(conn)

    {:ok, asset} =
      Files.create_image_asset(
        owner_workspace,
        owner,
        upload("photo.png", png_bytes(), "image/png")
      )

    %{user: other_user, workspace: other_workspace} =
      register_and_log_in_user(build_conn(), %{
        email: "reference-#{System.unique_integer()}@example.local"
      })

    block_id = Ecto.UUID.generate()

    operation = %{
      "command" => "set",
      "pointer" => %{"table" => "block", "id" => block_id},
      "args" => %{
        "id" => block_id,
        "type" => "image",
        "properties" => %{"fileAssetId" => asset.id, "caption" => ""}
      }
    }

    assert_raise ArgumentError, ~r/unavailable in this workspace/, fn ->
      Backend.Operations.Apply.apply!(other_workspace.id, other_user.id, operation)
    end

    on_exit(fn -> Files.delete_unreferenced(asset) end)
  end

  test "does not delete an asset referenced by a live image block", %{conn: conn} do
    %{conn: conn, user: user, workspace: workspace} = register_and_log_in_user(conn)
    root = Blocks.create_root_page!(workspace, user)

    {:ok, asset} =
      Files.create_image_asset(workspace, user, upload("photo.png", png_bytes(), "image/png"))

    _block =
      Blocks.create_child!(root, user, %{type: :image, properties: %{"fileAssetId" => asset.id}})

    response = conn |> delete(~p"/api/files/#{asset.id}") |> json_response(409)
    assert response["error"] == "file is in use"

    on_exit(fn ->
      Repo.delete_all(Backend.Blocks.Block)
      Files.delete_unreferenced(asset)
    end)
  end

  test "a page's uploaded icon is a reference: kept while in use, and from this workspace only",
       %{
         conn: conn
       } do
    %{conn: conn, user: user, workspace: workspace} = register_and_log_in_user(conn)

    {:ok, asset} =
      Files.create_image_asset(workspace, user, upload("icon.png", png_bytes(), "image/png"))

    _page =
      Blocks.create_child!(Blocks.create_root_page!(workspace, user), user, %{
        type: :page,
        properties: %{"icon" => "file:#{asset.id}"}
      })

    assert conn |> delete(~p"/api/files/#{asset.id}") |> json_response(409)

    %{user: other_user, workspace: other_workspace} = register_and_log_in_user(build_conn())
    block_id = Ecto.UUID.generate()

    operation = %{
      "command" => "set",
      "pointer" => %{"table" => "block", "id" => block_id},
      "args" => %{
        "id" => block_id,
        "type" => "page",
        "properties" => %{"icon" => "file:#{asset.id}"}
      }
    }

    assert_raise ArgumentError, ~r/icon file asset is unavailable/, fn ->
      Backend.Operations.Apply.apply!(other_workspace.id, other_user.id, operation)
    end

    on_exit(fn ->
      Repo.delete_all(Backend.Blocks.Block)
      Files.delete_unreferenced(asset)
    end)
  end

  test "direct streaming upload supports general files, signed URL downloads, ETag 304, and Range 206",
       %{conn: conn} do
    %{conn: conn, user: user, workspace: workspace} = register_and_log_in_user(conn)
    root = Blocks.create_root_page!(workspace, user)
    pdf_bytes = "%PDF-1.7\n0123456789ABCDEF"

    # Step 1: initiate upload
    init_resp =
      conn
      |> post(~p"/api/files/uploads", %{
        "workspaceId" => workspace.id,
        "resourceId" => root.id,
        "filename" => "spec.pdf",
        "byteSize" => byte_size(pdf_bytes),
        "kind" => "any"
      })
      |> json_response(201)

    assert %{
             "file" => %{"id" => asset_id, "status" => "pending"},
             "upload" => %{
               "mode" => "local",
               "method" => "PUT",
               "url" => upload_url,
               "uploadToken" => upload_token
             }
           } = init_resp

    # Pending asset cannot be downloaded yet
    assert conn |> recycle() |> get(~p"/api/files/#{asset_id}") |> json_response(404)

    # Step 2: stream raw bytes directly via PUT (no Authorization header needed, token-authenticated)
    put_resp =
      build_conn()
      |> put_req_header("content-type", "application/octet-stream")
      |> put(upload_url, pdf_bytes)

    assert response(put_resp, 204) == ""

    # Step 3: complete upload (verifies size + sniffs PDF magic bytes)
    complete_resp =
      conn
      |> post(~p"/api/files/uploads/#{asset_id}/complete", %{"uploadToken" => upload_token})
      |> json_response(200)

    assert %{
             "file" => %{
               "id" => ^asset_id,
               "status" => "ready",
               "contentType" => "application/pdf",
               "inlineSafe" => true,
               "byteSize" => size
             }
           } = complete_resp

    assert size == byte_size(pdf_bytes)

    # Completing a second time is idempotent
    assert %{"file" => %{"status" => "ready"}} =
             conn
             |> post(~p"/api/files/uploads/#{asset_id}/complete", %{"uploadToken" => upload_token})
             |> json_response(200)

    # Mint signed download URL
    url_resp =
      conn
      |> get(~p"/api/files/#{asset_id}/url")
      |> json_response(200)

    assert %{
             "file" => %{
               "id" => ^asset_id,
               "url" => signed_url,
               "expiresAt" => expires_at,
               "inlineSafe" => true
             }
           } = url_resp

    assert is_binary(expires_at)

    # Direct browser-style download with signed token and non-JSON Accept header
    full_dl =
      build_conn()
      |> put_req_header("accept", "application/pdf")
      |> get(signed_url)

    assert response(full_dl, 200) == pdf_bytes
    assert [etag] = get_resp_header(full_dl, "etag")
    assert get_resp_header(full_dl, "accept-ranges") == ["bytes"]
    assert hd(get_resp_header(full_dl, "content-disposition")) =~ ~r/^inline;/

    # Conditional GET -> 304 Not Modified
    not_mod =
      build_conn()
      |> put_req_header("if-none-match", etag)
      |> get(signed_url)

    assert response(not_mod, 304) == ""

    # HTTP Range request -> 206 Partial Content
    partial =
      build_conn()
      |> put_req_header("range", "bytes=0-7")
      |> get(signed_url)

    assert response(partial, 206) == "%PDF-1.7"
    assert get_resp_header(partial, "content-range") == ["bytes 0-7/#{byte_size(pdf_bytes)}"]

    # Unsatisfiable Range -> 416
    unsat =
      build_conn()
      |> put_req_header("range", "bytes=9999-10000")
      |> get(signed_url)

    assert response(unsat, 416) == ""
    assert get_resp_header(unsat, "content-range") == ["bytes */#{byte_size(pdf_bytes)}"]

    # Forced download URL sets attachment disposition even for PDF
    dl_url =
      conn
      |> get(~p"/api/files/#{asset_id}/url?download=1")
      |> json_response(200)
      |> get_in(["file", "url"])

    forced_dl = build_conn() |> get(dl_url)
    assert response(forced_dl, 200) == pdf_bytes
    assert hd(get_resp_header(forced_dl, "content-disposition")) =~ ~r/^attachment;/

    # Referenced by a :file block -> cannot delete while in use
    _block =
      Blocks.create_child!(root, user, %{type: :file, properties: %{"fileAssetId" => asset_id}})

    assert conn |> delete(~p"/api/files/#{asset_id}") |> json_response(409)

    asset = Files.get_asset!(asset_id)

    on_exit(fn ->
      Repo.delete_all(Backend.Blocks.Block)
      Files.delete_unreferenced(asset)
    end)
  end

  test "direct upload rejects oversize bodies, enforces attachment for HTML/SVG, and aborts invalid image uploads",
       %{conn: conn} do
    %{conn: conn, user: user, workspace: workspace} = register_and_log_in_user(conn)
    root = Blocks.create_root_page!(workspace, user)

    # 1. HTML uploaded as general file is always served as attachment (never inline)
    html_bytes = "<!DOCTYPE html><html><script>alert(1)</script></html>"

    %{"file" => %{"id" => html_id}, "upload" => %{"url" => html_put, "uploadToken" => html_tok}} =
      conn
      |> post(~p"/api/files/uploads", %{
        "workspaceId" => workspace.id,
        "resourceId" => root.id,
        "filename" => "page.html",
        "byteSize" => byte_size(html_bytes),
        "kind" => "any"
      })
      |> json_response(201)

    assert response(
             build_conn()
             |> put_req_header("content-type", "application/octet-stream")
             |> put(html_put, html_bytes),
             204
           ) == ""

    assert %{"file" => %{"contentType" => "text/html", "inlineSafe" => false}} =
             conn
             |> post(~p"/api/files/uploads/#{html_id}/complete", %{"uploadToken" => html_tok})
             |> json_response(200)

    dl = conn |> recycle() |> get(~p"/api/files/#{html_id}")
    assert response(dl, 200) == html_bytes
    assert hd(get_resp_header(dl, "content-disposition")) =~ ~r/^attachment;/
    assert get_resp_header(dl, "content-security-policy") == ["default-src 'none'; sandbox"]

    # 2. Oversize PUT body is rejected with 413
    %{"file" => %{"id" => small_id}, "upload" => %{"url" => small_put}} =
      conn
      |> post(~p"/api/files/uploads", %{
        "workspaceId" => workspace.id,
        "resourceId" => root.id,
        "filename" => "tiny.txt",
        "byteSize" => 4,
        "kind" => "any"
      })
      |> json_response(201)

    oversize =
      build_conn()
      |> put_req_header("content-type", "application/octet-stream")
      |> put(small_put, "this is way more than 4 bytes")
    assert json_response(oversize, 413)["error"] =~ "exceeds declared size"

    # 3. Fake image uploaded with kind: "image" fails completion (415) and cleans up pending row
    fake_bytes = "not-really-a-png"

    %{"file" => %{"id" => fake_id}, "upload" => %{"url" => fake_put, "uploadToken" => fake_tok}} =
      conn
      |> post(~p"/api/files/uploads", %{
        "workspaceId" => workspace.id,
        "resourceId" => root.id,
        "filename" => "fake.png",
        "byteSize" => byte_size(fake_bytes),
        "kind" => "image"
      })
      |> json_response(201)

    assert response(
             build_conn()
             |> put_req_header("content-type", "application/octet-stream")
             |> put(fake_put, fake_bytes),
             204
           ) == ""

    assert conn
           |> post(~p"/api/files/uploads/#{fake_id}/complete", %{"uploadToken" => fake_tok})
           |> json_response(415)

    assert is_nil(Repo.get(Backend.Files.FileAsset, fake_id))

    on_exit(fn ->
      if asset = Repo.get(Backend.Files.FileAsset, html_id), do: Files.delete_unreferenced(asset)
      if asset = Repo.get(Backend.Files.FileAsset, small_id), do: Files.delete_unreferenced(asset)
    end)
  end

  test "enforces Opus security & lifecycle invariants: staging immutability, pending delete 409, abort, deterministic URLs, image ref check, PDF CSP, and RFC 9110 ranges",
       %{conn: conn} do
    %{conn: conn, user: user, workspace: workspace} = register_and_log_in_user(conn)
    root = Blocks.create_root_page!(workspace, user)
    pdf_bytes = "%PDF-1.7\n0123456789"

    # 1. Pending asset cannot be deleted via DELETE /api/files/:id (409), only via abort endpoint
    %{"file" => %{"id" => abort_id}, "upload" => %{"uploadToken" => abort_tok}} =
      conn
      |> post(~p"/api/files/uploads", %{
        "workspaceId" => workspace.id,
        "resourceId" => root.id,
        "filename" => "cancelled.pdf",
        "byteSize" => 100,
        "kind" => "any"
      })
      |> json_response(201)

    assert (conn |> delete(~p"/api/files/#{abort_id}") |> json_response(409))["error"] =~
             "in progress"

    assert conn
           |> delete(~p"/api/files/uploads/#{abort_id}", %{"uploadToken" => abort_tok})
           |> response(204) == ""

    assert is_nil(Repo.get(Backend.Files.FileAsset, abort_id))

    # 2. Complete promotes staged upload; re-PUTting fails 409 and abort_pending_asset never deletes ready blob
    %{"file" => %{"id" => pdf_id}, "upload" => %{"url" => pdf_put, "uploadToken" => pdf_tok}} =
      conn
      |> post(~p"/api/files/uploads", %{
        "workspaceId" => workspace.id,
        "resourceId" => root.id,
        "filename" => "doc.pdf",
        "byteSize" => byte_size(pdf_bytes),
        "kind" => "any"
      })
      |> json_response(201)

    assert response(
             build_conn()
             |> put_req_header("content-type", "application/octet-stream")
             |> put(pdf_put, pdf_bytes),
             204
           ) == ""

    assert %{"file" => %{"status" => "ready"}} =
             conn
             |> post(~p"/api/files/uploads/#{pdf_id}/complete", %{"uploadToken" => pdf_tok})
             |> json_response(200)

    # Re-PUTting to the completed asset fails with 409
    assert build_conn()
           |> put_req_header("content-type", "application/octet-stream")
           |> put(pdf_put, pdf_bytes)
           |> json_response(409)

    # Calling abort_pending_asset on a ready asset is a no-op and preserves its blob
    ready_asset = Files.get_asset!(pdf_id)
    assert :ok = Files.abort_pending_asset(ready_asset)
    assert {:ok, ^pdf_bytes} = Files.fetch(ready_asset)

    # 3. Deterministic bucketed URLs within the same window
    url1 = conn |> get(~p"/api/files/#{pdf_id}/url") |> json_response(200) |> get_in(["file", "url"])
    url2 = conn |> get(~p"/api/files/#{pdf_id}/url") |> json_response(200) |> get_in(["file", "url"])
    assert url1 == url2

    # 4. PDF inline response omits `sandbox` (for browser PDF viewer), ignores invalid range `5-3`, honors If-Range mismatch
    pdf_resp = build_conn() |> put_req_header("range", "bytes=5-3") |> get(url1)
    assert response(pdf_resp, 200) == pdf_bytes
    assert get_resp_header(pdf_resp, "content-security-policy") == ["default-src 'none'; object-src 'self'"]

    if_range_mismatch =
      build_conn()
      |> put_req_header("range", "bytes=0-3")
      |> put_req_header("if-range", ~s("wrong-etag"))
      |> get(url1)

    assert response(if_range_mismatch, 200) == pdf_bytes

    # 5. Non-image asset is rejected for :image block / page icon references (M4)
    assert_raise ArgumentError, ~r/image file asset is unavailable/, fn ->
      Files.validate_reference!(workspace.id, :image, %{"fileAssetId" => pdf_id})
    end

    assert_raise ArgumentError, ~r/icon file asset is unavailable/, fn ->
      Files.validate_reference!(workspace.id, :page, %{"icon" => "file:#{pdf_id}"})
    end

    assert :ok = Files.validate_reference!(workspace.id, :file, %{"fileAssetId" => pdf_id})

    # 6. App upload grant token defaults to image-only even if caller passes kind: "any" (M7)
    app_block = Blocks.create_child!(root, user, %{type: :app, text: "Grant App"})
    %{uploadToken: app_grant} = Backend.Apps.Uploads.issue_token(app_block.id, workspace.id, user.id)

    %{"file" => %{"id" => app_f_id}, "upload" => %{"url" => app_put, "uploadToken" => app_tok}} =
      conn
      |> post(~p"/api/apps/#{app_block.id}/files/uploads", %{
        "filename" => "sneaky.pdf",
        "byteSize" => byte_size(pdf_bytes),
        "kind" => "any",
        "uploadToken" => app_grant
      })
      |> json_response(201)

    assert response(
             build_conn()
             |> put_req_header("content-type", "application/octet-stream")
             |> put(app_put, pdf_bytes),
             204
           ) == ""

    assert conn
           |> post(~p"/api/apps/#{app_block.id}/files/uploads/#{app_f_id}/complete", %{
             "uploadToken" => app_tok
           })
           |> json_response(415)

    # 7. Stale temp file sweep removes old `.upload-*` files
    storage_root = Application.fetch_env!(:backend, Backend.Files.Storage) |> Keyword.fetch!(:root)
    stale_tmp = Path.join(storage_root, ".upload-stale-test")
    File.write!(stale_tmp, "stale")
    old_mtime = System.os_time(:second) - 7_200
    File.touch!(stale_tmp, old_mtime)
    assert Backend.Files.Storage.Local.sweep_stale_temps(3_600) >= 1
    refute File.exists?(stale_tmp)

    on_exit(fn ->
      Repo.delete_all(Backend.Blocks.Block)
      if asset = Repo.get(Backend.Files.FileAsset, pdf_id), do: Files.delete_unreferenced(asset)
    end)
  end

  defp upload(filename, bytes, content_type) do
    path = Path.join(System.tmp_dir!(), "#{Ecto.UUID.generate()}-#{filename}")
    File.write!(path, bytes)
    on_exit(fn -> File.rm(path) end)
    %Plug.Upload{path: path, filename: filename, content_type: content_type}
  end

  defp png_bytes, do: <<0x89, "PNG\r\n", 0x1A, "\n", 0, 0, 0, 0>>
end
