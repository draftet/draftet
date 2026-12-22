defmodule BackendWeb.ScimController do
  use BackendWeb, :controller

  alias Backend.Accounts.SCIM

  @scim_content_type "application/scim+json"
  @error_schema "urn:ietf:params:scim:api:messages:2.0:Error"

  def service_provider_config(conn, _params) do
    scim_json(conn, 200, SCIM.service_provider_config())
  end

  def resource_types(conn, _params) do
    scim_json(conn, 200, SCIM.resource_types())
  end

  def schemas(conn, _params) do
    scim_json(conn, 200, SCIM.schemas())
  end

  # Users

  def list_users(conn, params) do
    workspace = conn.assigns.scim_workspace

    case SCIM.list_users(workspace, params) do
      {:ok, {users, total, start_index}} ->
        resources = Enum.map(users, &SCIM.serialize_user/1)
        scim_json(conn, 200, SCIM.serialize_list_response(resources, total, start_index))

      {:error, reason} ->
        scim_error(conn, reason)
    end
  end

  def get_user(conn, %{"id" => id}) do
    case SCIM.get_user(conn.assigns.scim_workspace, id) do
      {:ok, user} -> scim_json(conn, 200, SCIM.serialize_user(user))
      {:error, reason} -> scim_error(conn, reason)
    end
  end

  def create_user(conn, params) do
    case SCIM.create_user(conn.assigns.scim_workspace, params) do
      {:ok, user} ->
        payload = SCIM.serialize_user(user)

        conn
        |> put_resp_header("location", payload["meta"]["location"])
        |> scim_json(201, payload)

      {:error, reason} ->
        scim_error(conn, reason)
    end
  end

  def replace_user(conn, %{"id" => id} = params) do
    case SCIM.replace_user(conn.assigns.scim_workspace, id, params) do
      {:ok, user} -> scim_json(conn, 200, SCIM.serialize_user(user))
      {:error, reason} -> scim_error(conn, reason)
    end
  end

  def patch_user(conn, %{"id" => id} = params) do
    case SCIM.patch_user(conn.assigns.scim_workspace, id, params) do
      {:ok, user} -> scim_json(conn, 200, SCIM.serialize_user(user))
      {:error, reason} -> scim_error(conn, reason)
    end
  end

  def delete_user(conn, %{"id" => id}) do
    case SCIM.delete_user(conn.assigns.scim_workspace, id) do
      :ok -> send_resp(conn, 204, "")
      {:error, reason} -> scim_error(conn, reason)
    end
  end

  # Groups

  def list_groups(conn, params) do
    workspace = conn.assigns.scim_workspace

    case SCIM.list_groups(workspace, params) do
      {:ok, {groups, total, start_index}} ->
        resources = Enum.map(groups, &SCIM.serialize_group/1)
        scim_json(conn, 200, SCIM.serialize_list_response(resources, total, start_index))

      {:error, reason} ->
        scim_error(conn, reason)
    end
  end

  def get_group(conn, %{"id" => id}) do
    case SCIM.get_group(conn.assigns.scim_workspace, id) do
      {:ok, group} -> scim_json(conn, 200, SCIM.serialize_group(group))
      {:error, reason} -> scim_error(conn, reason)
    end
  end

  def create_group(conn, params) do
    case SCIM.create_group(conn.assigns.scim_workspace, params) do
      {:ok, group} ->
        payload = SCIM.serialize_group(group)

        conn
        |> put_resp_header("location", payload["meta"]["location"])
        |> scim_json(201, payload)

      {:error, reason} ->
        scim_error(conn, reason)
    end
  end

  def replace_group(conn, %{"id" => id} = params) do
    case SCIM.replace_group(conn.assigns.scim_workspace, id, params) do
      {:ok, group} -> scim_json(conn, 200, SCIM.serialize_group(group))
      {:error, reason} -> scim_error(conn, reason)
    end
  end

  def patch_group(conn, %{"id" => id} = params) do
    case SCIM.patch_group(conn.assigns.scim_workspace, id, params) do
      {:ok, group} -> scim_json(conn, 200, SCIM.serialize_group(group))
      {:error, reason} -> scim_error(conn, reason)
    end
  end

  def delete_group(conn, %{"id" => id}) do
    case SCIM.delete_group(conn.assigns.scim_workspace, id) do
      :ok -> send_resp(conn, 204, "")
      {:error, reason} -> scim_error(conn, reason)
    end
  end

  defp scim_json(conn, status, payload) do
    conn
    |> put_resp_content_type(@scim_content_type)
    |> send_resp(status, Jason.encode!(payload))
  end

  defp scim_error(conn, :not_found) do
    render_error(conn, 404, nil, "Resource not found")
  end

  defp scim_error(conn, {:forbidden, detail}) do
    render_error(conn, 403, nil, detail)
  end

  defp scim_error(conn, {:conflict, scim_type, detail}) do
    render_error(conn, 409, scim_type, detail)
  end

  defp scim_error(conn, {:invalid_filter, detail}) do
    render_error(conn, 400, "invalidFilter", detail)
  end

  defp scim_error(conn, {:invalid_syntax, detail}) do
    render_error(conn, 400, "invalidSyntax", detail)
  end

  defp scim_error(conn, {:invalid_path, detail}) do
    render_error(conn, 400, "invalidPath", detail)
  end

  defp scim_error(conn, {:invalid_value, detail}) do
    render_error(conn, 400, "invalidValue", detail)
  end

  defp scim_error(conn, reason) do
    render_error(conn, 400, "invalidValue", inspect(reason))
  end

  defp render_error(conn, status, scim_type, detail) do
    payload =
      %{
        "schemas" => [@error_schema],
        "status" => Integer.to_string(status),
        "detail" => detail
      }
      |> then(fn map -> if scim_type, do: Map.put(map, "scimType", scim_type), else: map end)

    scim_json(conn, status, payload)
  end
end
