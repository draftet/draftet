defmodule BackendWeb.TableQueryControllerTest do
  use BackendWeb.ConnCase

  import Ecto.Query, only: [from: 2]

  alias Backend.Blocks.Block
  alias Backend.Tables.Field
  alias Backend.Workspaces.Workspace
  alias Backend.{Blocks, Repo, Tables}

  setup %{conn: conn} do
    workspace = Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "Table query workspace"}))

    %{conn: conn, user: user} =
      register_and_log_in_user(conn, %{
        workspace: workspace,
        email: "table-query@example.local"
      })

    root = Blocks.create_root_page!(workspace, user, "Root")
    table = Blocks.create_child!(root, user, %{type: :table, text: "Products"})

    title = Repo.get_by!(Field, table_id: table.id, type: :title, alive: true)

    amount =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => "Amount",
        "type" => "number",
        "rank" => "a2",
        "config" => %{"format" => "number", "precision" => 2}
      })

    description =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => "Description",
        "type" => "text",
        "rank" => "a3",
        "config" => %{}
      })

    rows =
      [
        {"Alpha", "10"},
        {"Bravo", "30"},
        {"Charlie", "20"},
        {"Delta", "40"},
        {"Echo", "50"}
      ]
      |> Enum.map(fn {name, value} ->
        row =
          Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{
            "tableId" => table.id
          })

        set_cell(workspace, user, table, row, title, name)
        set_cell(workspace, user, table, row, amount, value)
        if name == "Alpha", do: set_cell(workspace, user, table, row, description, "100% pure")
        row
      end)

    %{
      conn: conn,
      workspace: workspace,
      user: user,
      table: table,
      title: title,
      amount: amount,
      description: description,
      rows: rows
    }
  end

  test "metadata is separate from bounded row pages", %{
    conn: conn,
    table: table,
    workspace: workspace
  } do
    metadata = get(conn, ~p"/api/tables/#{table.id}") |> json_response(200)

    assert metadata["tableId"] == table.id
    assert is_list(metadata["fields"])
    refute Map.has_key?(metadata, "rows")
    refute Map.has_key?(metadata, "availableTables")

    catalog =
      get(recycle(conn), ~p"/api/workspaces/#{workspace.id}/table-catalog")
      |> json_response(200)

    assert Enum.any?(catalog["tables"], &(&1["id"] == table.id))

    first =
      post(recycle(conn), ~p"/api/tables/#{table.id}/query", %{limit: 2})
      |> json_response(200)

    assert length(first["rows"]) == 2
    assert first["page"]["limit"] == 2
    assert first["page"]["hasMore"] == true
    assert is_binary(first["page"]["nextCursor"])

    second =
      post(recycle(conn), ~p"/api/tables/#{table.id}/query", %{
        limit: 2,
        cursor: first["page"]["nextCursor"]
      })
      |> json_response(200)

    assert length(second["rows"]) == 2

    first_ids = Enum.map(first["rows"], & &1["id"])
    second_ids = Enum.map(second["rows"], & &1["id"])
    assert MapSet.disjoint?(MapSet.new(first_ids), MapSet.new(second_ids))
  end

  test "query applies nested multi-filters and deterministic multi-ordering", context do
    payload = %{
      limit: 10,
      filter: %{
        operator: "and",
        conditions: [
          %{fieldId: context.amount.id, operator: "greater_than", value: "15"},
          %{
            operator: "or",
            conditions: [
              %{fieldId: context.title.id, operator: "contains", value: "a"},
              %{fieldId: context.title.id, operator: "equals", value: "Echo"}
            ]
          }
        ]
      },
      orderBy: [
        %{fieldId: context.amount.id, direction: "desc", nulls: "last"},
        %{fieldId: context.title.id, direction: "asc", nulls: "last"}
      ]
    }

    response =
      post(context.conn, ~p"/api/tables/#{context.table.id}/query", payload)
      |> json_response(200)

    assert titles(response, context.title.id) == ["Echo", "Delta", "Bravo", "Charlie"]
    assert response["query"]["orderBy"] == stringify(payload.orderBy)
  end

  test "persisted view filters and ordering use the same query contract", context do
    view =
      Blocks.create_child!(Repo.get!(Block, context.table.id), context.user, %{
        type: :table_view,
        text: "High value",
        properties: %{
          "tableBlockId" => context.table.id,
          "viewType" => "grid",
          "fieldOrder" => [],
          "fieldVisibility" => %{},
          "filter" => %{
            "fieldId" => context.amount.id,
            "operator" => "greater_than_or_equal",
            "value" => "30"
          },
          "sort" => [
            %{
              "fieldId" => context.amount.id,
              "direction" => "asc",
              "nulls" => "last"
            }
          ]
        }
      })

    response =
      post(context.conn, ~p"/api/tables/#{context.table.id}/query", %{
        viewId: view.id,
        limit: 10
      })
      |> json_response(200)

    assert titles(response, context.title.id) == ["Bravo", "Delta", "Echo"]
  end

  test "a cursor is rejected when the query changes", context do
    first =
      post(context.conn, ~p"/api/tables/#{context.table.id}/query", %{limit: 2})
      |> json_response(200)

    response =
      post(recycle(context.conn), ~p"/api/tables/#{context.table.id}/query", %{
        limit: 2,
        cursor: first["page"]["nextCursor"],
        orderBy: [
          %{fieldId: context.amount.id, direction: "desc", nulls: "last"}
        ]
      })
      |> json_response(400)

    assert response["error"] =~ "cursor"
  end

  test "ordered keyset pages have no gaps or duplicates", context do
    [alpha, _, _, _, echo] = context.rows

    for row <- [alpha, echo],
        do: Backend.DataCase.put_cell!(context.workspace.id, nil, row.id, context.amount, nil)

    order = [
      %{fieldId: context.amount.id, direction: "desc", nulls: "last"},
      %{fieldId: context.title.id, direction: "asc", nulls: "last"}
    ]

    first =
      post(context.conn, ~p"/api/tables/#{context.table.id}/query", %{
        limit: 2,
        orderBy: order
      })
      |> json_response(200)

    second =
      post(recycle(context.conn), ~p"/api/tables/#{context.table.id}/query", %{
        limit: 2,
        cursor: first["page"]["nextCursor"],
        orderBy: order
      })
      |> json_response(200)

    third =
      post(recycle(context.conn), ~p"/api/tables/#{context.table.id}/query", %{
        limit: 2,
        cursor: second["page"]["nextCursor"],
        orderBy: order
      })
      |> json_response(200)

    assert titles(first, context.title.id) ++
             titles(second, context.title.id) ++
             titles(third, context.title.id) == ["Delta", "Bravo", "Charlie", "Alpha", "Echo"]

    assert third["page"]["hasMore"] == false
    assert third["page"]["nextCursor"] == nil
  end

  test "row-scoped refresh remains bounded and applies the active filter", context do
    [alpha, bravo | _] = context.rows

    response =
      post(context.conn, ~p"/api/tables/#{context.table.id}/query", %{
        limit: 200,
        rowIds: [alpha.id, bravo.id],
        filter: %{
          fieldId: context.amount.id,
          operator: "greater_than",
          value: "20"
        }
      })
      |> json_response(200)

    assert Enum.map(response["rows"], & &1["id"]) == [bravo.id]
    assert response["page"]["hasMore"] == false
  end

  test "query rejects an unbounded limit", context do
    response =
      post(context.conn, ~p"/api/tables/#{context.table.id}/query", %{limit: 201})
      |> json_response(400)

    assert response["error"] == "limit must be between 1 and 200"
  end

  test "text contains treats wildcard characters literally", context do
    response =
      post(context.conn, ~p"/api/tables/#{context.table.id}/query", %{
        filter: %{
          fieldId: context.description.id,
          operator: "contains",
          value: "%"
        }
      })
      |> json_response(200)

    assert titles(response, context.title.id) == ["Alpha"]
  end

  test "generic cell filters read the row's own cells", context do
    unique_id = Repo.get_by!(Field, table_id: context.table.id, type: :unique_id, alive: true)
    handler_id = "row-query-scope-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler_id,
        [:backend, :repo, :query],
        fn _event, _measurements, metadata, test_pid ->
          if is_binary(metadata.query) and
               String.contains?(metadata.query, "FROM table_rows AS row") and
               String.contains?(metadata.query, "ORDER BY row.number") do
            send(test_pid, {:row_query_sql, metadata.query})
          end
        end,
        self()
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    response =
      post(context.conn, ~p"/api/tables/#{context.table.id}/query", %{
        limit: 10,
        filter: %{
          operator: "and",
          conditions: [
            %{fieldId: context.amount.id, operator: "greater_than", value: "5"},
            %{fieldId: context.description.id, operator: "contains", value: "%"},
            %{fieldId: unique_id.id, operator: "greater_than", value: "0"}
          ]
        },
        orderBy: [%{fieldId: unique_id.id, direction: "asc", nulls: "last"}]
      })
      |> json_response(200)

    assert titles(response, context.title.id) == ["Alpha"]
    assert_receive {:row_query_sql, sql}

    assert sql =~
             ~r/\(row\.cell_values -> \$\d+::text #>> '\{\}'\)::numeric > \$\d+::text::numeric/

    assert sql =~ ~r/lower\(\(row\.cell_values ->> \$\d+::text\)\) LIKE/
    assert sql =~ "row.number > $"
    refute sql =~ "JOIN"
  end

  test "indexed filter and unique ID sort keep keyset pages correct", context do
    unique_id = Repo.get_by!(Field, table_id: context.table.id, type: :unique_id, alive: true)
    filter = %{fieldId: context.amount.id, operator: "greater_than", value: "15"}
    order = [%{fieldId: unique_id.id, direction: "desc", nulls: "last"}]

    first =
      post(context.conn, ~p"/api/tables/#{context.table.id}/query", %{
        filter: filter,
        orderBy: order,
        limit: 2
      })
      |> json_response(200)

    second =
      post(recycle(context.conn), ~p"/api/tables/#{context.table.id}/query", %{
        filter: filter,
        orderBy: order,
        limit: 2,
        cursor: first["page"]["nextCursor"]
      })
      |> json_response(200)

    assert titles(first, context.title.id) ++ titles(second, context.title.id) ==
             ["Echo", "Delta", "Charlie", "Bravo"]

    assert second["page"]["hasMore"] == false

    ranked =
      post(recycle(context.conn), ~p"/api/tables/#{context.table.id}/query", %{
        filter: filter,
        limit: 2
      })
      |> json_response(200)

    assert titles(ranked, context.title.id) == ["Bravo", "Charlie"]
    assert ranked["page"]["hasMore"] == true

    sorted =
      post(recycle(context.conn), ~p"/api/tables/#{context.table.id}/query", %{
        orderBy: order,
        limit: 2
      })
      |> json_response(200)

    assert titles(sorted, context.title.id) == ["Echo", "Delta"]
    assert sorted["page"]["hasMore"] == true
  end

  test "table settings endpoint toggles row pages and keeps queries working", context do
    ws_id = context.workspace.id
    table_id = context.table.id

    initial =
      get(context.conn, ~p"/api/workspaces/#{ws_id}/tables/#{table_id}/structure")
      |> json_response(200)

    assert initial["table"]["pagesEnabled"] == true
    assert initial["table"]["rowPages"]["pageCount"] == 5

    disabled =
      patch(recycle(context.conn), ~p"/api/workspaces/#{ws_id}/tables/#{table_id}/settings", %{
        pagesEnabled: false
      })
      |> json_response(200)

    assert disabled["table"]["pagesEnabled"] == false
    assert disabled["table"]["rowPages"]["pageCount"] == 0

    metadata =
      get(recycle(context.conn), ~p"/api/tables/#{table_id}")
      |> json_response(200)

    assert metadata["pagesEnabled"] == false

    queried =
      post(recycle(context.conn), ~p"/api/tables/#{table_id}/query", %{limit: 10})
      |> json_response(200)

    assert length(queried["rows"]) == 5

    reenabled =
      patch(recycle(context.conn), ~p"/api/workspaces/#{ws_id}/tables/#{table_id}/settings", %{
        pagesEnabled: true
      })
      |> json_response(200)

    assert reenabled["table"]["pagesEnabled"] == true
  end

  test "POST /api/tables/:table_id/groups returns accurate counts, per-group pagination, and respects restricted rows",
       context do
    select =
      Tables.create_field!(context.workspace.id, context.user.id, Ecto.UUID.generate(), %{
        "tableId" => context.table.id,
        "name" => "Stage",
        "type" => "select",
        "rank" => "a4",
        "config" => %{}
      })

    todo_opt =
      Tables.create_field_option!(context.workspace.id, context.user.id, Ecto.UUID.generate(), %{
        "tableId" => context.table.id,
        "fieldId" => select.id,
        "name" => "To do",
        "color" => "gray",
        "rank" => "a1"
      })

    _in_progress_opt =
      Tables.create_field_option!(context.workspace.id, context.user.id, Ecto.UUID.generate(), %{
        "tableId" => context.table.id,
        "fieldId" => select.id,
        "name" => "In progress",
        "color" => "blue",
        "rank" => "a2"
      })

    done_opt =
      Tables.create_field_option!(context.workspace.id, context.user.id, Ecto.UUID.generate(), %{
        "tableId" => context.table.id,
        "fieldId" => select.id,
        "name" => "Done",
        "color" => "green",
        "rank" => "a3"
      })

    [r1, r2, r3, r4, r5] = context.rows

    set_cell(context.workspace, context.user, context.table, r1, select, todo_opt.id)
    set_cell(context.workspace, context.user, context.table, r2, select, todo_opt.id)
    set_cell(context.workspace, context.user, context.table, r3, select, todo_opt.id)
    set_cell(context.workspace, context.user, context.table, r4, select, done_opt.id)
    set_cell(context.workspace, context.user, context.table, r5, select, nil)

    # Query with perGroupLimit = 2 so todo_opt paginates while still reporting totalCount = 3
    grouped =
      post(context.conn, ~p"/api/tables/#{context.table.id}/groups", %{
        groupByFieldId: select.id,
        perGroupLimit: 2,
        orderBy: [%{fieldId: context.title.id, direction: "asc", nulls: "last"}]
      })
      |> json_response(200)

    assert grouped["groupByFieldId"] == select.id
    todo_group = Enum.find(grouped["groups"], &(&1["key"] == todo_opt.id))
    done_group = Enum.find(grouped["groups"], &(&1["key"] == done_opt.id))
    none_group = Enum.find(grouped["groups"], &(&1["key"] == "__none__"))

    assert todo_group["totalCount"] == 3
    assert length(todo_group["rows"]) == 2
    assert todo_group["page"]["hasMore"] == true
    assert is_binary(todo_group["page"]["nextCursor"])
    assert done_group["totalCount"] == 1
    assert none_group["totalCount"] == 1

    # Load next page for todo_group using its returned filter + nextCursor
    next_page =
      post(recycle(context.conn), ~p"/api/tables/#{context.table.id}/query", %{
        filter: todo_group["filter"],
        orderBy: [%{fieldId: context.title.id, direction: "asc", nulls: "last"}],
        limit: 2,
        cursor: todo_group["page"]["nextCursor"]
      })
      |> json_response(200)

    assert length(next_page["rows"]) == 1
    assert next_page["page"]["hasMore"] == false

    # Hide empty groups excludes the in_progress option with 0 rows
    hidden =
      post(recycle(context.conn), ~p"/api/tables/#{context.table.id}/groups", %{
        groupByFieldId: select.id,
        hideEmptyGroups: true
      })
      |> json_response(200)

    assert Enum.all?(hidden["groups"], &(&1["totalCount"] > 0))
    assert length(hidden["groups"]) == 3

    # Restricted row is excluded from both counts and rows for another workspace member
    {:ok, _} =
      Backend.Permissions.update_resource(context.user, Repo.get!(Block, r1.id), %{
        permission_mode: "restricted"
      })

    %{conn: member_conn} =
      register_and_log_in_user(build_conn(), %{
        workspace: context.workspace,
        role: "member",
        email: "group-member@example.local"
      })

    member_grouped =
      post(member_conn, ~p"/api/tables/#{context.table.id}/groups", %{
        groupByFieldId: select.id,
        perGroupLimit: 10
      })
      |> json_response(200)

    member_todo = Enum.find(member_grouped["groups"], &(&1["key"] == todo_opt.id))
    assert member_todo["totalCount"] == 2
    refute Enum.any?(member_todo["rows"], &(&1["id"] == r1.id))
  end

  test "table view properties accept columnWidths, wrapCells, and frozenColumns", context do
    assert {:ok, props} =
             Backend.Blocks.Properties.normalize(:table_view, %{
               "tableBlockId" => context.table.id,
               "columnWidths" => %{context.title.id => 260, context.amount.id => 120},
               "wrapCells" => true,
               "frozenColumns" => 2
             })

    assert props["columnWidths"] == %{context.title.id => 260, context.amount.id => 120}
    assert props["wrapCells"] == true
    assert props["frozenColumns"] == 2

    assert {:error, _} =
             Backend.Blocks.Properties.normalize(:table_view, %{
               "tableBlockId" => context.table.id,
               "columnWidths" => %{context.title.id => 40}
             })

    assert {:error, _} =
             Backend.Blocks.Properties.normalize(:table_view, %{
               "tableBlockId" => context.table.id,
               "frozenColumns" => 9
             })
  end

  defp set_cell(workspace, user, table, row, field, value) do
    Tables.set_cell!(workspace.id, user.id, %{
      "tableId" => table.id,
      "rowId" => row.id,
      "fieldId" => field.id,
      "value" => value
    })
  end

  defp titles(response, title_field_id) do
    values = Map.new(response["values"], &{{&1["rowId"], &1["fieldId"]}, &1["value"]})
    Enum.map(response["rows"], &Map.fetch!(values, {&1["id"], title_field_id}))
  end

  defp stringify(value), do: Jason.decode!(Jason.encode!(value))
end
