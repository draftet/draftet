defmodule BackendWeb.CliController do
  @moduledoc """
  Device Authorization login, user CLI token management, and workspace-level CLI endpoints
  (`draftet-app login`, `draftet-app whoami`, `draftet-app create`, `draftet-app link`, `draftet-app tables`).
  """
  use BackendWeb, :controller

  import Ecto.Query

  alias Backend.{Apps, Authz, CliAuth, PageWrites, Permissions, Repo, TextCrdt}
  alias Backend.Apps.Deployment
  alias Backend.Permissions.Space
  alias BackendWeb.AuthenticationRateLimit

  ## Public Device Authorization endpoints (`/api/cli/device-code`, `/api/cli/device-token`)

  def create_device_code(conn, params) do
    with :ok <- AuthenticationRateLimit.check(conn, "cli_device_code", "all", 30, 300),
         {:ok, code} <- CliAuth.create_device_code(params["label"]) do
      verification_path = "/cli/auth?code=#{URI.encode_www_form(code.userCode)}"

      conn
      |> put_resp_header("cache-control", "no-store")
      |> json(
        Map.merge(code, %{
          verificationPath: verification_path,
          verificationUrl: public_url() <> verification_path
        })
      )
    else
      {:rate_limited, limited_conn} ->
        limited_conn

      {:error, _reason} ->
        conn
        |> put_status(:internal_server_error)
        |> json(%{status: "error", error: "could not create login code"})
    end
  end

  def poll_device_token(conn, %{"deviceCode" => device_code}) when is_binary(device_code) do
    with :ok <- AuthenticationRateLimit.check(conn, "cli_device_poll", "all", 180, 300) do
      case CliAuth.poll_device_code(device_code) do
        :pending ->
          conn
          |> put_status(:accepted)
          |> put_resp_header("cache-control", "no-store")
          |> json(%{status: "pending", code: "authorization_pending"})

        {:ok, issued} ->
          conn
          |> put_resp_header("cache-control", "no-store")
          |> json(Map.put(issued, :status, "approved"))

        {:error, :access_denied} ->
          conn
          |> put_status(:forbidden)
          |> json(%{
            status: "denied",
            code: "access_denied",
            error: "Login request was denied."
          })

        {:error, :expired} ->
          conn
          |> put_status(:gone)
          |> json(%{
            status: "expired",
            code: "expired_token",
            error: "Login code expired. Run `draftet-app login` again."
          })
      end
    else
      {:rate_limited, limited_conn} -> limited_conn
    end
  end

  def poll_device_token(conn, _params) do
    conn |> put_status(:bad_request) |> json(%{status: "error", error: "deviceCode is required"})
  end

  ## Signed-in Web App endpoints (`/api/cli/device-code/:user_code`, `/api/cli/tokens`)

  def show_device_code(conn, %{"user_code" => user_code}) do
    user = conn.assigns.current_user
    workspace = Backend.Workspaces.get_workspace!(user.workspace_id)

    case CliAuth.lookup_device_code(user_code) do
      {:ok, info} ->
        json(conn, %{
          request: info,
          workspace: %{id: workspace.id, name: workspace.name, slug: workspace.slug},
          user: %{id: user.id, name: user.name, email: user.email},
          canManageApps: Authz.can?(user, :manage_apps, workspace)
        })

      {:error, :expired} ->
        conn
        |> put_status(:gone)
        |> json(%{status: "error", error: "This login code has expired."})

      {:error, :already_used} ->
        conn
        |> put_status(:conflict)
        |> json(%{status: "error", error: "This login code has already been used."})

      {:error, :not_found} ->
        conn
        |> put_status(:not_found)
        |> json(%{status: "error", error: "Login code not found."})
    end
  end

  def approve_device_code(conn, %{"user_code" => user_code}) do
    case CliAuth.approve_device_code(conn.assigns.current_user, user_code) do
      {:ok, code} ->
        json(conn, %{status: "approved", userCode: code})

      {:error, :expired} ->
        conn
        |> put_status(:gone)
        |> json(%{status: "error", error: "This login code has expired."})

      {:error, :already_used} ->
        conn
        |> put_status(:conflict)
        |> json(%{status: "error", error: "This login code has already been used."})

      {:error, :not_found} ->
        conn
        |> put_status(:not_found)
        |> json(%{status: "error", error: "Login code not found."})

      {:error, :forbidden} ->
        conn |> put_status(:forbidden) |> json(%{status: "error", error: "access denied"})
    end
  end

  def deny_device_code(conn, %{"user_code" => user_code}) do
    case CliAuth.deny_device_code(user_code) do
      :ok ->
        json(conn, %{status: "denied"})

      {:error, :not_found} ->
        conn
        |> put_status(:not_found)
        |> json(%{status: "error", error: "Login code not found or already used."})
    end
  end

  def list_tokens(conn, _params) do
    json(conn, %{tokens: CliAuth.list_tokens(conn.assigns.current_user)})
  end

  def revoke_token(conn, %{"id" => id}) do
    case CliAuth.revoke_token(conn.assigns.current_user, id) do
      :ok ->
        json(conn, %{status: "ok"})

      {:error, :not_found} ->
        conn |> put_status(:not_found) |> json(%{status: "error", error: "not found"})
    end
  end

  ## CLI Bearer-authenticated Workspace endpoints (`/api/cli/v1/*`)

  def whoami(conn, _params) do
    user = conn.assigns.current_user
    workspace = conn.assigns.current_workspace
    token = conn.assigns.cli_token

    json(conn, %{
      workspace: %{id: workspace.id, name: workspace.name, slug: workspace.slug},
      user: %{id: user.id, name: user.name, email: user.email},
      canManageApps: Authz.can?(user, :manage_apps, workspace),
      token: CliAuth.serialize_token(token)
    })
  end

  def logout(conn, _params) do
    :ok = CliAuth.revoke_current_token(conn.assigns.cli_token)
    json(conn, %{status: "ok"})
  end

  def list_spaces(conn, _params) do
    user = conn.assigns.current_user
    spaces = accessible_spaces(user)
    json(conn, %{spaces: Enum.map(spaces, &serialize_space/1)})
  end

  def list_apps(conn, _params) do
    user = conn.assigns.current_user
    apps = Apps.list_apps(user)
    block_ids = Enum.map(apps, & &1.block.id)

    deployment_stats =
      if block_ids == [] do
        %{}
      else
        from(d in Deployment,
          where: d.app_block_id in ^block_ids,
          group_by: d.app_block_id,
          select:
            {d.app_block_id,
             %{
               count: count(d.id),
               liveVersion:
                 fragment("MAX(CASE WHEN ? = 'active' THEN ? ELSE NULL END)", d.status, d.version)
             }}
        )
        |> Repo.all()
        |> Map.new()
      end

    spaces_by_id =
      Permissions.list_spaces(user.workspace_id)
      |> Map.new(&{&1.id, &1})

    serialized =
      Authz.with_cache(fn ->
        Enum.map(apps, fn app ->
          block = app.block
          stats = Map.get(deployment_stats, block.id, %{count: 0, liveVersion: nil})

          {space_name, space_kind} =
            case Map.get(spaces_by_id, block.space_id) do
              %{} = space ->
                {Permissions.visible_space_name(space, Authz.can?(user, :view, space)),
                 space.kind}

              nil ->
                {"", "shared"}
            end

          %{
            id: block.id,
            name: block.text || "Untitled app",
            icon: block.properties["icon"],
            spaceId: block.space_id,
            spaceName: space_name,
            spaceKind: space_kind,
            canEdit: Apps.can_edit_app?(user, block),
            deploymentsCount: stats.count,
            liveVersion: stats.liveVersion,
            url: "#{public_url()}/p/#{block.id}"
          }
        end)
      end)

    json(conn, %{apps: serialized})
  end

  def create_app(conn, params) do
    user = conn.assigns.current_user
    workspace = conn.assigns.current_workspace

    unless Authz.can?(user, :manage_apps, workspace) do
      raise BackendWeb.ForbiddenError
    end

    name =
      case params["name"] do
        raw when is_binary(raw) ->
          trimmed = String.trim(raw)
          if trimmed == "", do: "Untitled app", else: trimmed

        _ ->
          "Untitled app"
      end

    target_space = resolve_target_space!(user, params)

    unless Authz.can?(user, :create_child, target_space) do
      raise BackendWeb.ForbiddenError
    end

    icon =
      case params["icon"] do
        raw when is_binary(raw) ->
          trimmed = String.trim(raw)
          if trimmed == "", do: nil, else: trimmed

        _ ->
          nil
      end

    app_id = Ecto.UUID.generate()
    text_state = Base.encode64(TextCrdt.put_plain_text(name).text_state)
    props = if icon, do: %{"icon" => icon}, else: %{}

    ops = [
      %{
        "command" => "set",
        "pointer" => %{
          "table" => "block",
          "id" => app_id,
          "workspaceId" => workspace.id
        },
        "path" => [],
        "args" => %{
          "id" => app_id,
          "type" => "app",
          "workspace_id" => workspace.id,
          "space_id" => target_space.id,
          "parent_id" => nil,
          "alive" => true,
          "children" => [],
          "properties" => props,
          "textState" => text_state
        }
      }
    ]

    case PageWrites.submit(user, workspace.id, ops, "cli") do
      {:ok, _} ->
        conn
        |> put_status(:created)
        |> json(%{
          app: %{
            id: app_id,
            name: name,
            icon: icon,
            spaceId: target_space.id,
            spaceName: target_space.name,
            spaceKind: target_space.kind,
            workspaceId: workspace.id,
            url: "#{public_url()}/p/#{app_id}"
          }
        })

      {:error, :forbidden} ->
        render_error(conn, %BackendWeb.ForbiddenError{})

      {:error, reason} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{status: "error", error: inspect(reason)})
    end
  rescue
    error -> render_error(conn, error)
  end

  def list_shareable_tables(conn, %{"app_id" => app_id}) do
    user = conn.assigns.current_user
    {block, app_user} = Apps.get_app_with_user!(user.workspace_id, app_id)
    unless Apps.can_edit_app?(user, block), do: raise(BackendWeb.ForbiddenError)

    bindable =
      Apps.list_bindable_tables(user, user.workspace_id, app_user)
      |> Enum.reject(&(&1.parentId == block.id))

    shared = Apps.list_shared_unbound_tables(user, block, app_user)
    bound = Apps.bound_tables(block)

    json(conn, %{
      tables: bindable,
      sharedTables: shared,
      boundTables: bound
    })
  rescue
    error -> render_error(conn, error)
  end

  def share_table(conn, %{"app_id" => app_id, "table_id" => table_id} = params) do
    user = conn.assigns.current_user
    {block, _app_user} = Apps.get_app_with_user!(user.workspace_id, app_id)
    unless Apps.can_edit_app?(user, block), do: raise(BackendWeb.ForbiddenError)

    access =
      case Map.get(params, "access", "write") do
        "read" ->
          "read"

        "write" ->
          "write"

        other ->
          raise ArgumentError, "invalid access #{inspect(other)}; use \"read\" or \"write\""
      end

    case Apps.grant_table_access!(user, block, table_id, access: access) do
      :ok ->
        json(conn, %{status: "ok", tableId: table_id, access: access})

      {:error, :forbidden} ->
        render_error(conn, %BackendWeb.ForbiddenError{})

      {:error, reason} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{status: "error", error: inspect(reason)})
    end
  rescue
    error -> render_error(conn, error)
  end

  defp accessible_spaces(user) do
    spaces = Permissions.list_spaces(user.workspace_id)

    Authz.with_cache(fn ->
      Enum.filter(spaces, fn space ->
        (space.kind == "shared" or space.owner_user_id == user.id) and
          Authz.can?(user, :create_child, space)
      end)
    end)
  end

  defp resolve_target_space!(user, params) do
    spaces = accessible_spaces(user)

    cond do
      is_binary(params["spaceId"]) and String.trim(params["spaceId"]) != "" ->
        id = String.trim(params["spaceId"])

        Enum.find(spaces, &(&1.id == id)) ||
          raise ArgumentError, "space #{inspect(id)} not found or not writable"

      is_binary(params["space"]) and String.trim(params["space"]) != "" ->
        wanted = params["space"] |> String.trim() |> String.downcase()

        match =
          if wanted in ["private", "personal"] do
            Enum.find(spaces, &(&1.kind == "personal" and &1.owner_user_id == user.id))
          else
            Enum.find(spaces, &(String.downcase(&1.name) == wanted))
          end

        match ||
          raise ArgumentError, "space #{inspect(params["space"])} not found or not writable"

      true ->
        Enum.find(spaces, &(&1.kind == "personal" and &1.owner_user_id == user.id)) ||
          List.first(spaces) ||
          raise BackendWeb.ForbiddenError
    end
  end

  defp serialize_space(%Space{} = space) do
    %{
      id: space.id,
      name: space.name,
      kind: space.kind
    }
  end

  defp public_url, do: Application.fetch_env!(:backend, :public_url)

  defp render_error(conn, %BackendWeb.ForbiddenError{}),
    do: conn |> put_status(:forbidden) |> json(%{status: "error", error: "access denied"})

  defp render_error(conn, %Ecto.NoResultsError{}),
    do: conn |> put_status(:not_found) |> json(%{status: "error", error: "not found"})

  defp render_error(conn, %ArgumentError{} = error),
    do:
      conn
      |> put_status(:bad_request)
      |> json(%{status: "error", error: Exception.message(error)})

  defp render_error(_conn, error), do: raise(error)
end
