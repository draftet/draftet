defmodule BackendWeb.AppController do
  @moduledoc """
  Convex-style App Dashboard, CLI deploy API, and Tier 4 external client function endpoints.
  """
  use BackendWeb, :controller

  alias Backend.Accounts.WorkspaceUser
  alias Backend.Apps.OAuth
  alias Backend.{Apps, Authz, Files, Functions, Repo}

  ## Authenticated Workspace User Dashboard endpoints (`/api/apps/...`)

  def show(conn, %{"app_id" => app_id}) do
    user = conn.assigns.current_user
    {block, app_user} = Apps.get_app_with_user!(user.workspace_id, app_id)
    unless Authz.can?(user, :view, block), do: raise(BackendWeb.ForbiddenError)

    can_edit = Authz.can?(user, :edit_content, block)
    can_manage = Authz.can?(user, :manage_resource, block)
    can_edit_app = Apps.can_edit_app?(user, block)
    can_manage_app = Apps.can_manage_app?(user, block)
    groups = Backend.Permissions.list_user_groups(user)

    schema =
      if can_edit_app do
        Apps.schema_snapshot(block, app_user)
      else
        Apps.schema_snapshot(block, app_user, actor: user, filter_bound_by_actor: true)
      end

    app_record = Apps.get_app_record!(user.workspace_id, block.id)

    settings =
      if can_manage_app do
        Apps.serialize_settings(app_record)
      else
        %{
          networkMode: app_record.network_mode || "off",
          allowedOrigins: [],
          allowExternalImages: app_record.allow_external_images == true,
          deploymentRetentionCount: app_record.deployment_retention_count
        }
      end

    ui =
      case Apps.fetch_ui_entries(block) do
        {:ok, entries_map} -> entries_map
        {:error, reason} -> raise "App UI bundle unavailable: #{inspect(reason)}"
      end

    json(conn, %{
      id: block.id,
      name: block.text || "",
      ui: ui,
      entries: ui |> Map.keys() |> Enum.sort(),
      canEdit: can_edit,
      canManage: can_manage,
      canEditApp: can_edit_app,
      canManageApp: can_manage_app,
      groups: groups,
      settings: settings,
      schema: schema,
      sharedTables:
        if(can_edit_app, do: Apps.list_shared_unbound_tables(user, block, app_user), else: []),
      deployments: if(can_edit_app, do: Apps.list_deployments(block.id), else: []),
      keys: if(can_manage_app, do: Apps.list_keys(block.id), else: []),
      oauthClients: if(can_manage_app, do: OAuth.list_clients(block.id), else: []),
      oauthGrants: if(can_manage_app, do: OAuth.list_grants(block.id), else: [])
    })
  rescue
    error -> render_error(conn, error)
  end

  def update_settings(conn, %{"app_id" => app_id} = params) do
    user = conn.assigns.current_user
    {block, _app_user} = Apps.get_app_with_user!(user.workspace_id, app_id)
    updated = Apps.update_settings!(user, block, params)
    json(conn, %{settings: Apps.serialize_settings(updated)})
  rescue
    error -> render_error(conn, error)
  end

  def upload_file(conn, %{"app_id" => app_id, "file" => %Plug.Upload{} = upload} = params) do
    user = conn.assigns.current_user
    embed_block_id = params["embedBlockId"]
    upload_token = params["uploadToken"]

    case Apps.open(user, app_id, embed_block_id: embed_block_id) do
      {:ok, %{block: block, user: app_user}} ->
        with {:ok, grant} <- authorize_app_upload(user, block, upload_token),
             :ok <- Backend.Apps.Uploads.check_rate_limit(user.workspace_id, user.id) do
          effective_kind = resolve_app_upload_kind(grant, params["kind"])

          result =
            if effective_kind == :any do
              Files.create_file_asset(%{id: user.workspace_id}, app_user, upload,
                space_id: block.space_id
              )
            else
              Files.create_image_asset(%{id: user.workspace_id}, app_user, upload,
                space_id: block.space_id
              )
            end

          case result do
            {:ok, asset} -> conn |> put_status(:created) |> json(%{file: Files.serialize(asset)})
            {:error, reason} -> app_upload_error(conn, reason)
          end
        else
          error -> app_upload_auth_error(conn, error)
        end

      :forbidden ->
        render_error(conn, %BackendWeb.ForbiddenError{})

      {:error, _} ->
        render_error(conn, %Ecto.NoResultsError{message: "app not found"})
    end
  rescue
    error -> render_error(conn, error)
  end

  def upload_file(conn, _params) do
    conn |> put_status(:bad_request) |> json(%{status: "error", error: "file is required"})
  end

  def create_file_upload(conn, %{"app_id" => app_id} = params) do
    user = conn.assigns.current_user
    embed_block_id = params["embedBlockId"]
    app_upload_token = params["uploadToken"]

    case Apps.open(user, app_id, embed_block_id: embed_block_id) do
      {:ok, %{block: block, user: app_user}} ->
        with {:ok, grant} <- authorize_app_upload(user, block, app_upload_token),
             :ok <- Backend.Apps.Uploads.check_rate_limit(user.workspace_id, user.id) do
          effective_kind = resolve_app_upload_kind(grant, params["kind"])

          case Files.initiate_upload(%{id: user.workspace_id}, app_user, params,
                 space_id: block.space_id,
                 uploader_id: user.id,
                 forced_kind: effective_kind,
                 max_bytes: grant.max_bytes
               ) do
            {:ok, asset, upload} ->
              conn
              |> put_status(:created)
              |> json(%{file: Files.serialize(asset), upload: upload})

            {:error, reason} ->
              app_upload_error(conn, reason)
          end
        else
          error -> app_upload_auth_error(conn, error)
        end

      :forbidden ->
        render_error(conn, %BackendWeb.ForbiddenError{})

      {:error, _} ->
        render_error(conn, %Ecto.NoResultsError{message: "app not found"})
    end
  rescue
    error -> render_error(conn, error)
  end

  def complete_file_upload(conn, %{"id" => id, "uploadToken" => token}) when is_binary(token) do
    user = conn.assigns.current_user

    case Files.complete_upload(user, id, token) do
      {:ok, asset} -> json(conn, %{file: Files.serialize(asset)})
      {:error, reason} -> app_upload_error(conn, reason)
    end
  rescue
    Ecto.Query.CastError ->
      conn |> put_status(:not_found) |> json(%{status: "error", error: "upload not found"})
  end

  def complete_file_upload(conn, _params) do
    conn |> put_status(:bad_request) |> json(%{status: "error", error: "uploadToken is required"})
  end

  def abort_file_upload(conn, %{"id" => id} = params) do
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
          app_upload_error(conn, reason)
      end
    else
      conn |> put_status(:bad_request) |> json(%{status: "error", error: "uploadToken is required"})
    end
  rescue
    Ecto.Query.CastError ->
      conn |> put_status(:not_found) |> json(%{status: "error", error: "upload not found"})
  end

  defp app_upload_auth_error(conn, {:error, :rate_limited, retry_after}) do
    conn
    |> put_resp_header("retry-after", Integer.to_string(retry_after))
    |> put_status(:too_many_requests)
    |> json(%{
      status: "error",
      code: "rate_limited",
      error: "too many file uploads; try again shortly"
    })
  end

  defp app_upload_auth_error(conn, {:error, :rate_limited}) do
    conn
    |> put_status(:too_many_requests)
    |> json(%{status: "error", error: "too many file uploads; try again shortly"})
  end

  defp app_upload_auth_error(conn, {:error, message}) when is_binary(message) do
    conn |> put_status(:forbidden) |> json(%{status: "error", error: message})
  end

  defp app_upload_error(conn, :file_too_large) do
    conn
    |> put_status(413)
    |> json(%{status: "error", error: "file exceeds the upload limit"})
  end

  defp app_upload_error(conn, :workspace_quota_exceeded) do
    conn
    |> put_status(413)
    |> json(%{status: "error", error: "workspace file storage quota exceeded"})
  end

  defp app_upload_error(conn, :app_quota_exceeded) do
    conn
    |> put_status(413)
    |> json(%{status: "error", error: "app file storage quota exceeded"})
  end

  defp app_upload_error(conn, :personal_space_quota_exceeded) do
    conn
    |> put_status(413)
    |> json(%{
      status: "error",
      code: "personal_space_quota_exceeded",
      error: "personal space file storage quota exceeded"
    })
  end

  defp app_upload_error(conn, :workspace_read_only) do
    conn
    |> put_status(:locked)
    |> json(%{
      status: "error",
      code: "workspace_read_only",
      error: "workspace is currently read-only"
    })
  end

  defp app_upload_error(conn, :workspace_suspended) do
    conn
    |> put_status(:forbidden)
    |> json(%{
      status: "error",
      code: "workspace_suspended",
      error: "workspace is currently suspended"
    })
  end

  defp app_upload_error(conn, :unsupported_media_type) do
    conn
    |> put_status(:unsupported_media_type)
    |> json(%{
      status: "error",
      error: "only PNG, JPEG, GIF, and WebP images are supported"
    })
  end

  defp app_upload_error(conn, :empty_file) do
    conn |> put_status(:bad_request) |> json(%{status: "error", error: "file is empty"})
  end

  defp app_upload_error(conn, :invalid_byte_size) do
    conn
    |> put_status(:bad_request)
    |> json(%{status: "error", error: "byteSize must be a positive integer"})
  end

  defp app_upload_error(conn, :size_mismatch) do
    conn
    |> put_status(:bad_request)
    |> json(%{status: "error", error: "uploaded file size does not match declared byteSize"})
  end

  defp app_upload_error(conn, :upload_not_found) do
    conn
    |> put_status(:bad_request)
    |> json(%{status: "error", error: "uploaded file data was not found in storage"})
  end

  defp app_upload_error(conn, :expired_upload_token) do
    conn |> put_status(:unauthorized) |> json(%{status: "error", error: "upload token expired"})
  end

  defp app_upload_error(conn, :invalid_upload_token) do
    conn |> put_status(:unauthorized) |> json(%{status: "error", error: "invalid upload token"})
  end

  defp app_upload_error(conn, :forbidden) do
    conn |> put_status(:forbidden) |> json(%{status: "error", error: "upload forbidden"})
  end

  defp app_upload_error(conn, :not_found) do
    conn |> put_status(:not_found) |> json(%{status: "error", error: "upload not found"})
  end

  defp app_upload_error(conn, reason) do
    conn
    |> put_status(:unprocessable_entity)
    |> json(%{status: "error", error: inspect(reason)})
  end

  defp authorize_app_upload(user, block, token) when is_binary(token) and token != "" do
    case Backend.Apps.Uploads.consume_token_with_claims(token, block.id, user.workspace_id, user.id) do
      {:ok, grant} -> {:ok, grant}
      {:error, :expired_token} -> {:error, "upload token expired"}
      {:error, :already_used} -> {:error, "upload token has already been used"}
      {:error, :invalid_token} -> {:error, "invalid upload token"}
    end
  end

  defp authorize_app_upload(user, block, _no_token) do
    if Apps.can_edit_app?(user, block) do
      {:ok, %{kind: :any, max_bytes: nil}}
    else
      {:error, "an upload token from ctx.files.generateUploadUrl() is required to upload files"}
    end
  end

  defp resolve_app_upload_kind(%{kind: :image}, _requested), do: :image
  defp resolve_app_upload_kind(%{kind: :any}, "image"), do: :image
  defp resolve_app_upload_kind(%{kind: :any}, :image), do: :image
  defp resolve_app_upload_kind(%{kind: :any}, _requested), do: :any

  def bindable_tables(conn, %{"app_id" => app_id}) do
    user = conn.assigns.current_user
    {block, app_user} = Apps.get_app_with_user!(user.workspace_id, app_id)
    unless Apps.can_edit_app?(user, block), do: raise(BackendWeb.ForbiddenError)

    json(conn, %{tables: Apps.list_bindable_tables(user, user.workspace_id, app_user)})
  rescue
    error -> render_error(conn, error)
  end

  def add_table(conn, %{"app_id" => app_id} = params) do
    user = conn.assigns.current_user
    {block, app_user} = Apps.get_app_with_user!(user.workspace_id, app_id)
    unless Apps.can_edit_app?(user, block), do: raise(BackendWeb.ForbiddenError)

    alias_name = Map.get(params, "alias", "") |> to_string() |> String.trim()
    if alias_name == "", do: raise(ArgumentError, "alias is required")

    updated =
      cond do
        params["owned"] == true ->
          Apps.create_owned_table!(user, block, alias_name,
            name: Map.get(params, "name", alias_name),
            pages_enabled: Map.get(params, "pagesEnabled", true),
            fields: Map.get(params, "fields", []),
            indexes: Map.get(params, "indexes", %{})
          )

          Repo.get!(Backend.Blocks.Block, block.id)

        is_binary(params["tableId"]) and params["tableId"] != "" ->
          Apps.bind_table!(user, block, alias_name, params["tableId"])

        true ->
          raise ArgumentError, "provide owned: true or tableId"
      end

    json(conn, %{schema: Apps.schema_snapshot(updated, app_user)})
  rescue
    error -> render_error(conn, error)
  end

  def remove_table(conn, %{"app_id" => app_id, "alias" => alias_name}) do
    user = conn.assigns.current_user
    {block, app_user} = Apps.get_app_with_user!(user.workspace_id, app_id)
    unless Apps.can_edit_app?(user, block), do: raise(BackendWeb.ForbiddenError)

    updated = Apps.unbind_table!(user, block, alias_name)
    json(conn, %{schema: Apps.schema_snapshot(updated, app_user)})
  rescue
    error -> render_error(conn, error)
  end

  def grant_table_access(conn, %{"app_id" => app_id, "table_id" => table_id} = params) do
    user = conn.assigns.current_user
    {block, app_user} = Apps.get_app_with_user!(user.workspace_id, app_id)
    unless Apps.can_edit_app?(user, block), do: raise(BackendWeb.ForbiddenError)

    access =
      case Map.get(params, "access") do
        "read" -> "read"
        _ -> "write"
      end

    case Apps.grant_table_access!(user, block, table_id, access: access) do
      :ok ->
        json(conn, %{schema: Apps.schema_snapshot(block, app_user)})

      {:error, :forbidden} ->
        render_error(conn, %BackendWeb.ForbiddenError{})

      {:error, reason} ->
        render_error(conn, ArgumentError.exception(inspect(reason)))
    end
  rescue
    error -> render_error(conn, error)
  end

  def rollback(conn, %{"app_id" => app_id, "deployment_id" => deployment_id}) do
    user = conn.assigns.current_user
    {block, _app_user} = Apps.get_app_with_user!(user.workspace_id, app_id)
    {:ok, deployment, schema} = Apps.rollback!(user, block, deployment_id)

    json(conn, %{
      deployment: serialize_deployment_response(deployment),
      schema: schema
    })
  rescue
    error -> render_error(conn, error)
  end

  def delete_deployment(conn, %{"app_id" => app_id, "deployment_id" => deployment_id}) do
    user = conn.assigns.current_user
    {block, _app_user} = Apps.get_app_with_user!(user.workspace_id, app_id)
    :ok = Apps.delete_deployment!(user, block, deployment_id)
    send_resp(conn, :no_content, "")
  rescue
    error -> render_error(conn, error)
  end

  @doc "Dashboard interactive Function Runner: executes a query or mutation as the current user."
  def run_function(conn, %{"app_id" => app_id, "name" => name} = params) do
    user = conn.assigns.current_user
    {block, _app_user} = Apps.get_app_with_user!(user.workspace_id, app_id)
    kind = Map.get(params, "kind", "query")
    args = Map.get(params, "args") || %{}
    scope = if Apps.can_edit_app?(user, block), do: :server, else: :app_ui
    started = System.monotonic_time(:millisecond)

    result =
      case kind do
        "mutation" ->
          Functions.mutate(user, app_id, name, args, params["requestId"],
            visibility_scope: scope
          )

        "action" ->
          Functions.action(user, app_id, name, args, visibility_scope: scope)

        _query ->
          case Functions.query(user, app_id, name, args, visibility_scope: scope) do
            {:ok, value, _read} -> {:ok, value}
            other -> other
          end
      end

    duration_ms = System.monotonic_time(:millisecond) - started

    case result do
      {:ok, value} ->
        json(conn, %{status: "ok", result: value, durationMs: duration_ms})

      :forbidden ->
        render_error(conn, %BackendWeb.ForbiddenError{})

      {:error, message} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{status: "error", error: message, durationMs: duration_ms})
    end
  rescue
    error -> render_error(conn, error)
  end

  def create_key(conn, %{"app_id" => app_id} = params) do
    user = conn.assigns.current_user
    {block, _app_user} = Apps.get_app_with_user!(user.workspace_id, app_id)
    {key, raw_token} = Apps.create_key!(user, block, params)
    json(conn, %{key: Apps.serialize_key(key), token: raw_token})
  rescue
    error -> render_error(conn, error)
  end

  def revoke_key(conn, %{"app_id" => app_id, "key_id" => key_id}) do
    user = conn.assigns.current_user
    {block, _app_user} = Apps.get_app_with_user!(user.workspace_id, app_id)
    :ok = Apps.revoke_key!(user, block, key_id)
    send_resp(conn, :no_content, "")
  rescue
    error -> render_error(conn, error)
  end

  def create_oauth_client(conn, %{"app_id" => app_id} = params) do
    user = conn.assigns.current_user
    {block, _app_user} = Apps.get_app_with_user!(user.workspace_id, app_id)
    client = OAuth.create_client!(user, block, params)
    json(conn, %{client: OAuth.serialize_client(client)})
  rescue
    error -> render_error(conn, error)
  end

  def update_oauth_client(conn, %{"app_id" => app_id, "client_id" => client_id} = params) do
    user = conn.assigns.current_user
    {block, _app_user} = Apps.get_app_with_user!(user.workspace_id, app_id)
    client = OAuth.update_client!(user, block, client_id, params)
    json(conn, %{client: OAuth.serialize_client(client)})
  rescue
    error -> render_error(conn, error)
  end

  def delete_oauth_client(conn, %{"app_id" => app_id, "client_id" => client_id}) do
    user = conn.assigns.current_user
    {block, _app_user} = Apps.get_app_with_user!(user.workspace_id, app_id)
    :ok = OAuth.delete_client!(user, block, client_id)
    send_resp(conn, :no_content, "")
  rescue
    error -> render_error(conn, error)
  end

  def revoke_oauth_grant(conn, %{"app_id" => app_id, "grant_id" => grant_id}) do
    user = conn.assigns.current_user
    {block, _app_user} = Apps.get_app_with_user!(user.workspace_id, app_id)
    :ok = OAuth.revoke_grant!(user, block, grant_id)
    send_resp(conn, :no_content, "")
  rescue
    error -> render_error(conn, error)
  end

  ## CLI Deploy API (`/api/app/v1/:app_id/...`, authenticated via `deploy` key)

  def cli_schema(conn, %{"app_id" => app_id} = params) do
    {actor, block, app_user} = deploy_context!(conn, app_id)
    unless Apps.can_edit_app?(actor, block), do: raise(BackendWeb.ForbiddenError)

    extra_table_ids =
      case Map.get(params, "tableIds") do
        raw when is_binary(raw) and raw != "" ->
          raw
          |> String.split(",", trim: true)
          |> Enum.map(&String.trim/1)
          |> Enum.filter(&match?({:ok, _}, Ecto.UUID.cast(&1)))

        list when is_list(list) ->
          Enum.filter(list, &(is_binary(&1) and match?({:ok, _}, Ecto.UUID.cast(&1))))

        _ ->
          []
      end

    json(
      conn,
      Apps.schema_snapshot(block, app_user,
        extra_table_ids: extra_table_ids,
        actor: actor,
        require_app_access: true
      )
    )
  rescue
    error -> render_error(conn, error)
  end

  def cli_deploy(conn, %{"app_id" => app_id} = params) do
    {actor, block, _app_user} = deploy_context!(conn, app_id)
    {:ok, deployment, schema} = Apps.deploy!(actor, block, Map.put(params, "source", "cli"))
    status_code = if deployment.status == "pending", do: :accepted, else: :ok

    conn
    |> put_status(status_code)
    |> json(%{
      deployment: serialize_deployment_response(deployment),
      schema: schema
    })
  rescue
    error -> render_error(conn, error)
  end

  def cli_deployments(conn, %{"app_id" => app_id}) do
    {actor, block, _app_user} = deploy_context!(conn, app_id)
    unless Apps.can_edit_app?(actor, block), do: raise(BackendWeb.ForbiddenError)
    json(conn, %{deployments: Apps.list_deployments(block.id)})
  rescue
    error -> render_error(conn, error)
  end

  def cli_deployment(conn, %{"app_id" => app_id, "deployment_id" => deployment_id}) do
    {actor, block, _app_user} = deploy_context!(conn, app_id)
    unless Apps.can_edit_app?(actor, block), do: raise(BackendWeb.ForbiddenError)

    case Apps.get_deployment(block.id, deployment_id) do
      nil -> render_error(conn, %Ecto.NoResultsError{message: "deployment not found"})
      deployment -> json(conn, %{deployment: serialize_deployment_response(deployment)})
    end
  rescue
    error -> render_error(conn, error)
  end

  ## External App API (`/api/app/v1/:app_id/query` & `/mutation`: Server Key or App OAuth token)

  def client_query(conn, %{"app_id" => app_id, "name" => name} = params) do
    with :ok <- check_client_rate_limit(conn) do
      args = normalize_client_args!(Map.get(params, "args"))

      result =
        case conn.assigns.app_caller do
          {:server, key} ->
            Functions.query_with_key(key, app_id, name, args)

          {:oauth, _grant, user} ->
            Functions.query_with_oauth(user, app_id, name, args)

          {:cli, _token, user} ->
            Functions.query(user, app_id, name, args,
              visibility_scope: cli_visibility_scope(user, app_id)
            )
        end

      case result do
        {:ok, value, _read} ->
          json(conn, %{status: "ok", result: value})

        :forbidden ->
          render_error(conn, %BackendWeb.ForbiddenError{})

        {:error, message} ->
          conn |> put_status(:unprocessable_entity) |> json(%{status: "error", error: message})
      end
    end
  rescue
    error -> render_error(conn, error)
  end

  def client_mutation(conn, %{"app_id" => app_id, "name" => name} = params) do
    with :ok <- check_client_rate_limit(conn) do
      args = normalize_client_args!(Map.get(params, "args"))

      result =
        case conn.assigns.app_caller do
          {:server, key} ->
            Functions.mutate_with_key(key, app_id, name, args, params["requestId"])

          {:oauth, _grant, user} ->
            Functions.mutate_with_oauth(user, app_id, name, args, params["requestId"])

          {:cli, _token, user} ->
            Functions.mutate(user, app_id, name, args, params["requestId"],
              visibility_scope: cli_visibility_scope(user, app_id)
            )
        end

      case result do
        {:ok, value} ->
          json(conn, %{status: "ok", result: value})

        :forbidden ->
          render_error(conn, %BackendWeb.ForbiddenError{})

        {:error, message} ->
          conn |> put_status(:unprocessable_entity) |> json(%{status: "error", error: message})
      end
    end
  rescue
    error -> render_error(conn, error)
  end

  def client_action(conn, %{"app_id" => app_id, "name" => name} = params) do
    with :ok <- check_client_rate_limit(conn) do
      args = normalize_client_args!(Map.get(params, "args"))

      result =
        case conn.assigns.app_caller do
          {:server, key} ->
            Functions.action_with_key(key, app_id, name, args)

          {:oauth, _grant, user} ->
            Functions.action_with_oauth(user, app_id, name, args)

          {:cli, _token, user} ->
            Functions.action(user, app_id, name, args,
              visibility_scope: cli_visibility_scope(user, app_id)
            )
        end

      case result do
        {:ok, value} ->
          json(conn, %{status: "ok", result: value})

        :forbidden ->
          render_error(conn, %BackendWeb.ForbiddenError{})

        {:error, message} ->
          conn |> put_status(:unprocessable_entity) |> json(%{status: "error", error: message})
      end
    end
  rescue
    error -> render_error(conn, error)
  end

  defp check_client_rate_limit(conn) do
    {workspace_id, caller_id} =
      case conn.assigns.app_caller do
        {:server, key} -> {key.workspace_id, "key:#{key.id}"}
        {:oauth, grant, user} -> {user.workspace_id, "oauth:#{grant.id}:#{user.id}"}
        {:cli, token, user} -> {user.workspace_id, "cli:#{token.id}:#{user.id}"}
      end

    case Backend.RateLimit.check(workspace_id, :app_api, caller_id) do
      :ok ->
        :ok

      {:error, :rate_limited, retry_after} ->
        conn
        |> put_resp_header("retry-after", Integer.to_string(retry_after))
        |> put_status(:too_many_requests)
        |> json(%{
          status: "error",
          code: "rate_limited",
          error: "rate limit exceeded; retry after #{retry_after}s"
        })
    end
  end

  defp normalize_client_args!(nil), do: %{}
  defp normalize_client_args!(args) when is_map(args), do: args
  defp normalize_client_args!(_), do: raise(ArgumentError, "args must be a JSON object")

  defp cli_visibility_scope(user, app_id) do
    case Repo.get_by(Backend.Blocks.Block,
           id: app_id,
           workspace_id: user.workspace_id,
           type: :app,
           alive: true
         ) do
      %Backend.Blocks.Block{} = block ->
        if Apps.can_edit_app?(user, block), do: :server, else: :app_ui

      nil ->
        :app_ui
    end
  end

  defp deploy_context!(conn, app_id) do
    case conn.assigns do
      %{cli_user: %WorkspaceUser{} = actor} ->
        {block, app_user} = Apps.get_app_with_user!(actor.workspace_id, app_id)
        unless Apps.can_edit_app?(actor, block), do: raise(BackendWeb.ForbiddenError)
        {actor, block, app_user}

      %{app_key: key} ->
        unless key.app_block_id == app_id, do: raise(BackendWeb.ForbiddenError)

        actor =
          if key.created_by do
            Repo.get_by(WorkspaceUser,
              id: key.created_by,
              workspace_id: key.workspace_id,
              status: "active"
            )
          end

        unless actor, do: raise(BackendWeb.ForbiddenError)
        {block, app_user} = Apps.get_app_with_user!(key.workspace_id, app_id)
        {actor, block, app_user}
    end
  end

  defp serialize_deployment_response(deployment) do
    %{
      id: deployment.id,
      version: deployment.version,
      source: deployment.source,
      note: deployment.note,
      status: deployment.status,
      error: deployment.error,
      pendingIndexCount: length(deployment.pending_index_ids || []),
      activatedAt: deployment.activated_at,
      insertedAt: deployment.inserted_at
    }
  end

  defp render_error(conn, %BackendWeb.ForbiddenError{}),
    do: conn |> put_status(:forbidden) |> json(%{status: "error", error: "access denied"})

  defp render_error(conn, %Ecto.NoResultsError{}),
    do: conn |> put_status(:not_found) |> json(%{status: "error", error: "not found"})

  defp render_error(conn, %Backend.Apps.SchemaConflictError{} = error),
    do:
      conn
      |> put_status(:conflict)
      |> json(%{status: "error", code: "schema_conflict", error: Exception.message(error)})

  defp render_error(conn, %Backend.Usage.QuotaExceededError{} = error),
    do:
      conn
      |> put_status(413)
      |> json(%{status: "error", code: error.code, error: Exception.message(error)})

  defp render_error(conn, %Backend.Usage.WorkspaceStateError{state: state} = error),
    do:
      conn
      |> put_status(if(state == "suspended", do: :forbidden, else: :locked))
      |> json(%{status: "error", code: "workspace_#{state}", error: Exception.message(error)})

  defp render_error(conn, %ArgumentError{} = error),
    do:
      conn
      |> put_status(:bad_request)
      |> json(%{status: "error", error: Exception.message(error)})

  defp render_error(conn, %Ecto.InvalidChangesetError{} = error),
    do:
      conn
      |> put_status(:unprocessable_entity)
      |> json(%{status: "error", error: Exception.message(error)})

  defp render_error(_conn, error), do: raise(error)
end
