defmodule BackendWeb.Requests.TablePropertiesTest do
  use BackendWeb.ConnCase

  alias Backend.Blocks
  alias Backend.Blocks.Block
  alias Backend.Repo
  alias Backend.Tables
  alias Backend.Workspaces.Workspace

  test "GET row table properties requires authentication", %{conn: conn} do
    conn = request(conn, "page:table_properties", %{pageId: Ecto.UUID.generate()})

    assert %{"status" => "error", "error" => "authentication required"} =
             json_response(conn, 401)
  end

  test "GET row table properties returns null for a normal page", %{conn: conn} do
    workspace = Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "Page Workspace"}))
    %{conn: conn, user: user} = register_and_log_in_user(conn, %{workspace: workspace})
    page = Blocks.create_root_page!(workspace, user, "Normal page")

    conn = request(conn, "page:table_properties", %{pageId: page.id})

    assert %{"rowProperties" => nil} = json_response(conn, 200)
  end

  test "GET row table properties returns the schema and only the requested row values", %{
    conn: conn
  } do
    workspace = Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "Rows Workspace"}))
    %{conn: conn, user: user} = register_and_log_in_user(conn, %{workspace: workspace})
    root = Blocks.create_root_page!(workspace, user, "Root")

    table =
      Blocks.create_child!(Repo.get!(Block, root.id), user, %{type: :table, text: "Products"})

    description =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => "Description",
        "type" => "text",
        "rank" => "a1",
        "config" => %{}
      })

    first =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => table.id})

    second =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => table.id})

    Tables.set_cell!(workspace.id, user.id, %{
      "tableId" => table.id,
      "rowId" => first.id,
      "fieldId" => description.id,
      "value" => "First description"
    })

    Tables.set_cell!(workspace.id, user.id, %{
      "tableId" => table.id,
      "rowId" => second.id,
      "fieldId" => description.id,
      "value" => "Second description"
    })

    payload =
      request(conn, "page:table_properties", %{pageId: first.id})
      |> json_response(200)

    assert String.starts_with?(payload["access"]["resources"][first.id], "0x")
    assert String.starts_with?(payload["access"]["resources"][table.id], "0x")

    response = Map.fetch!(payload, "rowProperties")

    assert response["tableId"] == table.id
    assert Enum.map(response["rows"], & &1["id"]) == [first.id]
    assert Enum.any?(response["fields"], &(&1["id"] == description.id))

    assert %{"value" => "First description"} =
             Enum.find(response["values"], &(&1["fieldId"] == description.id))

    refute Enum.any?(response["values"], &(&1["rowId"] == second.id))

    BackendWeb.Endpoint.subscribe("page:#{first.id}")

    mutation_conn =
      request(recycle(conn), "transactions:submit", %{
        requestId: Ecto.UUID.generate(),
        workspaceId: workspace.id,
        deviceId: "row-properties-device",
        transactions: [
          %{
            clientTransactionId: Ecto.UUID.generate(),
            clientCreatedAt: "2026-08-30T12:00:00Z",
            operations: [
              %{
                command: "setTableCell",
                pointer: %{
                  table: "table_cell",
                  id: "#{first.id}:#{description.id}",
                  workspaceId: workspace.id
                },
                path: [],
                args: %{
                  tableId: table.id,
                  rowId: first.id,
                  fieldId: description.id,
                  value: "Updated description"
                }
              }
            ]
          }
        ]
      })

    assert %{"status" => "ok"} = json_response(mutation_conn, 200)

    assert_receive %Phoenix.Socket.Broadcast{
      event: "table_changed",
      payload: %{tableId: table_id, pageId: page_id}
    }

    assert table_id == table.id
    assert page_id == first.id
  end
end
