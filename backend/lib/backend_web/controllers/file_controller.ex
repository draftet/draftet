defmodule BackendWeb.FileController do
  use BackendWeb, :controller

  alias Backend.{Apps, Authz, Blocks, Emojis, Files, Workspaces}
  alias Backend.Files.{FileAsset, Mime, Storage}

  @stream_chunk_bytes 64 * 1024

  def create(
        conn,
        %{
          "workspaceId" => workspace_id,
          "resourceId" => resource_id,
          "file" => %Plug.Upload{} = upload
        } = params
      ) do
    user = conn.assigns.current_user
    workspace = Workspaces.get_workspace!(workspace_id)
    resource = Blocks.get_block!(resource_id)

    if resource.workspace_id == workspace.id and Authz.can?(user, :edit_content, resource) do
      result =
        if params["kind"] == "any" do
          Files.create_file_asset(workspace, user, upload, space_id: resource.space_id)
        else
          Files.create_image_asset(workspace, user, upload, space_id: resource.space_id)
        end

      case result do
        {:ok, asset} -> conn |> put_status(:created) |> json(%{file: Files.serialize(asset)})
        {:error, reason} -> upload_error(conn, reason, params["kind"])
      end
    else
      conn |> put_status(:forbidden) |> json(%{status: "error", error: "resource write denied"})
    end
  rescue
    Ecto.NoResultsError ->
      conn |> put_status(:not_found) |> json(%{status: "error", error: "workspace not found"})
  end

  def create(conn, _params) do
    conn
    |> put_status(:bad_request)
    |> json(%{status: "error", error: "workspaceId, resourceId, and file are required"})
  end

  @doc """
  Step 1 of direct upload (`POST /api/files/uploads`): checks permissions and quota (under a
  per-workspace advisory lock), reserves a `pending` `FileAsset`, and returns a presigned S3
  staging PUT URL or signed local streaming PUT URL.
  """
  def create_upload(
        conn,
        %{"workspaceId" => workspace_id, "resourceId" => resource_id} = params
      ) do
    user = conn.assigns.current_user
    workspace = Workspaces.get_workspace!(workspace_id)
    resource = Blocks.get_block!(resource_id)

    if resource.workspace_id == workspace.id and Authz.can?(user, :edit_content, resource) do
      case Files.initiate_upload(workspace, user, params,
             space_id: resource.space_id,
             uploader_id: user.id
           ) do
        {:ok, asset, upload} ->
          conn
          |> put_status(:created)
          |> json(%{file: Files.serialize(asset), upload: upload})

        {:error, reason} ->
          upload_error(conn, reason, params["kind"])
      end
    else
      conn |> put_status(:forbidden) |> json(%{status: "error", error: "resource write denied"})
    end
  rescue
    Ecto.NoResultsError ->
      conn |> put_status(:not_found) |> json(%{status: "error", error: "resource not found"})

    Ecto.Query.CastError ->
      conn |> put_status(:not_found) |> json(%{status: "error", error: "resource not found"})
  end

  def create_upload(conn, _params) do
    conn
    |> put_status(:bad_request)
    |> json(%{
      status: "error",
      error: "workspaceId, resourceId, filename, and byteSize are required"
    })
  end

  @doc """
  Step 2 for Local storage (`PUT /api/files/uploads/:id?token=...`): allows at most one active
  PUT per asset, streams request body chunks to a staged temp file (64 KiB chunks, zero RAM
  buffering), cleans up temp files on disconnect/timeout via `try ... after`, enforces exact
  declared byte size, computes SHA-256 on the fly, and commits under a `FOR UPDATE` row lock.
  """
  def upload_local(conn, %{"id" => id, "token" => token}) when is_binary(token) do
    with {:ok, claims} <- Files.verify_upload_token(token),
         true <- claims.asset_id == id,
         %FileAsset{status: "pending", storage_backend: "local"} = asset <-
           Backend.Repo.get(FileAsset, id),
         :ok <- check_declared_content_length(conn, claims.byte_size) do
      case Registry.register(Backend.Files.UploadRegistry, id, :active) do
        {:ok, _} ->
          try do
            stream_local_upload(conn, asset, claims.byte_size)
          after
            Registry.unregister(Backend.Files.UploadRegistry, id)
          end

        {:error, {:already_registered, _pid}} ->
          conn
          |> put_status(:conflict)
          |> json(%{status: "error", error: "an upload is already in progress for this file"})
      end
    else
      {:error, :expired} ->
        conn
        |> put_status(:unauthorized)
        |> json(%{status: "error", error: "upload token expired"})

      {:error, :invalid} ->
        conn
        |> put_status(:unauthorized)
        |> json(%{status: "error", error: "invalid upload token"})

      {:error, :file_too_large} ->
        conn
        |> put_status(413)
        |> json(%{status: "error", error: "upload body exceeds declared size"})

      false ->
        conn |> put_status(:forbidden) |> json(%{status: "error", error: "upload token mismatch"})

      %FileAsset{status: "ready"} ->
        conn
        |> put_status(:conflict)
        |> json(%{status: "error", error: "upload already completed"})

      _ ->
        conn
        |> put_status(:not_found)
        |> json(%{status: "error", error: "pending upload not found"})
    end
  rescue
    Ecto.Query.CastError ->
      conn
      |> put_status(:not_found)
      |> json(%{status: "error", error: "pending upload not found"})
  end

  def upload_local(conn, _params) do
    conn |> put_status(:unauthorized) |> json(%{status: "error", error: "upload token required"})
  end

  @doc """
  Step 3 of direct upload (`POST /api/files/uploads/:id/complete`): verifies the staged object's
  exact byte size and magic bytes, promotes it to its immutable final key, and marks it `ready`.
  """
  def complete_upload(conn, %{"id" => id, "uploadToken" => token}) when is_binary(token) do
    user = conn.assigns.current_user

    case Files.complete_upload(user, id, token) do
      {:ok, asset} ->
        json(conn, %{file: Files.serialize(asset)})

      {:error, reason} ->
        kind =
          case Files.verify_complete_token(token) do
            {:ok, %{kind: k}} -> k
            _ -> nil
          end

        upload_error(conn, reason, kind)
    end
  rescue
    Ecto.Query.CastError ->
      conn |> put_status(:not_found) |> json(%{status: "error", error: "upload not found"})
  end

  def complete_upload(conn, _params) do
    conn
    |> put_status(:bad_request)
    |> json(%{status: "error", error: "uploadToken is required"})
  end

  @doc """
  Explicitly aborts a failed/cancelled pending upload (`DELETE /api/files/uploads/:id`),
  immediately releasing its reserved quota and removing staged bytes.
  """
  def abort_upload(conn, %{"id" => id} = params) do
    token = params["uploadToken"] || params["token"]
    user = conn.assigns.current_user

    if is_binary(token) and token != "" do
      case Files.abort_upload(user, id, token) do
        :ok ->
          send_resp(conn, :no_content, "")

        {:error, :already_completed} ->
          conn
          |> put_status(:conflict)
          |> json(%{status: "error", error: "upload already completed"})

        {:error, reason} ->
          upload_error(conn, reason, nil)
      end
    else
      conn
      |> put_status(:bad_request)
      |> json(%{status: "error", error: "uploadToken is required"})
    end
  rescue
    Ecto.Query.CastError ->
      conn |> put_status(:not_found) |> json(%{status: "error", error: "upload not found"})
  end

  @doc """
  Mints a time-bucketed direct download URL (`GET /api/files/:id/url`, valid 60-90 minutes)
  after checking access:
  * S3 backend -> presigned direct-to-S3 GET URL (zero bytes through Phoenix)
  * Local backend -> signed `/api/files/:id?token=...` URL (served via zero-copy `send_file`)
  """
  def url(conn, %{"id" => id} = params) do
    asset = Files.get_asset!(id)
    user = conn.assigns.current_user
    embed_block_id = params["embedBlockId"]
    force_download = params["download"] in ["1", "true"]

    cond do
      asset.status != "ready" ->
        conn |> put_status(:not_found) |> json(%{status: "error", error: "file not found"})

      can_read_asset?(user, asset, embed_block_id) ->
        case Files.download_url(asset, force_download: force_download) do
          {:ok, %{url: signed_url, expires_at: expires_at}} ->
            json(conn, %{
              file:
                asset
                |> Files.serialize()
                |> Map.merge(%{url: signed_url, expiresAt: expires_at})
            })

          {:error, _reason} ->
            conn
            |> put_status(:not_found)
            |> json(%{status: "error", error: "file data not found"})
        end

      true ->
        conn |> put_status(:forbidden) |> json(%{status: "error", error: "workspace read denied"})
    end
  rescue
    Ecto.NoResultsError ->
      conn |> put_status(:not_found) |> json(%{status: "error", error: "file not found"})

    Ecto.Query.CastError ->
      conn |> put_status(:not_found) |> json(%{status: "error", error: "file not found"})
  end

  def show(conn, %{"id" => id} = params) do
    case authenticate_download(conn, id, params) do
      {:error, :unauthenticated} ->
        conn
        |> put_status(:unauthorized)
        |> json(%{status: "error", error: "authentication required"})

      {:ok, auth} ->
        asset = Files.get_asset!(id)

        if asset.status != "ready" do
          conn |> put_status(:not_found) |> json(%{status: "error", error: "file not found"})
        else
          case authorize_authenticated_download(auth, asset, params) do
            {:ok, force_download} ->
              serve_asset(conn, asset, force_download)

            {:error, :forbidden} ->
              conn
              |> put_status(:forbidden)
              |> json(%{status: "error", error: "workspace read denied"})
          end
        end
    end
  rescue
    Ecto.NoResultsError ->
      conn |> put_status(:not_found) |> json(%{status: "error", error: "file not found"})

    Ecto.Query.CastError ->
      conn |> put_status(:not_found) |> json(%{status: "error", error: "file not found"})
  end

  def delete(conn, %{"id" => id}) do
    asset = Files.get_asset!(id)
    user = conn.assigns.current_user
    workspace = Workspaces.get_workspace!(asset.workspace_id)
    references = Files.referencing_blocks(asset)

    if asset.created_by == user.id or Authz.can?(user, :recover_content, workspace) or
         Enum.any?(references, &Authz.can?(user, :manage_resource, &1)) or
         Enum.any?(Files.referencing_table_blocks(asset), &Authz.can?(user, :manage_resource, &1)) do
      case Files.delete_unreferenced(asset) do
        :ok ->
          send_resp(conn, :no_content, "")

        {:error, :file_in_use} ->
          conn |> put_status(:conflict) |> json(%{status: "error", error: "file is in use"})

        {:error, :upload_in_progress} ->
          conn
          |> put_status(:conflict)
          |> json(%{status: "error", error: "file upload is still in progress"})

        {:error, _reason} ->
          conn
          |> put_status(:internal_server_error)
          |> json(%{status: "error", error: "file deletion failed"})
      end
    else
      conn |> put_status(:forbidden) |> json(%{status: "error", error: "workspace write denied"})
    end
  rescue
    Ecto.NoResultsError ->
      conn |> put_status(:not_found) |> json(%{status: "error", error: "file not found"})

    Ecto.Query.CastError ->
      conn |> put_status(:not_found) |> json(%{status: "error", error: "file not found"})
  end

  defp authenticate_download(conn, id, params) do
    case params["token"] do
      token when is_binary(token) and token != "" ->
        case Files.verify_download_token(token, id) do
          {:ok, claims} -> {:ok, {:token, claims}}
          {:error, _} -> {:error, :unauthenticated}
        end

      _ ->
        case conn.assigns[:current_user] do
          nil -> {:error, :unauthenticated}
          user -> {:ok, {:user, user}}
        end
    end
  end

  defp authorize_authenticated_download({:token, claims}, asset, params) do
    if claims.workspace_id == asset.workspace_id do
      requested_download = params["download"] in ["1", "true"]
      {:ok, claims.force_download or requested_download}
    else
      {:error, :forbidden}
    end
  end

  defp authorize_authenticated_download({:user, user}, asset, params) do
    if can_read_asset?(user, asset, params["embedBlockId"]) do
      {:ok, params["download"] in ["1", "true"]}
    else
      {:error, :forbidden}
    end
  end

  defp serve_asset(conn, asset, force_download) do
    etag = ~s("#{asset.checksum}")

    if not_modified?(conn, etag) do
      conn
      |> put_resp_header("etag", etag)
      |> put_resp_header("cache-control", "private, max-age=3600")
      |> send_resp(:not_modified, "")
    else
      case Files.download_source(asset, force_download: force_download) do
        {:presigned_url, signed_url, _expires_at} ->
          conn
          |> put_resp_header("cache-control", "private, no-store")
          |> put_resp_header("location", signed_url)
          |> send_resp(:found, "")

        {:local_path, path} ->
          send_local_file(conn, asset, path, etag, force_download)

        {:error, _reason} ->
          conn |> put_status(:not_found) |> json(%{status: "error", error: "file data not found"})
      end
    end
  end

  defp send_local_file(conn, asset, path, etag, force_download) do
    case File.stat(path) do
      {:ok, %File.Stat{size: size}} ->
        disposition =
          Mime.content_disposition(asset.content_type, asset.filename,
            force_download: force_download
          )

        # Chromium's built-in PDF viewer refuses to render inside a `sandbox` CSP directive;
        # keep `default-src 'none'` + `nosniff` for PDFs and full `sandbox` for every other type.
        csp =
          if not force_download and asset.content_type == "application/pdf" do
            "default-src 'none'; object-src 'self'"
          else
            "default-src 'none'; sandbox"
          end

        conn =
          conn
          |> put_resp_content_type(asset.content_type)
          |> put_resp_header("content-disposition", disposition)
          |> put_resp_header("etag", etag)
          |> put_resp_header("accept-ranges", "bytes")
          |> put_resp_header("cache-control", "private, max-age=3600")
          |> put_resp_header("x-content-type-options", "nosniff")
          |> put_resp_header("content-security-policy", csp)

        range_headers =
          if if_range_matches?(conn, etag), do: get_req_header(conn, "range"), else: []

        case parse_range_header(range_headers, size) do
          :none ->
            send_file(conn, 200, path)

          {:ok, start_byte, end_byte} ->
            length = end_byte - start_byte + 1

            conn
            |> put_resp_header("content-range", "bytes #{start_byte}-#{end_byte}/#{size}")
            |> send_file(206, path, start_byte, length)

          :unsatisfiable ->
            conn
            |> put_resp_header("content-range", "bytes */#{size}")
            |> send_resp(416, "")
        end

      {:error, _} ->
        conn |> put_status(:not_found) |> json(%{status: "error", error: "file data not found"})
    end
  end

  defp stream_local_upload(conn, asset, expected_byte_size) do
    staged = Files.staged_key(asset.storage_key)

    case Storage.Local.open_staged_write(staged) do
      {:ok, tmp_path, fd} ->
        committed = false

        try do
          case write_body_chunks(conn, fd, 0, expected_byte_size, :crypto.hash_init(:sha256)) do
            {:ok, conn, ^expected_byte_size, sha_ctx} ->
              :ok = File.close(fd)
              sha_hex = sha_ctx |> :crypto.hash_final() |> Base.encode16(case: :lower)

              case Files.commit_local_staged_upload(asset.id, tmp_path, sha_hex) do
                :ok ->
                  committed = true
                  {committed, send_resp(conn, :no_content, "")}

                {:error, :already_completed} ->
                  {committed,
                   conn
                   |> put_status(:conflict)
                   |> json(%{status: "error", error: "upload already completed"})}

                {:error, :not_found} ->
                  {committed,
                   conn
                   |> put_status(:not_found)
                   |> json(%{status: "error", error: "pending upload not found"})}

                {:error, _reason} ->
                  {committed,
                   conn
                   |> put_status(:internal_server_error)
                   |> json(%{status: "error", error: "failed to store uploaded file"})}
              end

            {:ok, conn, _wrong_size, _sha_ctx} ->
              {committed,
               conn
               |> put_status(:bad_request)
               |> json(%{
                 status: "error",
                 error: "uploaded body size does not match declared byteSize"
               })}

            {:error, :too_large, conn} ->
              {committed,
               conn
               |> put_status(413)
               |> json(%{status: "error", error: "upload body exceeds declared size"})}

            {:error, _reason, conn} ->
              {committed,
               conn
               |> put_status(:internal_server_error)
               |> json(%{status: "error", error: "failed to read upload stream"})}
          end
          |> elem(1)
        after
          _ = File.close(fd)
          # If commit_local_staged_upload succeeded, `tmp_path` was already renamed away;
          # `File.rm` returns `{:error, :enoent}` harmlessly and guarantees cleanup on any raise/disconnect.
          _ = File.rm(tmp_path)
        end

      {:error, _reason} ->
        conn
        |> put_status(:internal_server_error)
        |> json(%{status: "error", error: "failed to prepare upload storage"})
    end
  end

  defp write_body_chunks(conn, fd, total, limit, sha_ctx) do
    case Plug.Conn.read_body(conn, length: @stream_chunk_bytes, read_length: @stream_chunk_bytes) do
      {:ok, chunk, conn} ->
        next_total = total + byte_size(chunk)

        if next_total > limit do
          {:error, :too_large, conn}
        else
          case :file.write(fd, chunk) do
            :ok -> {:ok, conn, next_total, :crypto.hash_update(sha_ctx, chunk)}
            {:error, reason} -> {:error, reason, conn}
          end
        end

      {:more, chunk, conn} ->
        next_total = total + byte_size(chunk)

        if next_total > limit do
          {:error, :too_large, conn}
        else
          case :file.write(fd, chunk) do
            :ok ->
              write_body_chunks(conn, fd, next_total, limit, :crypto.hash_update(sha_ctx, chunk))

            {:error, reason} ->
              {:error, reason, conn}
          end
        end

      {:error, reason} ->
        {:error, reason, conn}
    end
  end

  defp check_declared_content_length(conn, expected_byte_size) do
    case get_req_header(conn, "content-length") do
      [raw] ->
        case Integer.parse(String.trim(raw)) do
          {n, ""} when n > expected_byte_size -> {:error, :file_too_large}
          _ -> :ok
        end

      _ ->
        :ok
    end
  end

  defp not_modified?(conn, etag) do
    case get_req_header(conn, "if-none-match") do
      [] ->
        false

      values ->
        values
        |> Enum.flat_map(&String.split(&1, ","))
        |> Enum.map(&String.trim/1)
        |> Enum.any?(fn candidate ->
          candidate == "*" or candidate == etag or candidate == "W/" <> etag
        end)
    end
  end

  defp if_range_matches?(conn, etag) do
    case get_req_header(conn, "if-range") do
      [] -> true
      [value | _] -> String.trim(value) == etag
    end
  end

  @doc false
  def parse_range_header([], _size), do: :none
  def parse_range_header(_headers, 0), do: :unsatisfiable

  def parse_range_header([raw | _], size) when is_binary(raw) do
    case String.trim(raw) do
      "bytes=" <> spec ->
        # Multiple ranges fall back to sending the full representation (RFC 9110 §14.1.2).
        if String.contains?(spec, ",") do
          :none
        else
          parse_single_range(String.trim(spec), size)
        end

      _ ->
        :none
    end
  end

  defp parse_single_range("-" <> suffix_str, size) do
    case Integer.parse(suffix_str) do
      {suffix, ""} when suffix > 0 ->
        start_byte = max(size - suffix, 0)
        {:ok, start_byte, size - 1}

      {0, ""} ->
        :unsatisfiable

      _ ->
        :none
    end
  end

  defp parse_single_range(spec, size) do
    case String.split(spec, "-", parts: 2) do
      [start_str, ""] ->
        case Integer.parse(start_str) do
          {start_byte, ""} when start_byte >= 0 and start_byte < size ->
            {:ok, start_byte, size - 1}

          {start_byte, ""} when start_byte >= size ->
            :unsatisfiable

          _ ->
            :none
        end

      [start_str, end_str] ->
        case {Integer.parse(start_str), Integer.parse(end_str)} do
          {{start_byte, ""}, {end_byte, ""}} when start_byte >= 0 and end_byte >= start_byte ->
            if start_byte < size do
              {:ok, start_byte, min(end_byte, size - 1)}
            else
              :unsatisfiable
            end

          # Syntactically invalid range (e.g. `bytes=5-3` or non-numeric) is ignored per RFC 9110.
          _ ->
            :none
        end

      _ ->
        :none
    end
  end

  defp can_read_asset?(user, asset, embed_block_id) do
    Authz.with_cache(fn ->
      references = Files.referencing_blocks(asset)

      # A custom emoji is seen by everyone in its workspace; an asset created by an app
      # service user is seen by anyone who can open that app (directly or via embed); an asset
      # referenced in a table's `:file` column is seen by anyone who can view that table.
      asset.created_by == user.id or
        (asset.workspace_id == user.workspace_id and Emojis.file_in_use?(asset.id)) or
        app_asset_readable?(user, asset, embed_block_id) or
        Enum.any?(references, &Authz.can?(user, :view, &1)) or
        Enum.any?(Files.referencing_table_blocks(asset), &Authz.can?(user, :view, &1))
    end)
  end

  defp app_asset_readable?(user, asset, embed_block_id) do
    if asset.workspace_id == user.workspace_id and is_binary(asset.created_by) do
      case Apps.get_app_by_service_user_id(asset.created_by) do
        %{workspace_id: ws_id, block_id: app_block_id} when ws_id == user.workspace_id ->
          match?({:ok, _}, Apps.open(user, app_block_id, embed_block_id: embed_block_id))

        _ ->
          false
      end
    else
      false
    end
  end

  defp upload_error(conn, :file_too_large, _kind) do
    conn
    |> put_status(413)
    |> json(%{status: "error", error: "file exceeds the upload limit"})
  end

  defp upload_error(conn, :workspace_quota_exceeded, _kind) do
    conn
    |> put_status(413)
    |> json(%{status: "error", error: "workspace file storage quota exceeded"})
  end

  defp upload_error(conn, :app_quota_exceeded, _kind) do
    conn
    |> put_status(413)
    |> json(%{status: "error", error: "app file storage quota exceeded"})
  end

  defp upload_error(conn, :personal_space_quota_exceeded, _kind) do
    conn
    |> put_status(413)
    |> json(%{
      status: "error",
      code: "personal_space_quota_exceeded",
      error: "personal space file storage quota exceeded"
    })
  end

  defp upload_error(conn, :workspace_read_only, _kind) do
    conn
    |> put_status(:locked)
    |> json(%{
      status: "error",
      code: "workspace_read_only",
      error: "workspace is currently read-only"
    })
  end

  defp upload_error(conn, :workspace_suspended, _kind) do
    conn
    |> put_status(:forbidden)
    |> json(%{
      status: "error",
      code: "workspace_suspended",
      error: "workspace is currently suspended"
    })
  end

  defp upload_error(conn, :unsupported_media_type, kind) do
    message =
      if kind == "any" do
        "unsupported file media type"
      else
        "only PNG, JPEG, GIF, and WebP images are supported"
      end

    conn
    |> put_status(:unsupported_media_type)
    |> json(%{status: "error", error: message})
  end

  defp upload_error(conn, :empty_file, _kind) do
    conn |> put_status(:bad_request) |> json(%{status: "error", error: "file is empty"})
  end

  defp upload_error(conn, :invalid_byte_size, _kind) do
    conn
    |> put_status(:bad_request)
    |> json(%{status: "error", error: "byteSize must be a positive integer"})
  end

  defp upload_error(conn, :size_mismatch, _kind) do
    conn
    |> put_status(:bad_request)
    |> json(%{status: "error", error: "uploaded file size does not match declared byteSize"})
  end

  defp upload_error(conn, :upload_not_found, _kind) do
    conn
    |> put_status(:bad_request)
    |> json(%{status: "error", error: "uploaded file data was not found in storage"})
  end

  defp upload_error(conn, :expired_upload_token, _kind) do
    conn |> put_status(:unauthorized) |> json(%{status: "error", error: "upload token expired"})
  end

  defp upload_error(conn, :invalid_upload_token, _kind) do
    conn |> put_status(:unauthorized) |> json(%{status: "error", error: "invalid upload token"})
  end

  defp upload_error(conn, :forbidden, _kind) do
    conn |> put_status(:forbidden) |> json(%{status: "error", error: "upload forbidden"})
  end

  defp upload_error(conn, :not_found, _kind) do
    conn |> put_status(:not_found) |> json(%{status: "error", error: "upload not found"})
  end

  defp upload_error(conn, %Ecto.Changeset{} = changeset, _kind) do
    conn
    |> put_status(:unprocessable_entity)
    |> json(%{status: "error", error: inspect(changeset.errors)})
  end

  defp upload_error(conn, _reason, _kind) do
    conn
    |> put_status(:internal_server_error)
    |> json(%{status: "error", error: "file upload failed"})
  end
end
