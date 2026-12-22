defmodule BackendWeb.TableSyncController do
  use BackendWeb, :controller

  import Ecto.Query

  alias Backend.Blocks.Block
  alias Backend.{Authz, Blocks, Repo, Tables, Workspaces}

  def metadata(conn, %{"table_id" => table_id} = params) do
    Authz.with_cache(fn ->
      user = conn.assigns.current_user
      table = table!(table_id)

      if Tables.can_read_table_view?(user, table, Map.get(params, "viewId")) do
        payload =
          Tables.serialize_table_metadata_for_user(
            table,
            Map.get(params, "viewId"),
            user
          )

        json(
          conn,
          Map.put(
            payload,
            :access,
            Authz.access_snapshot(user, Workspaces.get_workspace!(table.workspace_id),
              resources: [table]
            )
          )
        )
      else
        forbidden(conn)
      end
    end)
  rescue
    error in [ArgumentError, Ecto.NoResultsError] -> bad_request(conn, error)
  end

  def catalog(conn, %{"workspace_id" => workspace_id}) do
    Authz.with_cache(fn ->
      user = conn.assigns.current_user
      workspace = Workspaces.get_workspace!(workspace_id)

      if Authz.can?(user, :view, workspace) do
        json(conn, %{
          tables: Tables.serialize_available_tables_for_user(workspace_id, user),
          syncedAt: DateTime.utc_now()
        })
      else
        forbidden(conn)
      end
    end)
  rescue
    Ecto.NoResultsError -> forbidden(conn)
  end

  def query(conn, %{"table_id" => table_id} = params) do
    case Tables.query_rows_for_user(table!(table_id), params, conn.assigns.current_user) do
      {:ok, payload} -> json(conn, Tables.client_payload(payload))
      :forbidden -> forbidden(conn)
    end
  rescue
    error in [ArgumentError, Ecto.NoResultsError, Backend.Tables.TooSlow] ->
      bad_request(conn, error)
  end

  def groups(conn, %{"table_id" => table_id} = params) do
    case Tables.query_groups_for_user(table!(table_id), params, conn.assigns.current_user) do
      {:ok, payload} -> json(conn, payload)
      :forbidden -> forbidden(conn)
    end
  rescue
    error in [ArgumentError, Ecto.NoResultsError, Backend.Tables.TooSlow] ->
      bad_request(conn, error)
  end

  def show(conn, %{"table_id" => table_id} = params) do
    user = conn.assigns.current_user
    table = table!(table_id)

    if Authz.can?(user, :view, table) do
      metadata =
        Tables.serialize_table_metadata_for_user(
          table,
          Map.get(params, "viewId"),
          user
        )

      rows =
        Tables.serialize_table_rows_for_user(
          table.workspace_id,
          table_id,
          Map.get(params, "viewId"),
          params,
          user
        )

      payload = Map.merge(metadata, rows)

      row_ids = Enum.map(payload.rows, & &1.id)

      resources =
        Repo.all(
          from block in Block,
            where:
              block.workspace_id == ^table.workspace_id and
                block.id in ^[table.id | row_ids]
        )

      json(
        conn,
        Map.put(
          payload,
          :access,
          Authz.access_snapshot(user, Workspaces.get_workspace!(table.workspace_id),
            resources: resources
          )
        )
      )
    else
      forbidden(conn)
    end
  rescue
    error in [ArgumentError, Ecto.NoResultsError] ->
      bad_request(conn, error)
  end

  defp table!(table_id) do
    table = Blocks.get_block!(table_id)
    if table.type != :table or table.alive != true, do: raise(ArgumentError, "not a table block")
    table
  end

  @doc "A part of a table for keeping it on the device (`Backend.TableSync.load/4`)."
  def sync(conn, %{"table_id" => table_id} = params) do
    limit =
      case Integer.parse(Map.get(params, "limit", "")) do
        {limit, ""} -> limit
        _ -> 2_000
      end

    sync_response(
      conn,
      Backend.TableSync.load(conn.assigns.current_user, table_id, params["after"], limit)
    )
  end

  @doc "A table's changes since a cursor (`Backend.TableSync.changes/3`)."
  def changes(conn, %{"table_id" => table_id} = params),
    do:
      sync_response(
        conn,
        Backend.TableSync.changes(conn.assigns.current_user, table_id, params["cursor"])
      )

  defp sync_response(conn, {:ok, body}), do: json(conn, body)

  defp sync_response(conn, {:error, :not_found}),
    do: conn |> put_status(:not_found) |> json(%{status: "error", error: "table not found"})

  defp sync_response(conn, {:error, :invalid_cursor}),
    do: conn |> put_status(:bad_request) |> json(%{status: "error", error: "invalid cursor"})

  defp forbidden(conn) do
    conn
    |> put_status(:forbidden)
    |> json(%{status: "error", error: "workspace access denied"})
  end

  defp bad_request(conn, error) do
    conn
    |> put_status(:bad_request)
    |> json(%{status: "error", error: Exception.message(error)})
  end
end
