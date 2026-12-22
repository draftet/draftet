defmodule BackendWeb.BranchControllerTest do
  use BackendWeb.ConnCase

  import Backend.TransactionFixtures

  alias Backend.{Blocks, Repo}
  alias Backend.Blocks.Block

  setup %{conn: conn} do
    %{conn: conn, user: user, workspace: workspace} = register_and_log_in_user(conn)
    page = Blocks.create_root_page!(workspace, user, "Plan")
    block_id = create_block!(workspace, user, page.id, "Ship on Monday")
    %{conn: conn, user: user, workspace: workspace, page: page, block_id: block_id}
  end

  defp create(context, name \\ "Draft") do
    context.conn
    |> post(~p"/api/pages/#{context.page.id}/branches", %{name: name})
    |> json_response(201)
    |> Map.fetch!("branch")
  end

  test "creates and lists branches, and tells a branch page what it is", context do
    branch = create(context)
    assert %{"name" => "Draft", "status" => "open", "pageId" => page_id} = branch
    assert page_id == context.page.id

    assert %{"branches" => [%{"id" => id}], "branch" => nil} =
             context.conn |> get(~p"/api/pages/#{context.page.id}/branches") |> json_response(200)

    assert id == branch["id"]

    assert %{"branches" => [], "branch" => %{"id" => ^id}} =
             context.conn
             |> get(~p"/api/pages/#{branch["branchPageId"]}/branches")
             |> json_response(200)

    assert context.conn
           |> post(~p"/api/pages/#{branch["branchPageId"]}/branches", %{name: "Nested"})
           |> json_response(422)
  end

  test "an empty name gets a default", context do
    assert %{"name" => "Untitled branch"} = create(context, "  ")
  end

  test "returns conflicts, then merges with resolutions", context do
    branch = create(context)
    [copy_id] = Repo.get!(Block, branch["branchPageId"]).children
    submit!(context.workspace, context.user, [text_update(copy_id, "Ship on Tuesday")])
    submit!(context.workspace, context.user, [text_update(context.block_id, "Ship on Friday")])

    assert %{"status" => "conflicts", "conflicts" => [conflict], "blocks" => blocks} =
             context.conn
             |> post(~p"/api/branches/#{branch["id"]}/merge", %{})
             |> json_response(200)

    assert %{"blockId" => block_id, "field" => "text"} = conflict
    assert block_id == context.block_id
    assert Enum.any?(blocks, &(&1["text"] == "Ship on Friday"))

    spans = [%{"insert" => "Ship on Wednesday"}]

    assert %{"status" => "ok", "branch" => %{"status" => "merged"}} =
             context.conn
             |> post(~p"/api/branches/#{branch["id"]}/merge", %{
               resolutions: [%{blockId: block_id, field: "text", choice: "value", spans: spans}]
             })
             |> json_response(200)

    assert Repo.get!(Block, context.block_id).text == "Ship on Wednesday"

    assert context.conn
           |> post(~p"/api/branches/#{branch["id"]}/merge", %{})
           |> json_response(409)
  end

  test "updates from main and closes", context do
    branch = create(context)
    submit!(context.workspace, context.user, [text_update(context.block_id, "Ship on Friday")])

    assert %{"status" => "ok"} =
             context.conn
             |> post(~p"/api/branches/#{branch["id"]}/update", %{})
             |> json_response(200)

    [copy_id] = Repo.get!(Block, branch["branchPageId"]).children
    assert Repo.get!(Block, copy_id).text == "Ship on Friday"

    assert %{"status" => "closed"} =
             context.conn
             |> post(~p"/api/branches/#{branch["id"]}/close", %{})
             |> json_response(200)

    assert %{"branches" => []} =
             context.conn |> get(~p"/api/pages/#{context.page.id}/branches") |> json_response(200)
  end

  test "previews a merge with its changes", context do
    branch = create(context)
    [copy_id] = Repo.get!(Block, branch["branchPageId"]).children
    submit!(context.workspace, context.user, [text_update(copy_id, "Ship on Tuesday")])

    assert %{"status" => "preview", "conflicts" => [], "changes" => changes, "blocks" => blocks} =
             context.conn
             |> post(~p"/api/branches/#{branch["id"]}/preview", %{action: "merge"})
             |> json_response(200)

    assert %{
             "kind" => "changed",
             "before" => %{"text" => "Ship on Monday"},
             "after" => %{"text" => "Ship on Tuesday"}
           } =
             Enum.find(changes, &(&1["blockId"] == context.block_id))

    assert Enum.any?(blocks, &(&1["text"] == "Ship on Tuesday"))
    assert Repo.get!(Block, context.block_id).text == "Ship on Monday"

    assert context.conn
           |> post(~p"/api/branches/#{branch["id"]}/preview", %{action: "nope"})
           |> json_response(400)
  end

  test "rejects invalid resolutions", context do
    branch = create(context)

    assert context.conn
           |> post(~p"/api/branches/#{branch["id"]}/merge", %{
             resolutions: [%{blockId: context.block_id, field: "nope", choice: "main"}]
           })
           |> json_response(400)
  end

  test "unknown branches and pages", context do
    assert context.conn
           |> post(~p"/api/branches/#{Ecto.UUID.generate()}/merge", %{})
           |> json_response(404)

    assert context.conn |> get(~p"/api/pages/not-a-uuid/branches") |> json_response(404)
  end
end
