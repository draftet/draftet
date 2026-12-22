defmodule Backend.Files do
  import Ecto.Query

  alias Backend.Blocks.Block
  alias Backend.Files.{FileAsset, Mime, Storage}
  alias Backend.{Repo, Usage}
  alias Backend.Usage.Tracker

  @upload_token_salt "file_upload_v1"
  @download_hmac_context "file_download_v2"
  @upload_put_ttl_seconds 900
  @upload_complete_ttl_seconds 7_200
  @download_bucket_seconds 1_800
  @download_ttl_seconds 5_400
  @sniff_bytes 4096

  @strict_image_types ~w(image/png image/jpeg image/gif image/webp)
  @deterministic_upload_errors [:empty_file, :size_mismatch, :file_too_large, :unsupported_media_type]

  @doc "Storage key used while an upload is staged (before verification and promotion)."
  def staged_key(storage_key) when is_binary(storage_key), do: "pending/" <> storage_key

  def create_image_asset(workspace, user, %Plug.Upload{} = upload, opts \\ []) do
    with {:ok, stat} <- File.stat(upload.path),
         :ok <- Usage.check_upload_size(workspace.id, stat.size),
         {:ok, content_type} <- Mime.detect(upload.path) do
      persist_asset(workspace, user, upload, stat.size, content_type, opts)
    end
  end

  @doc "Stores any workspace file from a multipart `%Plug.Upload{}` using magic-byte detection."
  def create_file_asset(workspace, user, %Plug.Upload{} = upload, opts \\ []) do
    with {:ok, stat} <- File.stat(upload.path),
         :ok <- Usage.check_upload_size(workspace.id, stat.size),
         {:ok, content_type} <- Mime.detect_general(upload.path, upload.filename, upload.content_type) do
      persist_asset(workspace, user, upload, stat.size, content_type, opts)
    end
  end

  @doc "Stores raw PNG/JPEG/GIF/WebP bytes as a workspace image asset."
  def create_image_bytes(workspace_id, user, bytes, filename \\ "image", opts \\ [])
      when is_binary(workspace_id) and is_binary(bytes) do
    with :ok <- Usage.check_upload_size(workspace_id, byte_size(bytes)),
         {:ok, content_type} <- Mime.detect_bytes(bytes) do
      path = Path.join(System.tmp_dir!(), "n-image-#{Ecto.UUID.generate()}")
      File.write!(path, bytes)

      try do
        upload = %Plug.Upload{path: path, filename: safe_filename(filename || "image")}
        persist_asset(%{id: workspace_id}, user, upload, byte_size(bytes), content_type, opts)
      after
        File.rm(path)
      end
    end
  end

  @doc "Stores a page an agent shows in a session (`Backend.Agents.show_html/4`)."
  def create_html_asset(workspace_id, user, html, opts \\ []) when is_binary(html) do
    path = Path.join(System.tmp_dir!(), "n-html-#{Ecto.UUID.generate()}")
    File.write!(path, html)

    try do
      upload = %Plug.Upload{path: path, filename: "page.html"}
      persist_asset(%{id: workspace_id}, user, upload, byte_size(html), "text/html", opts)
    after
      File.rm(path)
    end
  end

  @doc """
  Initiates a direct upload to a staging key (`pending/<storage_key>`). Serializes quota checks
  and pending reservations per workspace with a PostgreSQL transaction advisory lock so concurrent
  uploads cannot race past workspace, app, or personal-space quotas.
  """
  def initiate_upload(workspace, owner_user, attrs, opts \\ []) do
    space_id = Keyword.get(opts, :space_id)
    uploader_id = Keyword.get(opts, :uploader_id, owner_user.id)
    max_bytes_override = Keyword.get(opts, :max_bytes)

    kind =
      case Keyword.fetch(opts, :forced_kind) do
        {:ok, forced} -> normalize_kind(forced)
        :error -> normalize_kind(Map.get(attrs, "kind") || Map.get(attrs, :kind) || Keyword.get(opts, :kind, :any))
      end

    raw_size = Map.get(attrs, "byteSize") || Map.get(attrs, :byte_size)
    raw_filename = Map.get(attrs, "filename") || Map.get(attrs, :filename) || "file"

    with {:ok, byte_size} <- parse_byte_size(raw_size),
         :ok <- check_max_bytes_override(byte_size, max_bytes_override),
         :ok <- Usage.check_upload_size(workspace.id, byte_size),
         {:ok, asset} <- reserve_pending_asset(workspace.id, space_id, owner_user, raw_filename, byte_size) do
      Tracker.record_file(workspace.id, asset.space_id, asset.byte_size)

      upload_token =
        sign_upload_token(%{
          asset_id: asset.id,
          workspace_id: workspace.id,
          uploader_id: uploader_id,
          byte_size: byte_size,
          kind: Atom.to_string(kind)
        })

      build_upload_instruction(asset, upload_token, byte_size)
    end
  end

  defp reserve_pending_asset(workspace_id, space_id, owner_user, raw_filename, byte_size) do
    id = Ecto.UUID.generate()
    storage_key = "#{workspace_id}/#{String.slice(id, 0, 2)}/#{id}"
    filename = safe_filename(raw_filename)

    asset_attrs = %{
      space_id: space_id,
      storage_backend: Storage.backend_name(),
      storage_key: storage_key,
      filename: filename,
      content_type: "application/octet-stream",
      byte_size: byte_size,
      checksum: "pending",
      status: "pending"
    }

    Repo.transaction(fn ->
      lock_workspace_file_quota!(workspace_id)

      case Usage.check_file_quota(workspace_id, space_id, owner_user, byte_size) do
        :ok ->
          asset = %FileAsset{id: id, workspace_id: workspace_id, created_by: owner_user.id}

          case asset |> FileAsset.changeset(asset_attrs) |> Repo.insert() do
            {:ok, inserted} -> inserted
            {:error, changeset} -> Repo.rollback(changeset)
          end

        {:error, reason} ->
          Repo.rollback(reason)
      end
    end)
  end

  defp build_upload_instruction(asset, upload_token, byte_size) do
    staged = staged_key(asset.storage_key)

    case Storage.presign_put(staged,
           byte_size: byte_size,
           content_type: "application/octet-stream",
           expires_in: @upload_put_ttl_seconds
         ) do
      {:ok, %{url: url, headers: headers, expires_at: expires_at}} ->
        {:ok, asset,
         %{
           mode: "s3",
           method: "PUT",
           url: url,
           headers: headers,
           expiresAt: expires_at,
           uploadToken: upload_token
         }}

      :unsupported ->
        expires_at = DateTime.add(DateTime.utc_now(), @upload_put_ttl_seconds, :second)

        {:ok, asset,
         %{
           mode: "local",
           method: "PUT",
           url: "/api/files/uploads/#{asset.id}?token=#{URI.encode_www_form(upload_token)}",
           headers: %{"content-type" => "application/octet-stream"},
           expiresAt: expires_at,
           uploadToken: upload_token
         }}

      {:error, reason} ->
        abort_pending_asset(asset)
        {:error, reason}
    end
  end

  @doc """
  Completes a pending direct upload: verifies the staged object's exact byte size via `HEAD`,
  sniffs up to 4 KiB via `Range` GET to determine its real MIME type (never trusting client headers),
  promotes the staged object to its immutable final storage key, and atomically flips the DB row
  from `pending` to `ready`.
  """
  def complete_upload(uploader_user, asset_id, upload_token)
      when is_binary(asset_id) and is_binary(upload_token) do
    with {:ok, claims} <- verify_complete_token(upload_token),
         true <-
           claims.asset_id == asset_id and
             claims.workspace_id == uploader_user.workspace_id and
             claims.uploader_id == uploader_user.id,
         %FileAsset{} = asset <- Repo.get(FileAsset, asset_id) do
      cond do
        asset.status == "ready" ->
          {:ok, asset}

        asset.workspace_id != uploader_user.workspace_id ->
          {:error, :forbidden}

        true ->
          verify_and_promote_pending(asset, normalize_kind(claims.kind))
      end
    else
      {:error, :expired} -> {:error, :expired_upload_token}
      {:error, :invalid} -> {:error, :invalid_upload_token}
      false -> {:error, :forbidden}
      nil -> {:error, :not_found}
    end
  end

  @doc """
  Explicitly aborts a pending direct upload (e.g. when the client's PUT fails or is cancelled),
  immediately releasing the reserved quota and cleaning up any staged bytes.
  """
  def abort_upload(uploader_user, asset_id, upload_token)
      when is_binary(asset_id) and is_binary(upload_token) do
    with {:ok, claims} <- verify_complete_token(upload_token),
         true <-
           claims.asset_id == asset_id and
             claims.workspace_id == uploader_user.workspace_id and
             claims.uploader_id == uploader_user.id do
      case Repo.get(FileAsset, asset_id) do
        nil ->
          :ok

        %FileAsset{status: "ready"} ->
          {:error, :already_completed}

        %FileAsset{status: "pending"} = asset ->
          abort_pending_asset(asset)
      end
    else
      {:error, :expired} -> {:error, :expired_upload_token}
      {:error, :invalid} -> {:error, :invalid_upload_token}
      false -> {:error, :forbidden}
    end
  end

  defp verify_and_promote_pending(%FileAsset{} = asset, kind) do
    staged = staged_key(asset.storage_key)

    case Storage.head(staged) do
      {:error, :enoent} ->
        # A concurrent `complete_upload` may have already promoted the staged object.
        case Repo.get(FileAsset, asset.id) do
          %FileAsset{status: "ready"} = ready -> {:ok, ready}
          _ -> {:error, :upload_not_found}
        end

      {:error, reason} ->
        {:error, reason}

      {:ok, %{byte_size: actual_size, etag: etag}} ->
        with :ok <- verify_uploaded_size(asset, actual_size),
             {:ok, header_bytes} <- Storage.fetch_range(staged, 0, min(actual_size, @sniff_bytes)),
             {:ok, detected_type} <- detect_uploaded_mime(kind, header_bytes, asset.filename),
             :ok <- Storage.promote_staged(staged, asset.storage_key) do
          final_checksum = resolve_final_checksum(asset, etag)

          {updated_count, updated_rows} =
            Repo.update_all(
              from(a in FileAsset, where: a.id == ^asset.id and a.status == "pending", select: a),
              set: [
                status: "ready",
                content_type: detected_type,
                checksum: final_checksum,
                updated_at: DateTime.utc_now()
              ]
            )

          case {updated_count, updated_rows} do
            {1, [ready_asset]} ->
              {:ok, ready_asset}

            _ ->
              case Repo.get(FileAsset, asset.id) do
                %FileAsset{status: "ready"} = ready_asset ->
                  {:ok, ready_asset}

                _ ->
                  # The pending row was aborted concurrently; remove the orphaned promoted object.
                  _ = Storage.delete(asset.storage_key)
                  {:error, :not_found}
              end
          end
        else
          {:error, reason} when reason in @deterministic_upload_errors ->
            abort_pending_asset(asset)
            {:error, reason}

          {:error, :enoent} ->
            case Repo.get(FileAsset, asset.id) do
              %FileAsset{status: "ready"} = ready -> {:ok, ready}
              _ -> {:error, :upload_not_found}
            end

          {:error, reason} ->
            # Transient storage/network error: keep pending row & staged bytes so client can retry.
            {:error, reason}
        end
    end
  end

  defp verify_uploaded_size(%FileAsset{byte_size: expected} = asset, actual_size) do
    cond do
      actual_size <= 0 ->
        {:error, :empty_file}

      actual_size != expected ->
        {:error, :size_mismatch}

      true ->
        Usage.check_upload_size(asset.workspace_id, actual_size)
    end
  end

  defp detect_uploaded_mime(:image, bytes, _filename), do: Mime.detect_bytes(bytes)
  defp detect_uploaded_mime(:any, bytes, filename), do: Mime.detect_general_bytes(bytes, filename)

  defp resolve_final_checksum(%FileAsset{checksum: existing}, _etag)
       when is_binary(existing) and existing != "" and existing != "pending",
       do: existing

  defp resolve_final_checksum(_asset, etag) when is_binary(etag) and etag != "",
    do: "etag:#{etag}"

  defp resolve_final_checksum(%FileAsset{storage_key: key}, _etag) do
    case Storage.download_source(key) do
      {:local_path, path} -> checksum(path)
      _ -> "sha256:unknown"
    end
  end

  @doc false
  def commit_local_staged_upload(asset_id, tmp_path, sha256_hex)
      when is_binary(asset_id) and is_binary(tmp_path) and is_binary(sha256_hex) do
    Repo.transaction(fn ->
      case Repo.one(from a in FileAsset, where: a.id == ^asset_id, lock: "FOR UPDATE") do
        %FileAsset{status: "pending", storage_backend: "local"} = asset ->
          staged = staged_key(asset.storage_key)

          case Storage.Local.commit_staged_write(tmp_path, staged) do
            :ok ->
              Repo.update_all(
                from(a in FileAsset, where: a.id == ^asset.id and a.status == "pending"),
                set: [checksum: sha256_hex, updated_at: DateTime.utc_now()]
              )

              :ok

            {:error, reason} ->
              Repo.rollback(reason)
          end

        %FileAsset{status: "ready"} ->
          Repo.rollback(:already_completed)

        _ ->
          Repo.rollback(:not_found)
      end
    end)
    |> case do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Deletes a pending row FIRST (`WHERE status = 'pending'`), and only if this call won the delete
  does it refund reserved quota and remove the staged object. Never touches a `ready` asset's blob.
  """
  def abort_pending_asset(%FileAsset{} = asset) do
    {deleted_count, _} =
      Repo.delete_all(from a in FileAsset, where: a.id == ^asset.id and a.status == "pending")

    if deleted_count == 1 do
      Tracker.record_file(asset.workspace_id, asset.space_id, -asset.byte_size)
      _ = Storage.delete(staged_key(asset.storage_key))
    end

    :ok
  end

  @doc "Called only by `Backend.Files.Cleanup` to sweep expired `pending` reservations."
  def delete_expired_pending(%FileAsset{status: "pending"} = asset) do
    abort_pending_asset(asset)
  end

  def sign_upload_token(claims) when is_map(claims) do
    Phoenix.Token.sign(BackendWeb.Endpoint, @upload_token_salt, claims)
  end

  def verify_upload_token(token) when is_binary(token) do
    Phoenix.Token.verify(BackendWeb.Endpoint, @upload_token_salt, token,
      max_age: @upload_put_ttl_seconds
    )
  end

  def verify_complete_token(token) when is_binary(token) do
    Phoenix.Token.verify(BackendWeb.Endpoint, @upload_token_salt, token,
      max_age: @upload_complete_ttl_seconds
    )
  end

  @doc """
  Deterministic time-bucketed download token (`v2.<exp_unix>.<hmac>`) so repeated URL lookups
  within the same 30-minute window produce the exact same URL (preserving browser cache & ETag)
  while staying valid for 60-90 minutes.
  """
  def sign_download_token(%FileAsset{} = asset, opts \\ []) do
    force_download = Keyword.get(opts, :force_download, false)
    now = Keyword.get(opts, :now, DateTime.utc_now())
    {_bucket_now, expires_at} = download_window(now)
    exp_unix = DateTime.to_unix(expires_at)
    mac = download_token_mac(asset.id, asset.workspace_id, force_download, exp_unix)
    "v2.#{exp_unix}.#{if force_download, do: "1", else: "0"}.#{mac}"
  end

  def verify_download_token(token, expected_asset_id, now \\ DateTime.utc_now())

  def verify_download_token("v2." <> rest, expected_asset_id, now)
      when is_binary(expected_asset_id) do
    with [exp_str, dl_flag, provided_mac] <- String.split(rest, ".", parts: 3),
         {exp_unix, ""} <- Integer.parse(exp_str),
         true <- dl_flag in ["0", "1"],
         true <- DateTime.to_unix(now) <= exp_unix,
         %FileAsset{status: "ready"} = asset <- Repo.get(FileAsset, expected_asset_id) do
      force_download = dl_flag == "1"
      expected_mac = download_token_mac(asset.id, asset.workspace_id, force_download, exp_unix)

      if Plug.Crypto.secure_compare(provided_mac, expected_mac) do
        {:ok, %{asset_id: asset.id, workspace_id: asset.workspace_id, force_download: force_download}}
      else
        {:error, :invalid}
      end
    else
      false -> {:error, :expired}
      _ -> {:error, :invalid}
    end
  end

  def verify_download_token(_, _, _), do: {:error, :invalid}

  defp download_window(now) do
    bucket_unix = div(DateTime.to_unix(now), @download_bucket_seconds) * @download_bucket_seconds
    bucket_now = DateTime.from_unix!(bucket_unix)
    expires_at = DateTime.from_unix!(bucket_unix + @download_ttl_seconds)
    {bucket_now, expires_at}
  end

  defp download_token_mac(asset_id, workspace_id, force_download, exp_unix) do
    secret = BackendWeb.Endpoint.config(:secret_key_base)
    msg = "#{@download_hmac_context}:#{asset_id}:#{workspace_id}:#{force_download}:#{exp_unix}"
    :crypto.mac(:hmac, :sha256, secret, msg) |> Base.url_encode64(padding: false)
  end

  def get_asset!(id), do: Repo.get!(FileAsset, id)

  # A page's, callout's, or app's icon may be an uploaded image, written `file:<id>`.
  def validate_reference!(workspace_id, type, %{"icon" => "file:" <> asset_id})
      when type in [:page, :callout, :app] do
    validate_asset!(workspace_id, asset_id, "icon")
  end

  def validate_reference!(_workspace_id, type, _properties) when type not in [:image, :file],
    do: :ok

  def validate_reference!(_workspace_id, type, %{"fileAssetId" => nil})
      when type in [:image, :file],
      do: :ok

  def validate_reference!(workspace_id, :image, %{"fileAssetId" => asset_id})
      when is_binary(asset_id) do
    validate_asset!(workspace_id, asset_id, "image")
  end

  def validate_reference!(workspace_id, :file, %{"fileAssetId" => asset_id})
      when is_binary(asset_id) do
    validate_asset!(workspace_id, asset_id, "file")
  end

  def validate_reference!(_workspace_id, type, _properties) when type in [:image, :file],
    do: :ok

  defp validate_asset!(workspace_id, asset_id, what) do
    with {:ok, _uuid} <- Ecto.UUID.cast(asset_id),
         %FileAsset{} = asset <-
           Repo.get_by(FileAsset, id: asset_id, workspace_id: workspace_id, status: "ready"),
         true <- valid_content_type_for_ref?(what, asset.content_type) do
      :ok
    else
      _missing -> raise ArgumentError, "#{what} file asset is unavailable in this workspace"
    end
  end

  defp valid_content_type_for_ref?(what, content_type) when what in ["image", "icon"],
    do: content_type in @strict_image_types

  defp valid_content_type_for_ref?(_what, _content_type), do: true

  def fetch(%FileAsset{status: "ready"} = asset), do: Storage.fetch(asset.storage_key)
  def fetch(%FileAsset{}), do: {:error, :not_ready}

  @doc """
  Resolves how to serve `asset` without buffering it in memory:
  * Local backend -> `{:local_path, path}` (served via zero-copy `Plug.Conn.send_file/5`)
  * S3 backend -> time-bucketed `{:presigned_url, url, expires_at}` (direct browser-to-S3 download)
  """
  def download_source(asset, opts \\ [])

  def download_source(%FileAsset{status: "ready"} = asset, opts) do
    force_download = Keyword.get(opts, :force_download, false)
    now = Keyword.get(opts, :now, DateTime.utc_now())
    {bucket_now, _expires_at} = download_window(now)

    disposition =
      Mime.content_disposition(asset.content_type, asset.filename, force_download: force_download)

    Storage.download_source(asset.storage_key,
      now: bucket_now,
      expires_in: Keyword.get(opts, :expires_in, @download_ttl_seconds),
      content_type: asset.content_type,
      content_disposition: disposition,
      cache_control: "private, max-age=3600"
    )
  end

  def download_source(%FileAsset{}, _opts), do: {:error, :not_ready}

  @doc """
  Returns a browser-usable direct URL for `asset`:
  * S3 backend -> time-bucketed SigV4 presigned GET URL directly to S3/R2/CDN (60-90 min validity)
  * Local backend -> time-bucketed HMAC-signed `/api/files/:id?token=...` URL (60-90 min validity)
  """
  def download_url(asset, opts \\ [])

  def download_url(%FileAsset{status: "ready"} = asset, opts) do
    force_download = Keyword.get(opts, :force_download, false)
    now = Keyword.get(opts, :now, DateTime.utc_now())

    case download_source(asset, opts) do
      {:presigned_url, url, expires_at} ->
        {:ok, %{url: url, expires_at: expires_at}}

      {:local_path, _path} ->
        {_bucket_now, expires_at} = download_window(now)
        token = sign_download_token(asset, force_download: force_download, now: now)
        download_qs = if force_download, do: "&download=1", else: ""

        {:ok,
         %{
           url: "/api/files/#{asset.id}?token=#{URI.encode_www_form(token)}#{download_qs}",
           expires_at: expires_at
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def download_url(%FileAsset{}, _opts), do: {:error, :not_ready}

  def delete_unreferenced(%FileAsset{status: "pending"}), do: {:error, :upload_in_progress}

  def delete_unreferenced(%FileAsset{} = asset) do
    if referenced?(asset) do
      {:error, :file_in_use}
    else
      {deleted_count, _} =
        Repo.delete_all(from a in FileAsset, where: a.id == ^asset.id and a.status == "ready")

      if deleted_count == 1 do
        Tracker.record_file(asset.workspace_id, asset.space_id, -asset.byte_size)
        Storage.delete(asset.storage_key)
      else
        :ok
      end
    end
  end

  @doc """
  Deletes an unreferenced file asset owned by an app's service user.
  Returns `:ok`, `{:error, :file_in_use}`, `{:error, :upload_in_progress}`, or `{:error, :not_found}`.
  """
  def delete_app_file(app_user, file_id) when is_binary(file_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(file_id),
         %FileAsset{} = asset <-
           Repo.get_by(FileAsset,
             id: uuid,
             workspace_id: app_user.workspace_id,
             created_by: app_user.id
           ) do
      delete_unreferenced(asset)
    else
      _ -> {:error, :not_found}
    end
  end

  def delete_app_file(_app_user, _file_id), do: {:error, :not_found}

  def referencing_blocks(%FileAsset{} = asset) do
    Repo.all(
      from block in Block,
        where:
          block.workspace_id == ^asset.workspace_id and block.alive == true and
            (fragment("?->>'fileAssetId' = ?", block.properties, ^asset.id) or
               fragment("?->>'icon' = ?", block.properties, ^"file:#{asset.id}"))
    )
  end

  @doc """
  Alive table blocks that reference `asset` in at least one `:file` cell of an alive row.
  """
  def referencing_table_blocks(%FileAsset{} = asset) do
    Repo.all(
      from block in Block,
        join: field in Backend.Tables.Field,
        on:
          field.table_id == block.id and field.workspace_id == block.workspace_id and
            field.type == :file and field.alive == true,
        join: row in Backend.Tables.Row,
        on:
          row.table_id == block.id and row.workspace_id == block.workspace_id and row.alive == true,
        where:
          block.workspace_id == ^asset.workspace_id and block.type == :table and
            block.alive == true and
            fragment("? \\? ?", row.cell_values, type(field.id, :string)) and
            fragment("(? -> ?) \\? ?", row.cell_values, type(field.id, :string), ^asset.id),
        distinct: block.id
    )
  end

  def referenced?(%FileAsset{} = asset) do
    referencing_blocks(asset) != [] or
      referencing_table_blocks(asset) != [] or
      trashed_reference_exists?(asset) or
      page_history_in_use?(asset) or
      Backend.Emojis.file_in_use?(asset.id) or
      agent_activity_in_use?(asset.id) or
      avatar_in_use?(asset)
  end

  # Keeps attachments on soft-deleted blocks/rows intact while they remain recoverable in Trash.
  defp trashed_reference_exists?(%FileAsset{id: asset_id, workspace_id: workspace_id}) do
    icon_ref = "file:#{asset_id}"

    block_ref? =
      Repo.exists?(
        from b in Block,
          where:
            b.workspace_id == ^workspace_id and b.alive == false and
              (fragment("?->>'fileAssetId' = ?", b.properties, ^asset_id) or
                 fragment("?->>'icon' = ?", b.properties, ^icon_ref))
      )

    block_ref? or
      Repo.exists?(
        from b in Block,
          join: f in Backend.Tables.Field,
          on:
            f.table_id == b.id and f.workspace_id == b.workspace_id and f.type == :file,
          join: r in Backend.Tables.Row,
          on: r.table_id == b.id and r.workspace_id == b.workspace_id,
          where:
            b.workspace_id == ^workspace_id and b.type == :table and
              (b.alive == false or r.alive == false or f.alive == false) and
              fragment("? \\? ?", r.cell_values, type(f.id, :string)) and
              fragment("(? -> ?) \\? ?", r.cell_values, type(f.id, :string), ^asset_id)
      )
  end

  defp page_history_in_use?(%FileAsset{id: asset_id, workspace_id: workspace_id}) do
    icon_ref = "file:#{asset_id}"

    Repo.exists?(
      from edit in Backend.Activities.Edit,
        where:
          edit.workspace_id == ^workspace_id and
            (fragment("?->'properties'->>'fileAssetId' = ?", edit.value_before, ^asset_id) or
               fragment("?->'properties'->>'icon' = ?", edit.value_before, ^icon_ref) or
               fragment("?->'properties'->>'fileAssetId' = ?", edit.value_after, ^asset_id) or
               fragment("?->'properties'->>'icon' = ?", edit.value_after, ^icon_ref))
    )
  end

  defp agent_activity_in_use?(asset_id) do
    Repo.exists?(
      from activity in Backend.Agents.Activity,
        where:
          activity.kind == "html" and
            fragment("?->>'fileId' = ?", activity.data, ^asset_id)
    )
  end

  defp avatar_in_use?(%FileAsset{id: asset_id, workspace_id: workspace_id}) do
    refs = [asset_id, "file:#{asset_id}", "/api/files/#{asset_id}"]

    Repo.exists?(
      from user in Backend.Accounts.WorkspaceUser,
        where: user.workspace_id == ^workspace_id and user.avatar in ^refs
    )
  end

  def serialize(asset) do
    %{
      id: asset.id,
      workspaceId: asset.workspace_id,
      filename: asset.filename,
      contentType: asset.content_type,
      byteSize: asset.byte_size,
      checksum: asset.checksum,
      status: asset.status,
      inlineSafe: Mime.inline_safe?(asset.content_type),
      url: "/api/files/#{asset.id}",
      createdAt: asset.inserted_at
    }
  end

  defp persist_asset(workspace, user, upload, byte_size, content_type, opts) do
    id = Ecto.UUID.generate()
    storage_key = "#{workspace.id}/#{String.slice(id, 0, 2)}/#{id}"
    space_id = Keyword.get(opts, :space_id)

    attrs = %{
      id: id,
      workspace_id: workspace.id,
      space_id: space_id,
      created_by: user.id,
      storage_backend: Storage.backend_name(),
      storage_key: storage_key,
      filename: safe_filename(upload.filename),
      content_type: content_type,
      byte_size: byte_size,
      checksum: checksum(upload.path),
      status: "ready"
    }

    with :ok <- Storage.put(storage_key, upload.path) do
      case Repo.transaction(fn ->
             lock_workspace_file_quota!(workspace.id)

             case Usage.check_file_quota(workspace.id, space_id, user, byte_size) do
               :ok ->
                 asset = %FileAsset{id: id, workspace_id: workspace.id, created_by: user.id}

                 case asset |> FileAsset.changeset(attrs) |> Repo.insert() do
                   {:ok, inserted} -> inserted
                   {:error, changeset} -> Repo.rollback(changeset)
                 end

               {:error, reason} ->
                 Repo.rollback(reason)
             end
           end) do
        {:ok, asset} ->
          Tracker.record_file(workspace.id, asset.space_id, asset.byte_size)
          {:ok, asset}

        {:error, reason} ->
          _ = Storage.delete(storage_key)
          {:error, reason}
      end
    end
  end

  defp lock_workspace_file_quota!(workspace_id) do
    Repo.query!("SELECT pg_advisory_xact_lock(hashtext($1))", ["file_quota:#{workspace_id}"])
    :ok
  end

  defp check_max_bytes_override(_byte_size, nil), do: :ok
  defp check_max_bytes_override(byte_size, max) when is_integer(max) and byte_size <= max, do: :ok
  defp check_max_bytes_override(_byte_size, _max), do: {:error, :file_too_large}

  defp checksum(path) do
    path
    |> File.stream!(64 * 1024, [])
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  defp safe_filename(filename) when is_binary(filename) do
    filename
    |> Path.basename()
    |> String.replace(~r/[\x00-\x1F\x7F]/u, "")
    |> String.slice(0, 255)
    |> case do
      "" -> "file"
      safe -> safe
    end
  end

  defp safe_filename(_), do: "file"

  defp parse_byte_size(n) when is_integer(n) and n > 0, do: {:ok, n}
  defp parse_byte_size(0), do: {:error, :empty_file}

  defp parse_byte_size(str) when is_binary(str) do
    case Integer.parse(String.trim(str)) do
      {n, ""} -> parse_byte_size(n)
      _ -> {:error, :invalid_byte_size}
    end
  end

  defp parse_byte_size(_), do: {:error, :invalid_byte_size}

  defp normalize_kind(:image), do: :image
  defp normalize_kind("image"), do: :image
  defp normalize_kind(_), do: :any
end
