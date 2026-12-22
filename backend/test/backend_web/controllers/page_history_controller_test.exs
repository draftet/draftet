defmodule BackendWeb.PageHistoryControllerTest do
  use BackendWeb.ConnCase

  import Backend.TransactionFixtures

  alias Backend.{Blocks, Repo}
  alias Backend.Activities.Edit

  setup %{conn: conn} do
    %{conn: conn, user: user, workspace: workspace} = register_and_log_in_user(conn)
    root = Blocks.create_root_page!(workspace, user, "Root")
    block_id = create_block!(workspace, user, root.id, "Monday")
    time = DateTime.add(DateTime.utc_now(), -11 * 60, :second)
    Repo.update_all(Edit, set: [started_at: time, changed_at: time])
    submit!(workspace, user, [text_update(block_id, "Friday")])

    %{conn: conn, user: user, workspace: workspace, root: root, block_id: block_id}
  end

  test "lists the page's updates with authors and edits", context do
    assert %{"entries" => [newest, first], "hasMore" => false} =
             context.conn |> get(~p"/api/pages/#{context.root.id}/activity") |> json_response(200)

    assert newest["actor"]["name"] == context.user.name

    assert [
             %{
               "kind" => "changed",
               "before" => %{"text" => "Monday"},
               "after" => %{"text" => "Friday"}
             }
           ] =
             newest["edits"]

    assert Enum.any?(first["edits"], &(&1["kind"] == "created"))

    assert %{"entries" => [^first]} =
             context.conn
             |> get(~p"/api/pages/#{context.root.id}/activity?before=#{newest["endedAt"]}")
             |> json_response(200)
  end

  test "shows the page at the end of an entry and restores it", context do
    %{"entries" => [_newest, first]} =
      context.conn |> get(~p"/api/pages/#{context.root.id}/activity") |> json_response(200)

    assert %{"blocks" => [%{"id" => root_id}, %{"text" => "Monday", "type" => "text"}]} =
             context.conn
             |> get(~p"/api/pages/#{context.root.id}/activity/#{first["id"]}/page")
             |> json_response(200)

    assert root_id == context.root.id

    assert %{"restored" => true} =
             context.conn
             |> post(~p"/api/pages/#{context.root.id}/activity/#{first["id"]}/restore")
             |> json_response(200)

    assert Repo.get!(Backend.Blocks.Block, context.block_id).text == "Monday"
  end

  test "unknown pages and entries are not found", context do
    assert context.conn
           |> get(~p"/api/pages/#{Ecto.UUID.generate()}/activity")
           |> json_response(404)

    assert context.conn
           |> get(~p"/api/pages/#{context.root.id}/activity/#{Ecto.UUID.generate()}/page")
           |> json_response(404)
  end
end
