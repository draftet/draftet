defmodule BackendWeb.DatabaseController do
  @moduledoc """
  What a database's editors manage besides its rows: its tables with their fields and indexes,
  and its views with the index each uses. An index belongs to
  its table (`Backend.Tables.RowIndexes`); views use whichever fits them.
  """
  use BackendWeb, :controller

  import Ecto.Query

  alias Backend.Blocks.Block
  alias Backend.{Authz, Repo, Tables}
  alias Backend.Tables.{Field, RowIndexes, RowQuery}

  @doc "A table's fields, indexes, and its views with the index each uses."
  def show(conn, %{"workspace_id" => workspace_id, "table_id" => table_id}) do
    Authz.with_cache(fn ->
      user = conn.assigns.current_user

      table =
        Repo.get_by!(Block,
          id: table_id,
          workspace_id: workspace_id,
          type: :table,
          alive: true
        )

      unless Authz.can?(user, :view, table), do: raise(BackendWeb.ForbiddenError)

      views =
        Repo.all(
          from block in Block,
            where:
              block.workspace_id == ^workspace_id and block.parent_id == ^table.id and
                block.alive == true and block.type == :table_view
        )
        |> Enum.sort_by(&Enum.find_index(table.children, fn id -> id == &1.id end))

      json(conn, %{
        table: serialize_table(user, table),
        views:
          Enum.map(views, fn view ->
            %{
              id: view.id,
              name: view.text,
              tableId: table.id,
              index: RowQuery.index_status(workspace_id, table, view)
            }
          end)
      })
    end)
  rescue
    error -> render_error(conn, error)
  end

  @doc """
  Updates table-level settings (`pagesEnabled`). Disabling pages permanently deletes existing
  row pages while preserving row properties.
  """
  def update_settings(conn, %{"pagesEnabled" => enabled} = params) when is_boolean(enabled) do
    table = table!(conn, params)

    updated =
      Tables.set_pages_enabled!(
        table.workspace_id,
        conn.assigns.current_user.id,
        table.id,
        enabled
      )

    json(conn, %{table: serialize_table(conn.assigns.current_user, updated)})
  rescue
    error -> render_error(conn, error)
  end

  def update_settings(conn, _params),
    do: render_error(conn, ArgumentError.exception("pagesEnabled must be a boolean"))

  @doc """
  Adds a named index to a table: `fields` (`[%{fieldId, direction}]`), optional `name`, then
  the manual order if (`RowIndexes.public_spec/1`).
  """
  def create_index(conn, %{"index" => index} = params) do
    table = table!(conn, params)
    ensure_ui_managed_schema!(table)
    spec = RowIndexes.parse_public_spec!(index)
    name = resolve_index_name(table.id, index["name"] || params["name"], spec)
    index = RowIndexes.start!(table.workspace_id, table.id, name, spec)
    json(conn, %{index: serialize_index(index)})
  rescue
    error -> render_error(conn, error)
  end

  def create_index(conn, _params),
    do: render_error(conn, ArgumentError.exception("index is required"))

  @doc """
  How fast a view of the table is read with `filter` and `orderBy` (its bar), and why each
  other index doesn't make it fast (`RowQuery.index_status/4`).
  """
  def index_check(conn, %{"view_id" => view_id} = params) do
    table = table!(conn, params)

    view =
      Repo.get_by!(Block,
        id: view_id,
        workspace_id: table.workspace_id,
        type: :table_view,
        alive: true
      )

    if view.properties["tableBlockId"] != table.id,
      do: raise(Ecto.NoResultsError, queryable: Block)

    json(conn, RowQuery.index_status(table.workspace_id, table, view, params))
  rescue
    error -> render_error(conn, error)
  end

  def delete_index(conn, %{"index_id" => index_id} = params) do
    table = table!(conn, params)
    ensure_ui_managed_schema!(table)

    index =
      Enum.find(RowIndexes.list(table.id), &(&1.id == index_id)) ||
        raise Ecto.NoResultsError, queryable: "table_row_indexes"

    RowIndexes.drop!(table.id, index.name)
    send_resp(conn, :no_content, "")
  rescue
    error -> render_error(conn, error)
  end

  defp ensure_ui_managed_schema!(table) do
    if Backend.Apps.owning_app_id(table.workspace_id, table.id) != nil do
      raise BackendWeb.ForbiddenError
    end
  end

  defp table!(conn, %{"workspace_id" => workspace_id, "table_id" => table_id}) do
    table =
      Repo.get_by!(Block, id: table_id, workspace_id: workspace_id, type: :table, alive: true)

    unless Authz.can?(conn.assigns.current_user, :manage_resource, table),
      do: raise(BackendWeb.ForbiddenError)

    table
  end

  defp serialize_table(user, table) do
    fields =
      Repo.all(
        from field in Field,
          where: field.table_id == ^table.id and field.alive == true,
          order_by: [asc: field.rank, asc: field.id]
      )

    schema_owned_by_app = Backend.Apps.owning_app_id(table.workspace_id, table.id) != nil

    %{
      id: table.id,
      name: table.text,
      canManage: Authz.can?(user, :manage_resource, table) and not schema_owned_by_app,
      schemaOwnedByApp: schema_owned_by_app,
      pagesEnabled: Tables.pages_enabled?(table),
      rowPages: Tables.row_page_stats(table.workspace_id, table.id),
      fields: Enum.map(fields, &%{id: &1.id, name: &1.name, type: &1.type}),
      indexes: Enum.map(RowIndexes.list(table.id), &serialize_index/1)
    }
  end

  defp serialize_index(index),
    do:
      index
      |> RowIndexes.spec()
      |> RowIndexes.public_spec()
      |> Map.merge(%{id: index.id, name: index.name, building: not index.built})

  defp resolve_index_name(table_id, raw_name, spec) do
    trimmed = if is_binary(raw_name), do: String.trim(raw_name), else: ""

    if trimmed != "" do
      trimmed
    else
      fields =
        Repo.all(
          from field in Field,
            where: field.table_id == ^table_id and field.alive == true,
            select: {field.id, field.name}
        )
        |> Map.new()

      parts =
        spec
        |> Enum.reject(&(&1 == :rank))
        |> Enum.map(fn
          {id, _dir} -> id
          id -> id
        end)
        |> Enum.map(fn id ->
          fields
          |> Map.get(id, "field")
          |> String.downcase()
          |> String.replace(~r/[^a-z0-9]+/, "_")
          |> String.trim("_")
        end)
        |> Enum.reject(&(&1 == ""))

      base = if parts == [], do: "by_order", else: "by_" <> Enum.join(parts, "_")
      existing = MapSet.new(RowIndexes.list(table_id), & &1.name)
      unique_index_name(base, existing, 1)
    end
  end

  defp unique_index_name(base, existing, 1) do
    if MapSet.member?(existing, base), do: unique_index_name(base, existing, 2), else: base
  end

  defp unique_index_name(base, existing, n) do
    candidate = "#{base}_#{n}"

    if MapSet.member?(existing, candidate),
      do: unique_index_name(base, existing, n + 1),
      else: candidate
  end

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
