defmodule BackendWeb.ViewSettingsController do
  @moduledoc """
  View metadata and index diagnostics (`Backend.Tables.RowIndexes`). Views are presentation
  only; access follows the table's permissions.
  """
  use BackendWeb, :controller

  import Ecto.Query

  alias Backend.Blocks.Block
  alias Backend.{Authz, Repo}
  alias Backend.Tables.RowQuery

  def show(conn, params) do
    {view, table} = view!(conn, params, :edit_content)

    json(conn, %{
      viewId: view.id,
      tableId: table.id,
      index: RowQuery.index_status(table.workspace_id, table, view)
    })
  rescue
    error -> render_error(conn, error)
  end

  @doc "The views the user can place in a database view block."
  def usable(%{assigns: %{current_user: %{workspace_id: workspace_id} = user}} = conn, %{
        "workspace_id" => workspace_id
      }) do
    Authz.with_cache(fn ->
      rows =
        Repo.all(
          from view in Block,
            join: table in Block,
            on:
              table.id == view.parent_id and
                fragment("?::text", table.id) == fragment("?->>'tableBlockId'", view.properties) and
                table.workspace_id == view.workspace_id,
            where:
              view.workspace_id == ^workspace_id and view.type == :table_view and
                view.alive == true and table.type == :table and table.alive == true,
            order_by: [asc: table.text, asc: view.text, asc: view.id],
            select: {view, table}
        )

      views =
        for {view, table} <- rows, Authz.can?(user, :view, table) do
          %{
            id: view.id,
            name: view.text,
            tableId: table.id,
            tableName: table.text
          }
        end

      json(conn, %{views: views})
    end)
  end

  def usable(conn, _params), do: render_error(conn, %BackendWeb.ForbiddenError{})

  @doc "Why a database view block can't show its view: it was deleted, or isn't the user's to use."
  def state(%{assigns: %{current_user: %{workspace_id: workspace_id} = user}} = conn, %{
        "workspace_id" => workspace_id,
        "view_id" => view_id
      }) do
    view =
      with {:ok, id} <- Ecto.UUID.cast(view_id),
           do: Repo.get_by(Block, id: id, workspace_id: workspace_id, type: :table_view)

    table = with %Block{parent_id: id} <- view, do: Repo.get(Block, id)

    state =
      cond do
        not match?(%Block{alive: true, type: :table}, table) or
            not match?(%Block{alive: true}, view) ->
          "deleted"

        Authz.can?(user, :view, table) ->
          "usable"

        true ->
          "no_access"
      end

    json(conn, %{state: state})
  end

  def state(conn, _params), do: render_error(conn, %BackendWeb.ForbiddenError{})

  defp view!(conn, %{"workspace_id" => workspace_id, "view_id" => view_id}, capability) do
    view =
      Repo.get_by!(Block, id: view_id, workspace_id: workspace_id, type: :table_view, alive: true)

    table_id = Map.fetch!(view.properties, "tableBlockId")

    table =
      Repo.get_by!(Block, id: table_id, workspace_id: workspace_id, type: :table, alive: true)

    unless Authz.can?(conn.assigns.current_user, capability, table),
      do: raise(BackendWeb.ForbiddenError)

    {view, table}
  end

  defp render_error(conn, %BackendWeb.ForbiddenError{}) do
    conn |> put_status(:forbidden) |> json(%{status: "error", error: "access denied"})
  end

  defp render_error(conn, %Ecto.NoResultsError{}) do
    conn |> put_status(:not_found) |> json(%{status: "error", error: "not found"})
  end

  defp render_error(conn, %ArgumentError{} = error) do
    conn |> put_status(:bad_request) |> json(%{status: "error", error: Exception.message(error)})
  end

  defp render_error(conn, %Ecto.InvalidChangesetError{} = error) do
    conn
    |> put_status(:unprocessable_entity)
    |> json(%{status: "error", error: Exception.message(error)})
  end

  defp render_error(_conn, error), do: raise(error)
end
