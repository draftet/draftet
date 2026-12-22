defmodule BackendWeb.TaskControllerTest do
  use BackendWeb.ConnCase

  alias Backend.{Blocks, Repo, Tables, Tasks}
  alias Backend.Tables.Field
  alias Backend.Tasks.TaskSource

  test "GET /api/tasks requires authentication", %{conn: conn} do
    conn = get(conn, ~p"/api/tasks?workspaceId=#{Ecto.UUID.generate()}")
    assert %{"error" => "authentication required"} = json_response(conn, 401)
  end

  test "GET /api/tasks returns task sources for an accessible workspace", %{conn: conn} do
    %{conn: conn, user: user, workspace: workspace} = register_and_log_in_user(conn)

    response = get(conn, ~p"/api/tasks?workspaceId=#{workspace.id}") |> json_response(200)

    assert %{
             "access" => %{"capabilitySchema" => 1, "resources" => %{}},
             "availableSources" => [],
             "nextCursor" => nil,
             "sources" => [],
             "tasks" => []
           } = response

    assert_raise ArgumentError, "invalid task filter", fn ->
      Tasks.serialize_workspace(workspace.id, user.id, %{"filter" => "invalid"})
    end
  end

  test "GET /api/tasks rejects an inaccessible workspace", %{conn: conn} do
    %{conn: conn} = register_and_log_in_user(conn)
    %{workspace: other_workspace} = register_and_log_in_user(build_conn())

    response = get(conn, ~p"/api/tasks?workspaceId=#{other_workspace.id}") |> json_response(403)
    assert response["error"] == "workspace access denied"
  end

  test "task sources are created through POST /api/transactions and returned by the task API", %{
    conn: conn
  } do
    %{conn: conn, user: user, workspace: workspace} = register_and_log_in_user(conn)
    root = Blocks.create_root_page!(workspace, user, "Root")
    table = Blocks.create_child!(root, user, %{type: :table, text: "Tasks"})
    Tables.ensure_required_fields!(workspace.id, user.id, table.id)

    status =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => "Status",
        "type" => "status",
        "rank" => "a1",
        "config" => %{}
      })

    assignee =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => "Assignee",
        "type" => "person",
        "rank" => "a2",
        "config" => %{}
      })

    source_id = Ecto.UUID.generate()

    mutation =
      request(conn, "transactions:submit", %{
        requestId: Ecto.UUID.generate(),
        workspaceId: workspace.id,
        deviceId: "task-source-test-device",
        transactions: [
          %{
            clientTransactionId: Ecto.UUID.generate(),
            clientCreatedAt: "2026-09-05T12:00:00Z",
            operations: [
              %{
                command: "createTaskSource",
                pointer: %{table: "task_source", id: source_id, workspaceId: workspace.id},
                path: [],
                args: %{
                  tableId: table.id,
                  statusFieldId: status.id,
                  assigneeFieldId: assignee.id,
                  dueDateFieldId: nil
                }
              }
            ]
          }
        ]
      })

    assert %{"status" => "ok"} = json_response(mutation, 200)

    response =
      get(recycle(conn), ~p"/api/tasks?workspaceId=#{workspace.id}") |> json_response(200)

    assert [%{"id" => ^source_id, "tableId" => table_id}] = response["sources"]
    assert table_id == table.id
    assert String.starts_with?(response["access"]["resources"][table.id], "0x")
    assert Repo.aggregate(Backend.Tasks.TaskSource, :count) == 1
  end

  test "table conversion creates its fields and task source in one transaction", %{conn: conn} do
    %{conn: conn, user: user, workspace: workspace} = register_and_log_in_user(conn)
    root = Blocks.create_root_page!(workspace, user, "Root")
    table = Blocks.create_child!(root, user, %{type: :table, text: "Tasks"})
    Tables.ensure_required_fields!(workspace.id, user.id, table.id)
    table_id = table.id

    status_id = Ecto.UUID.generate()
    assignee_id = Ecto.UUID.generate()
    due_date_id = Ecto.UUID.generate()
    source_id = Ecto.UUID.generate()

    operations = [
      create_field_operation(workspace.id, table.id, status_id, "Status", "status", "a1", %{}),
      create_field_operation(
        workspace.id,
        table.id,
        assignee_id,
        "Assignee",
        "person",
        "a2",
        %{cardinality: "many"}
      ),
      create_field_operation(
        workspace.id,
        table.id,
        due_date_id,
        "Due date",
        "datetime",
        "a3",
        %{dateFormat: "iso", includeTime: false}
      ),
      %{
        command: "createTaskSource",
        pointer: %{table: "task_source", id: source_id, workspaceId: workspace.id},
        path: [],
        args: %{
          tableId: table.id,
          statusFieldId: status_id,
          assigneeFieldId: assignee_id,
          dueDateFieldId: due_date_id
        }
      }
    ]

    response =
      request(conn, "transactions:submit", %{
        requestId: Ecto.UUID.generate(),
        workspaceId: workspace.id,
        deviceId: "table-conversion-test-device",
        transactions: [
          %{
            clientTransactionId: Ecto.UUID.generate(),
            clientCreatedAt: "2026-09-05T12:00:00Z",
            operations: operations
          }
        ]
      })

    assert %{"status" => "ok"} = json_response(response, 200)
    assert %Field{type: :status, table_id: ^table_id} = Repo.get!(Field, status_id)
    assert %Field{type: :person, table_id: ^table_id} = Repo.get!(Field, assignee_id)
    assert %Field{type: :datetime, table_id: ^table_id} = Repo.get!(Field, due_date_id)

    assert %TaskSource{
             table_id: ^table_id,
             status_field_id: ^status_id,
             assignee_field_id: ^assignee_id,
             due_date_field_id: ^due_date_id,
             alive: true
           } = Repo.get!(TaskSource, source_id)

    settings = get(recycle(conn), ~p"/api/sync/table/#{table.id}") |> json_response(200)

    assert settings["tableId"] == table.id
    assert settings["taskSource"]["id"] == source_id

    field_ids = MapSet.new(settings["fields"], & &1["id"])
    assert MapSet.subset?(MapSet.new([status_id, assignee_id, due_date_id]), field_ids)
  end

  test "GET /api/tasks/:id/subtasks returns ancestors, nested sub-tasks, and progress", %{
    conn: conn
  } do
    %{conn: conn, user: user, workspace: workspace} = register_and_log_in_user(conn)
    root = Blocks.create_root_page!(workspace, user, "Root")
    table = Blocks.create_child!(root, user, %{type: :table, text: "Sprint Tasks"})
    title_field = Tables.ensure_required_fields!(workspace.id, user.id, table.id)

    status_id = Ecto.UUID.generate()
    assignee_id = Ecto.UUID.generate()
    subtasks_id = Ecto.UUID.generate()
    parent_id = Ecto.UUID.generate()
    source_id = Ecto.UUID.generate()

    submit_resp =
      request(conn, "transactions:submit", %{
        requestId: Ecto.UUID.generate(),
        workspaceId: workspace.id,
        deviceId: "subtask-http-test",
        transactions: [
          %{
            clientTransactionId: Ecto.UUID.generate(),
            clientCreatedAt: "2026-12-20T12:00:00Z",
            operations: [
              create_field_operation(workspace.id, table.id, status_id, "Status", "status", "a1", %{}),
              create_field_operation(
                workspace.id,
                table.id,
                assignee_id,
                "Assignee",
                "person",
                "a2",
                %{cardinality: "many"}
              ),
              create_field_operation(
                workspace.id,
                table.id,
                subtasks_id,
                "Sub-tasks",
                "relation",
                "a3",
                %{targetTableId: table.id, cardinality: "many"}
              ),
              create_field_operation(
                workspace.id,
                table.id,
                parent_id,
                "Parent task",
                "relation",
                "a4",
                %{targetTableId: table.id, cardinality: "one", twoWayFieldId: subtasks_id}
              ),
              %{
                command: "createTaskSource",
                pointer: %{table: "task_source", id: source_id, workspaceId: workspace.id},
                path: [],
                args: %{
                  tableId: table.id,
                  statusFieldId: status_id,
                  assigneeFieldId: assignee_id,
                  dueDateFieldId: nil,
                  parentFieldId: parent_id
                }
              }
            ]
          }
        ]
      })

    assert %{"status" => "ok"} = json_response(submit_resp, 200)

    parent_row =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => table.id})

    child_row =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => table.id})

    Tables.set_cell!(workspace.id, user.id, %{
      "tableId" => table.id,
      "rowId" => parent_row.id,
      "fieldId" => title_field.id,
      "value" => "Parent Epic"
    })

    Tables.set_cell!(workspace.id, user.id, %{
      "tableId" => table.id,
      "rowId" => child_row.id,
      "fieldId" => title_field.id,
      "value" => "Child Step"
    })

    Tables.set_cell!(workspace.id, user.id, %{
      "tableId" => table.id,
      "rowId" => child_row.id,
      "fieldId" => parent_id,
      "value" => [parent_row.id]
    })

    resp =
      get(recycle(conn), ~p"/api/tasks/#{parent_row.id}/subtasks?workspaceId=#{workspace.id}")
      |> json_response(200)

    assert resp["taskId"] == parent_row.id
    assert resp["ancestors"] == []
    assert resp["progress"] == %{"total" => 1, "completed" => 0}
    assert [%{"id" => child_id, "title" => "Child Step"}] = resp["subtasks"]
    assert child_id == child_row.id

    child_resp =
      get(recycle(conn), ~p"/api/tasks/#{child_row.id}/subtasks?workspaceId=#{workspace.id}")
      |> json_response(200)

    assert child_resp["ancestors"] == [%{"id" => parent_row.id, "title" => "Parent Epic"}]
    assert child_resp["subtasks"] == []
  end

  test "per-user custom task views are seeded on user creation and support CRUD, reorder, board, and filters",
       %{conn: conn} do
    %{conn: conn, user: owner, workspace: workspace} = register_and_log_in_user(conn)

    %{conn: member_conn, user: member} =
      register_and_log_in_user(build_conn(), %{
        workspace: workspace,
        role: "member",
        name: "Teammate",
        email: "teammate-views@example.com"
      })

    # Starter views are automatically seeded for every new user (no hardcoded built-ins)
    initial = get(conn, ~p"/api/tasks?workspaceId=#{workspace.id}") |> json_response(200)
    names = Enum.map(initial["views"], & &1["name"])
    assert names == ["All", "Assigned to me", "Board", "Overdue", "Completed"]
    assert Enum.find(initial["views"], &(&1["name"] == "Board"))["layout"] == "board"
    assert initial["activeViewId"] == hd(initial["views"])["id"]

    # Create a task table + tasks to verify custom view filtering & sorting
    root = Blocks.create_root_page!(workspace, owner, "Root")
    table = Blocks.create_child!(root, owner, %{type: :table, text: "Engineering"})
    title_field = Tables.ensure_required_fields!(workspace.id, owner.id, table.id)

    status =
      Tables.create_field!(workspace.id, owner.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => "Status",
        "type" => "status",
        "rank" => "a1",
        "config" => %{}
      })
      |> Repo.preload(:options)

    assignee =
      Tables.create_field!(workspace.id, owner.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => "Assignee",
        "type" => "person",
        "rank" => "a2",
        "config" => %{"cardinality" => "many"}
      })

    due =
      Tables.create_field!(workspace.id, owner.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => "Due",
        "type" => "datetime",
        "rank" => "a3",
        "config" => %{}
      })

    source =
      Tasks.create_source!(workspace.id, owner.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "statusFieldId" => status.id,
        "assigneeFieldId" => assignee.id,
        "dueDateFieldId" => due.id
      })

    row_a = Tables.create_row!(workspace.id, owner.id, Ecto.UUID.generate(), %{"tableId" => table.id})
    row_b = Tables.create_row!(workspace.id, owner.id, Ecto.UUID.generate(), %{"tableId" => table.id})

    Tables.set_cell!(workspace.id, owner.id, %{
      "tableId" => table.id,
      "rowId" => row_a.id,
      "fieldId" => title_field.id,
      "value" => "Alpha bug"
    })

    Tables.set_cell!(workspace.id, owner.id, %{
      "tableId" => table.id,
      "rowId" => row_b.id,
      "fieldId" => title_field.id,
      "value" => "Zeta task"
    })

    Tables.set_cell!(workspace.id, owner.id, %{
      "tableId" => table.id,
      "rowId" => row_a.id,
      "fieldId" => assignee.id,
      "value" => [member.id]
    })

    # Owner creates a custom Board view filtered to specific assignee `member` and specific source
    created =
      post(recycle(conn), ~p"/api/tasks/views", %{
        "workspaceId" => workspace.id,
        "name" => "Teammate Board",
        "layout" => "board",
        "config" => %{
          "sourceIds" => [source.id],
          "assignee" => "specific",
          "assigneeIds" => [member.id],
          "subtasks" => "flat",
          "sortBy" => "title",
          "sortDir" => "asc"
        }
      })
      |> json_response(201)

    custom_id = created["view"]["id"]
    assert created["view"]["layout"] == "board"

    # Querying that view returns ONLY row_a
    queried =
      get(recycle(conn), ~p"/api/tasks?workspaceId=#{workspace.id}&viewId=#{custom_id}")
      |> json_response(200)

    assert queried["activeViewId"] == custom_id
    assert Enum.map(queried["tasks"], & &1["id"]) == [row_a.id]

    # Per-user isolation: member cannot see, edit, or delete owner's custom view
    member_views =
      get(member_conn, ~p"/api/tasks?workspaceId=#{workspace.id}") |> json_response(200)

    refute Enum.any?(member_views["views"], &(&1["id"] == custom_id))

    assert patch(recycle(member_conn), ~p"/api/tasks/views/#{custom_id}", %{
             "workspaceId" => workspace.id,
             "name" => "Hacked"
           })
           |> json_response(404)

    assert delete(
             recycle(member_conn),
             ~p"/api/tasks/views/#{custom_id}?workspaceId=#{workspace.id}"
           )
           |> json_response(404)

    # Owner updates, reorders, and deletes views (including starter views!)
    updated =
      patch(recycle(conn), ~p"/api/tasks/views/#{custom_id}", %{
        "workspaceId" => workspace.id,
        "name" => "Renamed Board"
      })
      |> json_response(200)

    assert updated["view"]["name"] == "Renamed Board"

    reordered =
      put(recycle(conn), ~p"/api/tasks/views/reorder", %{
        "workspaceId" => workspace.id,
        "viewIds" => [custom_id]
      })
      |> json_response(200)

    assert hd(reordered["views"])["id"] == custom_id

    first_starter_id = hd(initial["views"])["id"]

    assert delete(
             recycle(conn),
             ~p"/api/tasks/views/#{first_starter_id}?workspaceId=#{workspace.id}"
           )
           |> json_response(200)

    after_delete =
      get(recycle(conn), ~p"/api/tasks?workspaceId=#{workspace.id}") |> json_response(200)

    refute Enum.any?(after_delete["views"], &(&1["id"] == first_starter_id))
  end

  defp create_field_operation(workspace_id, table_id, field_id, name, type, rank, config) do
    %{
      command: "createTableField",
      pointer: %{table: "table_field", id: field_id, workspaceId: workspace_id},
      path: [],
      args: %{tableId: table_id, name: name, type: type, rank: rank, config: config}
    }
  end
end
