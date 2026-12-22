defmodule BackendWeb.Requests.TransactionsTest do
  use BackendWeb.ConnCase

  import Ecto.Query

  alias Backend.Blocks
  alias Backend.Events.Event
  alias Backend.Blocks.Block
  alias Backend.Operations.Transaction
  alias Backend.Repo
  alias Backend.Tables.Field
  alias Backend.TextCrdt
  alias Backend.Workspaces.Workspace

  test "transactions:submit requires authentication", %{conn: conn} do
    conn = request(conn, "transactions:submit", %{})

    assert %{"status" => "error", "error" => "authentication required"} =
             json_response(conn, 401)
  end

  test "transactions:submit requires client idempotency metadata", %{conn: conn} do
    workspace = Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "Metadata Workspace"}))

    %{conn: conn} =
      register_and_log_in_user(conn, %{
        workspace: workspace,
        email: "transaction-metadata@example.local"
      })

    payload = %{
      requestId: Ecto.UUID.generate(),
      workspaceId: workspace.id,
      transactions: [
        %{
          clientTransactionId: Ecto.UUID.generate(),
          clientCreatedAt: "2026-08-24T16:00:00Z",
          operations: []
        }
      ]
    }

    conn = request(conn, "transactions:submit", payload)

    assert %{"status" => "error", "error" => "missing required field deviceId"} =
             json_response(conn, 400)

    conn =
      request(
        recycle(conn),
        "transactions:submit",
        Map.merge(payload, %{
          deviceId: "metadata-device",
          transactions: [%{clientCreatedAt: "2026-08-24T16:00:00Z", operations: []}]
        })
      )

    assert %{"status" => "error", "error" => "missing required field clientTransactionId"} =
             json_response(conn, 400)

    assert Repo.aggregate(Transaction, :count) == 0
  end

  test "title updates don't change the sidebar sections", %{conn: conn} do
    workspace = Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "Rename Workspace"}))

    %{conn: conn, user: user} =
      register_and_log_in_user(conn, %{
        workspace: workspace,
        email: "rename-sidebar@example.local"
      })

    root = Blocks.create_root_page!(workspace, user, "Original")

    conn =
      request(conn, "transactions:submit", %{
        requestId: Ecto.UUID.generate(),
        workspaceId: workspace.id,
        deviceId: "rename-sidebar-device",
        transactions: [
          %{
            clientTransactionId: Ecto.UUID.generate(),
            clientCreatedAt: "2026-09-17T08:00:00Z",
            operations: [
              %{
                command: "textUpdate",
                pointer: %{table: "block", id: root.id, workspaceId: workspace.id},
                path: [],
                args: %{update: text_update("Renamed", text_state(root))}
              }
            ]
          }
        ]
      })

    assert %{"status" => "ok"} = json_response(conn, 200)

    # The title comes with the structure (`Backend.PageSync`).
    assert %{type: "transaction.committed", data: %{"sectionsChanged" => false}} =
             latest_event(workspace.id)
  end

  test "concurrent text updates to the same block merge", %{conn: conn} do
    workspace = Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "Merge Workspace"}))

    %{conn: conn, user: user} =
      register_and_log_in_user(conn, %{workspace: workspace, email: "text-merge@example.local"})

    root = Blocks.create_root_page!(workspace, user, "Hello")
    base = text_state(root)

    for text <- ["Hello world", "Oh Hello"] do
      conn =
        request(conn, "transactions:submit", text_update_payload(workspace, root, text, base))

      assert %{"status" => "ok"} = json_response(conn, 200)
    end

    block = Repo.get!(Block, root.id)
    assert block.text == "Oh Hello world"
    assert block.text_spans == [%{"insert" => "Oh Hello world"}]
  end

  test "text updates are delivered live with the change", %{conn: conn} do
    workspace = Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "Live Text Workspace"}))

    %{conn: conn, user: user} =
      register_and_log_in_user(conn, %{workspace: workspace, email: "text-live@example.local"})

    root = Blocks.create_root_page!(workspace, user, "Hello")
    payload = text_update_payload(workspace, root, "Hello world", text_state(root))
    [%{operations: [%{args: %{update: update}}]}] = payload.transactions
    BackendWeb.Endpoint.subscribe("page:#{root.id}")

    conn = request(conn, "transactions:submit", payload)
    assert %{"status" => "ok"} = json_response(conn, 200)

    root_id = root.id

    assert_receive %Phoenix.Socket.Broadcast{
      event: "blocks_changed",
      payload: %{textUpdates: [%{blockId: ^root_id, update: ^update}]}
    }

    event = latest_event(workspace.id)

    assert {:deliver,
            %{
              type: "page.changed",
              data: %{textOnly: true, textUpdates: [%{blockId: ^root_id, update: ^update}]}
            }} = Backend.WorkspaceDelivery.Projector.project(event, user)
  end

  test "rejected text updates leave the block unchanged", %{conn: conn} do
    workspace = Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "Reject Workspace"}))

    %{conn: conn, user: user} =
      register_and_log_in_user(conn, %{workspace: workspace, email: "text-reject@example.local"})

    root = Blocks.create_root_page!(workspace, user, "Kept")
    payload = text_update_payload(workspace, root, "Ignored", nil)
    [transaction] = payload.transactions
    [operation] = transaction.operations
    operation = put_in(operation.args.update, Base.encode64("not a loro update"))
    payload = %{payload | transactions: [%{transaction | operations: [operation]}]}

    conn = request(conn, "transactions:submit", payload)

    assert %{"code" => "text_update_rejected", "reason" => "invalid", "blockId" => block_id} =
             json_response(conn, 409)

    assert block_id == root.id
    assert Repo.get!(Block, root.id).text == "Kept"
  end

  test "transactions:submit applies and records operations", %{conn: conn} do
    workspace =
      Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "API Workspace"}))

    %{conn: conn, user: user} =
      register_and_log_in_user(conn, %{workspace: workspace, email: "api@example.local"})

    root_id = Ecto.UUID.generate()
    child_id = Ecto.UUID.generate()
    request_id = Ecto.UUID.generate()
    space_id = Backend.Permissions.first_shared_space!(workspace.id).id

    payload = %{
      requestId: request_id,
      workspaceId: workspace.id,
      actorId: user.id,
      deviceId: "device-api",
      transactions: [
        %{
          clientTransactionId: Ecto.UUID.generate(),
          clientCreatedAt: "2026-08-24T16:00:00Z",
          clientCommitTimeMs: 1_786_885_947_793,
          operations: [
            %{
              command: "set",
              pointer: %{table: "block", id: root_id, workspaceId: workspace.id},
              path: [],
              args: %{
                id: root_id,
                type: "page",
                space_id: space_id,
                alive: true,
                children: [],
                properties: %{}
              }
            },
            %{
              command: "set",
              pointer: %{table: "block", id: child_id, workspaceId: workspace.id},
              path: [],
              args: %{
                id: child_id,
                type: "text",
                space_id: space_id,
                alive: true,
                children: [],
                properties: %{}
              }
            },
            %{
              command: "setParent",
              pointer: %{table: "block", id: child_id, workspaceId: workspace.id},
              path: [],
              args: %{parentId: root_id}
            },
            %{
              command: "textUpdate",
              pointer: %{table: "block", id: root_id, workspaceId: workspace.id},
              path: [],
              args: %{update: text_update("Hi")}
            },
            %{
              command: "listAfter",
              pointer: %{table: "block", id: root_id, workspaceId: workspace.id},
              path: ["children"],
              args: %{id: child_id}
            }
          ]
        }
      ]
    }

    conn = request(conn, "transactions:submit", payload)

    assert %{"status" => "ok", "transactions" => [transaction]} = json_response(conn, 200)
    assert transaction["requestId"] == request_id
    assert length(transaction["operations"]) == 5

    assert Repo.get!(Block, root_id).children == [child_id]
    assert Repo.get!(Block, root_id).text == "Hi"
    assert Repo.get!(Block, child_id).parent_id == root_id
    assert Repo.aggregate(Transaction, :count) == 1

    assert %{type: "transaction.committed", data: %{"blockIds" => block_ids}} =
             latest_event(workspace.id)

    assert MapSet.new(block_ids) == MapSet.new([root_id, child_id])
  end

  test "transactions:submit deduplicates client transaction retries", %{conn: conn} do
    workspace =
      Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "Retry Workspace"}))

    %{conn: conn, user: user, token: token} =
      register_and_log_in_user(conn, %{workspace: workspace, email: "retry@example.local"})

    block_id = Ecto.UUID.generate()
    client_transaction_id = Ecto.UUID.generate()
    space_id = Backend.Permissions.first_shared_space!(workspace.id).id

    payload = %{
      requestId: Ecto.UUID.generate(),
      workspaceId: workspace.id,
      actorId: user.id,
      deviceId: "device-a",
      transactions: [
        %{
          clientTransactionId: client_transaction_id,
          clientCreatedAt: "2026-08-17T15:00:00Z",
          operations: [
            %{
              command: "set",
              pointer: %{table: "block", id: block_id, workspaceId: workspace.id},
              path: [],
              args: %{
                id: block_id,
                type: "text",
                space_id: space_id,
                alive: true,
                children: [],
                properties: %{}
              }
            }
          ]
        }
      ]
    }

    first = request(conn, "transactions:submit", payload)

    second =
      build_conn()
      |> put_req_header("authorization", "Bearer #{token}")
      |> request("transactions:submit", payload)

    assert %{"transactions" => [first_transaction]} = json_response(first, 200)
    assert %{"transactions" => [second_transaction]} = json_response(second, 200)
    assert first_transaction["id"] == second_transaction["id"]
    assert first_transaction["clientTransactionId"] == client_transaction_id
    assert first_transaction["deviceId"] == "device-a"
    assert first_transaction["clientCreatedAt"] == "2026-08-17T15:00:00.000000Z"

    stored = Repo.get!(Transaction, first_transaction["id"])
    assert stored.device_id == "device-a"
    assert stored.client_transaction_id == client_transaction_id
    assert DateTime.to_iso8601(stored.client_created_at) == "2026-08-17T15:00:00.000000Z"
    assert Repo.aggregate(Transaction, :count) == 1
  end

  test "transactions:submit rejects invalid block properties", %{conn: conn} do
    workspace =
      Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "Invalid Properties Workspace"}))

    %{conn: conn, user: user} =
      register_and_log_in_user(conn, %{workspace: workspace, email: "invalid-props@example.local"})

    block_id = Ecto.UUID.generate()
    space_id = Backend.Permissions.first_shared_space!(workspace.id).id

    conn =
      request(conn, "transactions:submit", %{
        requestId: Ecto.UUID.generate(),
        workspaceId: workspace.id,
        actorId: user.id,
        transactions: [
          %{
            clientCommitTimeMs: 1_786_885_947_793,
            operations: [
              %{
                command: "set",
                pointer: %{table: "block", id: block_id, workspaceId: workspace.id},
                path: [],
                args: %{
                  id: block_id,
                  type: "todo",
                  space_id: space_id,
                  alive: true,
                  children: [],
                  properties: %{checked: "nope"}
                }
              }
            ]
          }
        ]
      })

    assert %{"status" => "error"} = json_response(conn, 400)
    refute Repo.get(Block, block_id)
  end

  test "transactions:submit applies sidebar operations", %{conn: conn} do
    workspace =
      Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "Sidebar Transaction Workspace"}))

    %{conn: conn, user: user} =
      register_and_log_in_user(conn, %{workspace: workspace, email: "sidebar-tx@example.local"})

    personal_space = Backend.Permissions.ensure_personal_space!(workspace, user.id)
    page_id = Ecto.UUID.generate()
    item_id = Ecto.UUID.generate()

    payload = %{
      requestId: Ecto.UUID.generate(),
      workspaceId: workspace.id,
      deviceId: "device-sidebar",
      transactions: [
        %{
          clientTransactionId: Ecto.UUID.generate(),
          clientCreatedAt: "2026-08-19T10:00:00Z",
          operations: [
            %{
              command: "set",
              pointer: %{table: "block", id: page_id, workspaceId: workspace.id},
              path: [],
              args: %{
                id: page_id,
                type: "page",
                space_id: personal_space.id,
                alive: true,
                children: [],
                properties: %{}
              }
            },
            %{
              command: "textUpdate",
              pointer: %{table: "block", id: page_id, workspaceId: workspace.id},
              path: [],
              args: %{update: text_update("Sidebar Page")}
            },
            %{
              command: "sidebarAddPrivatePage",
              pointer: %{table: "sidebar", id: workspace.id, workspaceId: workspace.id},
              path: [],
              args: %{itemId: item_id, pageBlockId: page_id, rank: "a1"}
            }
          ]
        }
      ]
    }

    conn = request(conn, "transactions:submit", payload)
    assert %{"status" => "ok"} = json_response(conn, 200)

    sidebar = get(conn, ~p"/api/sidebar", %{workspaceId: workspace.id})

    private =
      sidebar
      |> json_response(200)
      |> Map.fetch!("sections")
      |> Enum.find(&(&1["kind"] == "private"))

    assert %{
             "items" => [
               %{
                 "id" => ^item_id,
                 "pageBlockId" => ^page_id,
                 "page" => %{"text" => "Sidebar Page"}
               }
             ]
           } = private
  end

  test "transactions:submit records last opened pages", %{conn: conn} do
    workspace =
      Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "Recent Workspace"}))

    %{conn: conn, user: user} =
      register_and_log_in_user(conn, %{workspace: workspace, email: "recent@example.local"})

    page = Blocks.create_root_page!(workspace, user, "Recent Page")

    payload = %{
      requestId: Ecto.UUID.generate(),
      workspaceId: workspace.id,
      deviceId: "device-recent",
      transactions: [
        %{
          clientTransactionId: Ecto.UUID.generate(),
          clientCreatedAt: "2026-08-19T11:00:00Z",
          operations: [
            %{
              command: "pageOpened",
              pointer: %{table: "block", id: page.id, workspaceId: workspace.id},
              path: [],
              args: %{openedAt: "2026-08-19T11:00:00Z", deviceId: "device-recent"}
            }
          ]
        }
      ]
    }

    conn = request(conn, "transactions:submit", payload)
    assert %{"status" => "ok"} = json_response(conn, 200)

    sidebar = get(conn, ~p"/api/sidebar", %{workspaceId: workspace.id})
    sections = json_response(sidebar, 200)["sections"]
    recent = Enum.find(sections, &(&1["kind"] == "recent"))

    assert %{
             "title" => "Last opened",
             "items" => [
               %{
                 "pageBlockId" => page_id,
                 "page" => %{"text" => "Recent Page"}
               }
             ]
           } = recent

    assert page_id == page.id
  end

  test "transactions:submit records last opened table blocks", %{conn: conn} do
    workspace =
      Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "Recent Table Workspace"}))

    %{conn: conn, user: user} =
      register_and_log_in_user(conn, %{workspace: workspace, email: "recent-db@example.local"})

    table =
      Repo.insert!(
        Block.system_changeset(
          %Block{},
          Map.merge(TextCrdt.put_plain_text("Deals"), %{
            workspace_id: workspace.id,
            space_id: Backend.Permissions.ensure_personal_space!(workspace, user.id).id,
            type: :table,
            alive: true,
            children: [],
            properties: %{},
            created_by: user.id,
            updated_by: user.id
          })
        )
      )

    Backend.Tables.ensure_required_fields!(workspace.id, user.id, table.id)

    item_id = Ecto.UUID.generate()

    conn =
      request(conn, "transactions:submit", %{
        requestId: Ecto.UUID.generate(),
        workspaceId: workspace.id,
        deviceId: "device-recent-db",
        transactions: [
          %{
            clientTransactionId: Ecto.UUID.generate(),
            clientCreatedAt: "2026-08-22T11:00:00Z",
            operations: [
              %{
                command: "sidebarAddPrivatePage",
                pointer: %{table: "sidebar", id: workspace.id, workspaceId: workspace.id},
                path: [],
                args: %{itemId: item_id, pageBlockId: table.id, rank: "a1"}
              },
              %{
                command: "pageOpened",
                pointer: %{table: "block", id: table.id, workspaceId: workspace.id},
                path: [],
                args: %{openedAt: "2026-08-22T11:00:00Z"}
              }
            ]
          }
        ]
      })

    assert %{"status" => "ok"} = json_response(conn, 200)

    sidebar = get(conn, ~p"/api/sidebar", %{workspaceId: workspace.id})
    sections = json_response(sidebar, 200)["sections"]
    private = Enum.find(sections, &(&1["kind"] == "private"))
    recent = Enum.find(sections, &(&1["kind"] == "recent"))

    assert [%{"pageBlockId" => table_id, "page" => %{"type" => "table"}}] =
             private["items"]

    assert table_id == table.id
    assert [%{"pageBlockId" => table_id, "page" => %{"type" => "table"}}] = recent["items"]
    assert table_id == table.id
  end

  test "transactions:submit allows read-only pageOpened for viewers", %{conn: conn} do
    workspace =
      Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "Guest Recent Workspace"}))

    %{conn: conn, user: user} =
      register_and_log_in_user(conn, %{
        workspace: workspace,
        email: "guest-recent@example.local",
        role: "member"
      })

    page = Blocks.create_root_page!(workspace, user, "Guest Recent Page")

    conn =
      request(conn, "transactions:submit", %{
        requestId: Ecto.UUID.generate(),
        workspaceId: workspace.id,
        deviceId: "device-guest-recent",
        transactions: [
          %{
            clientTransactionId: Ecto.UUID.generate(),
            clientCreatedAt: "2026-08-19T12:00:00Z",
            operations: [
              %{
                command: "pageOpened",
                pointer: %{table: "block", id: page.id, workspaceId: workspace.id},
                path: [],
                args: %{openedAt: "2026-08-19T12:00:00Z"}
              }
            ]
          }
        ]
      })

    assert %{"status" => "ok"} = json_response(conn, 200)
  end

  test "transactions:submit describes the capability required by a forbidden operation", %{
    conn: conn
  } do
    workspace =
      Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "Viewer Denial Workspace"}))

    %{conn: conn, user: user} =
      register_and_log_in_user(conn, %{
        workspace: workspace,
        email: "viewer-denial@example.local",
        role: "member"
      })

    page = Blocks.create_root_page!(workspace, user, "Read only page")

    response =
      conn
      |> request("transactions:submit", %{
        requestId: Ecto.UUID.generate(),
        workspaceId: workspace.id,
        deviceId: "device-viewer-denial",
        transactions: [
          %{
            clientTransactionId: Ecto.UUID.generate(),
            clientCreatedAt: "2026-08-19T12:00:00Z",
            operations: [
              %{
                command: "update",
                pointer: %{table: "block", id: page.id, workspaceId: workspace.id},
                path: [],
                args: %{properties: %{}}
              }
            ]
          }
        ]
      })
      |> json_response(403)

    assert %{
             "status" => "error",
             "code" => "forbidden",
             "requirements" => [
               %{
                 "scopeType" => "resource",
                 "scopeId" => page_id,
                 "capability" => "edit_content"
               }
             ]
           } = response

    assert page_id == page.id
  end

  test "transactions:submit reorders blocks with listBefore", %{conn: conn} do
    workspace = Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "Reorder Workspace"}))

    %{conn: conn, user: user} =
      register_and_log_in_user(conn, %{workspace: workspace, email: "reorder@example.local"})

    root = Blocks.create_root_page!(workspace, user, "Root")
    first = Blocks.create_child!(root, user, %{text: "First"})
    second = Blocks.create_child!(Repo.get!(Block, root.id), user, %{text: "Second"})

    conn =
      request(conn, "transactions:submit", %{
        requestId: Ecto.UUID.generate(),
        workspaceId: workspace.id,
        deviceId: "device-reorder",
        transactions: [
          %{
            clientTransactionId: Ecto.UUID.generate(),
            clientCreatedAt: "2026-08-21T15:10:00Z",
            operations: [
              %{
                command: "listBefore",
                pointer: %{table: "block", id: root.id, workspaceId: workspace.id},
                path: ["children"],
                args: %{id: second.id, beforeId: first.id}
              }
            ]
          }
        ]
      })

    assert %{"status" => "ok"} = json_response(conn, 200)
    assert Repo.get!(Block, root.id).children == [second.id, first.id]
  end

  test "transactions:submit keeps parent and children arrays consistent on move", %{conn: conn} do
    workspace = Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "Invariant Workspace"}))

    %{conn: conn, user: user} =
      register_and_log_in_user(conn, %{workspace: workspace, email: "invariant@example.local"})

    root = Blocks.create_root_page!(workspace, user, "Root")
    old_parent = Blocks.create_child!(root, user, %{type: :page, text: "Old"})

    new_parent =
      Blocks.create_child!(Repo.get!(Block, root.id), user, %{type: :page, text: "New"})

    child = Blocks.create_child!(old_parent, user, %{type: :page, text: "Child"})

    conn =
      request(conn, "transactions:submit", %{
        requestId: Ecto.UUID.generate(),
        workspaceId: workspace.id,
        deviceId: "device-invariant",
        transactions: [
          %{
            clientTransactionId: Ecto.UUID.generate(),
            clientCreatedAt: "2026-08-21T15:20:00Z",
            operations: [
              %{
                command: "listAfter",
                pointer: %{table: "block", id: new_parent.id, workspaceId: workspace.id},
                path: ["children"],
                args: %{id: child.id}
              }
            ]
          }
        ]
      })

    assert %{"status" => "ok"} = json_response(conn, 200)

    assert Repo.get!(Block, child.id).parent_id == new_parent.id
    refute child.id in Repo.get!(Block, old_parent.id).children
    assert child.id in Repo.get!(Block, new_parent.id).children
  end

  test "transactions:submit setParent alone updates parent children arrays", %{conn: conn} do
    workspace = Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "SetParent Workspace"}))

    %{conn: conn, user: user} =
      register_and_log_in_user(conn, %{workspace: workspace, email: "set-parent@example.local"})

    root = Blocks.create_root_page!(workspace, user, "Root")
    old_parent = Blocks.create_child!(root, user, %{type: :page, text: "Old"})

    new_parent =
      Blocks.create_child!(Repo.get!(Block, root.id), user, %{type: :page, text: "New"})

    child = Blocks.create_child!(old_parent, user, %{type: :page, text: "Child"})

    conn =
      request(conn, "transactions:submit", %{
        requestId: Ecto.UUID.generate(),
        workspaceId: workspace.id,
        deviceId: "device-set-parent",
        transactions: [
          %{
            clientTransactionId: Ecto.UUID.generate(),
            clientCreatedAt: "2026-08-21T15:21:00Z",
            operations: [
              %{
                command: "setParent",
                pointer: %{table: "block", id: child.id, workspaceId: workspace.id},
                path: [],
                args: %{parentId: new_parent.id}
              }
            ]
          }
        ]
      })

    assert %{"status" => "ok"} = json_response(conn, 200)

    assert Repo.get!(Block, child.id).parent_id == new_parent.id
    refute child.id in Repo.get!(Block, old_parent.id).children
    assert child.id in Repo.get!(Block, new_parent.id).children
  end

  test "transactions:submit insertChildrenAfter moves children out of old parent arrays", %{
    conn: conn
  } do
    workspace =
      Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "Insert Children Invariant"}))

    %{conn: conn, user: user} =
      register_and_log_in_user(conn, %{
        workspace: workspace,
        email: "insert-invariant@example.local"
      })

    root = Blocks.create_root_page!(workspace, user, "Root")
    old_parent = Blocks.create_child!(root, user, %{type: :page, text: "Old"})

    new_parent =
      Blocks.create_child!(Repo.get!(Block, root.id), user, %{type: :page, text: "New"})

    child = Blocks.create_child!(old_parent, user, %{type: :page, text: "Child"})

    conn =
      request(conn, "transactions:submit", %{
        requestId: Ecto.UUID.generate(),
        workspaceId: workspace.id,
        deviceId: "device-insert-invariant",
        transactions: [
          %{
            clientTransactionId: Ecto.UUID.generate(),
            clientCreatedAt: "2026-08-21T15:22:00Z",
            operations: [
              %{
                command: "insertChildrenAfter",
                pointer: %{table: "block", id: new_parent.id, workspaceId: workspace.id},
                path: ["children"],
                args: %{ids: [child.id]}
              }
            ]
          }
        ]
      })

    assert %{"status" => "ok"} = json_response(conn, 200)

    assert Repo.get!(Block, child.id).parent_id == new_parent.id
    refute child.id in Repo.get!(Block, old_parent.id).children
    assert child.id in Repo.get!(Block, new_parent.id).children
  end

  test "transactions:submit rejects generic editor blocks under tables and rolls back", %{
    conn: conn
  } do
    %{conn: conn, user: user, workspace: workspace} = register_and_log_in_user(conn)
    root = Blocks.create_root_page!(workspace, user, "Root")
    table = Blocks.create_child!(root, user, %{type: :table, text: "Table"})
    Backend.Tables.ensure_required_fields!(workspace.id, user.id, table.id)
    text_id = Ecto.UUID.generate()

    response =
      request(conn, "transactions:submit", %{
        requestId: Ecto.UUID.generate(),
        workspaceId: workspace.id,
        actorId: user.id,
        deviceId: "invalid-table-child-device",
        transactions: [
          %{
            clientTransactionId: Ecto.UUID.generate(),
            clientCreatedAt: "2026-09-05T14:28:36.275Z",
            operations: [
              %{
                command: "set",
                pointer: %{table: "block", id: text_id, workspaceId: workspace.id},
                path: [],
                args: %{
                  id: text_id,
                  type: "text",
                  alive: true,
                  children: [],
                  properties: %{}
                }
              },
              %{
                command: "setParent",
                pointer: %{table: "block", id: text_id, workspaceId: workspace.id},
                path: [],
                args: %{parentId: table.id}
              },
              %{
                command: "insertChildrenAfter",
                pointer: %{table: "block", id: table.id, workspaceId: workspace.id},
                path: ["children"],
                args: %{ids: [text_id]}
              }
            ]
          }
        ]
      })

    assert %{"error" => "table blocks can only contain views"} =
             json_response(response, 400)

    assert Repo.get(Block, text_id) == nil
    assert Repo.get!(Block, table.id).children == []
  end

  test "transactions:submit reorders private sidebar items", %{conn: conn} do
    workspace =
      Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "Sidebar Reorder Workspace"}))

    %{conn: conn, user: user} =
      register_and_log_in_user(conn, %{
        workspace: workspace,
        email: "sidebar-reorder@example.local"
      })

    personal_space = Backend.Permissions.ensure_personal_space!(workspace, user.id)
    first = Blocks.create_root_page_in_space!(workspace, user, personal_space, "First")
    second = Blocks.create_root_page_in_space!(workspace, user, personal_space, "Second")

    first_item_id = Ecto.UUID.generate()
    second_item_id = Ecto.UUID.generate()

    create_conn =
      request(conn, "transactions:submit", %{
        requestId: Ecto.UUID.generate(),
        workspaceId: workspace.id,
        deviceId: "device-sidebar-reorder",
        transactions: [
          %{
            clientTransactionId: Ecto.UUID.generate(),
            clientCreatedAt: "2026-08-21T15:11:00Z",
            operations: [
              %{
                command: "sidebarAddPrivatePage",
                pointer: %{table: "sidebar", id: workspace.id, workspaceId: workspace.id},
                path: [],
                args: %{itemId: first_item_id, pageBlockId: first.id, rank: "a1000"}
              },
              %{
                command: "sidebarAddPrivatePage",
                pointer: %{table: "sidebar", id: workspace.id, workspaceId: workspace.id},
                path: [],
                args: %{itemId: second_item_id, pageBlockId: second.id, rank: "a2000"}
              }
            ]
          }
        ]
      })

    assert %{"status" => "ok"} = json_response(create_conn, 200)

    conn =
      request(conn, "transactions:submit", %{
        requestId: Ecto.UUID.generate(),
        workspaceId: workspace.id,
        deviceId: "device-sidebar-reorder",
        transactions: [
          %{
            clientTransactionId: Ecto.UUID.generate(),
            clientCreatedAt: "2026-08-21T15:12:00Z",
            operations: [
              %{
                command: "sidebarMoveItem",
                pointer: %{table: "sidebar", id: workspace.id, workspaceId: workspace.id},
                path: [],
                args: %{itemId: second_item_id, rank: "a00001000"}
              },
              %{
                command: "sidebarMoveItem",
                pointer: %{table: "sidebar", id: workspace.id, workspaceId: workspace.id},
                path: [],
                args: %{itemId: first_item_id, rank: "a00002000"}
              }
            ]
          }
        ]
      })

    assert %{"status" => "ok"} = json_response(conn, 200)

    sidebar = get(conn, ~p"/api/sidebar", %{workspaceId: workspace.id})

    private =
      sidebar
      |> json_response(200)
      |> Map.fetch!("sections")
      |> Enum.find(&(&1["kind"] == "private"))

    assert Enum.map(private["items"], & &1["id"]) == [second_item_id, first_item_id]
  end

  test "transactions:submit pins pages to favorites and stores the sidebar's layout", %{
    conn: conn
  } do
    workspace =
      Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "Favorites Workspace"}))

    %{conn: conn, user: user} =
      register_and_log_in_user(conn, %{workspace: workspace, email: "favorites@example.local"})

    personal_space = Backend.Permissions.ensure_personal_space!(workspace, user.id)
    page = Blocks.create_root_page_in_space!(workspace, user, personal_space, "Pinned")
    item_id = Ecto.UUID.generate()
    sidebar_pointer = %{table: "sidebar", id: workspace.id, workspaceId: workspace.id}

    conn =
      request(conn, "transactions:submit", %{
        requestId: Ecto.UUID.generate(),
        workspaceId: workspace.id,
        deviceId: "device-favorites",
        transactions: [
          %{
            clientTransactionId: Ecto.UUID.generate(),
            clientCreatedAt: "2026-11-29T10:00:00Z",
            operations: [
              %{
                command: "sidebarAddFavorite",
                pointer: sidebar_pointer,
                path: [],
                args: %{itemId: item_id, pageBlockId: page.id, rank: "a1000"}
              },
              %{
                command: "sidebarSetLayout",
                pointer: sidebar_pointer,
                path: [],
                args: %{order: ["favorites", "tasks"], hidden: ["recent"]}
              }
            ]
          }
        ]
      })

    assert %{"status" => "ok"} = json_response(conn, 200)

    sidebar = conn |> get(~p"/api/sidebar", %{workspaceId: workspace.id}) |> json_response(200)
    assert sidebar["layout"] == %{"order" => ["favorites", "tasks"], "hidden" => ["recent"]}

    favorites = Enum.find(sidebar["sections"], &(&1["kind"] == "favorites"))
    assert [%{"id" => ^item_id, "pageBlockId" => page_id}] = favorites["items"]
    assert page_id == page.id
  end

  test "transactions:submit refuses an id that isn't one", %{conn: conn} do
    workspace = Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "Bad Id Workspace"}))

    %{conn: conn} =
      register_and_log_in_user(conn, %{workspace: workspace, email: "bad-id@example.local"})

    conn =
      request(conn, "transactions:submit", %{
        requestId: Ecto.UUID.generate(),
        workspaceId: workspace.id,
        deviceId: "device-bad-id",
        transactions: [
          %{
            clientTransactionId: Ecto.UUID.generate(),
            clientCreatedAt: "2026-08-21T15:12:00Z",
            operations: [
              %{
                command: "sidebarMoveItem",
                pointer: %{table: "sidebar", id: workspace.id, workspaceId: workspace.id},
                path: [],
                args: %{
                  itemId: "space:#{Ecto.UUID.generate()}:#{Ecto.UUID.generate()}",
                  rank: "a1"
                }
              }
            ]
          }
        ]
      })

    assert %{"status" => "error"} = json_response(conn, 400)
  end

  test "transactions:submit broadcasts table changes on the opened table topic", %{
    conn: conn
  } do
    workspace =
      Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "Table Realtime Workspace"}))

    %{conn: conn, user: user} =
      register_and_log_in_user(conn, %{
        workspace: workspace,
        email: "table-realtime@example.local"
      })

    root = Blocks.create_root_page!(workspace, user, "Root")

    table =
      Blocks.create_child!(Repo.get!(Block, root.id), user, %{
        type: :table,
        text: "Table"
      })

    field_id = Ecto.UUID.generate()
    client_transaction_id = Ecto.UUID.generate()
    BackendWeb.Endpoint.subscribe("page:#{table.id}")

    conn =
      request(conn, "transactions:submit", %{
        requestId: Ecto.UUID.generate(),
        workspaceId: workspace.id,
        deviceId: "device-table-realtime",
        transactions: [
          %{
            clientTransactionId: client_transaction_id,
            clientCreatedAt: "2026-08-22T12:00:00Z",
            operations: [
              %{
                command: "createTableField",
                pointer: %{table: "table_field", id: field_id, workspaceId: workspace.id},
                path: [],
                args: %{tableId: table.id, name: "Name", type: "text", rank: "a1", config: %{}}
              }
            ]
          }
        ]
      })

    assert %{"status" => "ok"} = json_response(conn, 200)
    assert Repo.get_by!(Field, id: field_id).table_id == table.id

    assert_receive %Phoenix.Socket.Broadcast{
      event: "table_changed",
      topic: topic,
      payload: %{
        tableId: table_id,
        pageId: page_id,
        clientTransactionId: ^client_transaction_id
      }
    }

    assert topic == "page:#{table.id}"
    assert table_id == table.id
    assert page_id == table.id
  end

  test "transactions:submit broadcasts field metadata updates on the opened table topic", %{
    conn: conn
  } do
    workspace =
      Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "Table Rename Realtime Workspace"}))

    %{conn: conn, user: user} =
      register_and_log_in_user(conn, %{
        workspace: workspace,
        email: "table-rename-realtime@example.local"
      })

    root = Blocks.create_root_page!(workspace, user, "Root")

    table =
      Blocks.create_child!(Repo.get!(Block, root.id), user, %{type: :table, text: "Table"})

    field =
      Backend.Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => "Name",
        "type" => "text",
        "rank" => "a1",
        "config" => %{}
      })

    client_transaction_id = Ecto.UUID.generate()
    BackendWeb.Endpoint.subscribe("page:#{table.id}")

    conn =
      request(conn, "transactions:submit", %{
        requestId: Ecto.UUID.generate(),
        workspaceId: workspace.id,
        deviceId: "device-table-rename-realtime",
        transactions: [
          %{
            clientTransactionId: client_transaction_id,
            clientCreatedAt: "2026-08-22T12:10:00Z",
            operations: [
              %{
                command: "updateTableField",
                pointer: %{table: "table_field", id: field.id, workspaceId: workspace.id},
                path: [],
                args: %{tableId: table.id, name: "Product"}
              }
            ]
          }
        ]
      })

    assert %{"status" => "ok"} = json_response(conn, 200)

    assert_receive %Phoenix.Socket.Broadcast{
      event: "table_changed",
      topic: topic,
      payload: %{
        tableId: table_id,
        pageId: page_id,
        clientTransactionId: ^client_transaction_id
      }
    }

    assert topic == "page:#{table.id}"
    assert table_id == table.id
    assert page_id == table.id
  end

  test "relation operations apply, replay, remove, and invalidate both sides", %{conn: conn} do
    workspace = Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "Relation Realtime"}))

    %{conn: conn, user: user} =
      register_and_log_in_user(conn, %{
        workspace: workspace,
        email: "relation-realtime@example.local"
      })

    root = Blocks.create_root_page!(workspace, user, "Root")

    left =
      Blocks.create_child!(Repo.get!(Block, root.id), user, %{type: :table, text: "Left"})

    right =
      Blocks.create_child!(Repo.get!(Block, root.id), user, %{type: :table, text: "Right"})

    left_row =
      Backend.Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => left.id
      })

    right_row =
      Backend.Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => right.id
      })

    replacement_right_row =
      Backend.Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => right.id
      })

    left_field =
      Backend.Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => left.id,
        "name" => "Right",
        "type" => "relation",
        "rank" => "a2",
        "config" => %{"targetTableId" => right.id, "cardinality" => "many"}
      })

    right_field =
      Backend.Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => right.id,
        "name" => "Left",
        "type" => "relation",
        "rank" => "a2",
        "config" => %{"targetTableId" => left.id, "cardinality" => "many"}
      })

    Backend.Tables.update_field!(workspace.id, user.id, left_field.id, %{
      "tableId" => left.id,
      "config" => %{
        "targetTableId" => right.id,
        "cardinality" => "many",
        "twoWayFieldId" => right_field.id
      }
    })

    client_transaction_id = Ecto.UUID.generate()
    BackendWeb.Endpoint.subscribe("page:#{left.id}")
    BackendWeb.Endpoint.subscribe("page:#{right.id}")

    add_payload =
      relation_transaction_payload(
        workspace.id,
        client_transaction_id,
        "addTableRelation",
        left.id,
        left_row.id,
        left_field.id,
        right_row.id
      )

    conn = request(conn, "transactions:submit", add_payload)

    assert %{"status" => "ok", "transactions" => [first_transaction]} =
             json_response(conn, 200)

    broadcasts =
      for _ <- 1..2 do
        assert_receive %Phoenix.Socket.Broadcast{
          event: "table_changed",
          payload: %{tableId: table_id, clientTransactionId: ^client_transaction_id}
        }

        table_id
      end

    assert Enum.sort(broadcasts) == Enum.sort([left.id, right.id])

    assert Backend.Tables.serialize_table(workspace.id, left.id).values
           |> Enum.any?(
             &(&1.type == :relation && &1.rowId == left_row.id && &1.value == [right_row.id])
           )

    assert Backend.Tables.serialize_table(workspace.id, right.id).values
           |> Enum.any?(
             &(&1.type == :relation && &1.rowId == right_row.id && &1.value == [left_row.id])
           )

    replay = request(recycle(conn), "transactions:submit", add_payload)

    assert %{"status" => "ok", "transactions" => [replayed_transaction]} =
             json_response(replay, 200)

    assert replayed_transaction["id"] == first_transaction["id"]
    refute_receive %Phoenix.Socket.Broadcast{event: "table_changed"}, 50

    replace_client_transaction_id = Ecto.UUID.generate()

    replace =
      request(recycle(replay), "transactions:submit", %{
        requestId: Ecto.UUID.generate(),
        workspaceId: workspace.id,
        deviceId: "relation-realtime-device",
        transactions: [
          %{
            clientTransactionId: replace_client_transaction_id,
            clientCreatedAt: "2026-08-26T14:00:30Z",
            operations: [
              relation_operation(
                "removeTableRelation",
                workspace.id,
                left,
                left_row,
                left_field,
                right_row.id
              ),
              relation_operation(
                "addTableRelation",
                workspace.id,
                left,
                left_row,
                left_field,
                replacement_right_row.id
              )
            ]
          }
        ]
      })

    assert %{"status" => "ok"} = json_response(replace, 200)

    replace_broadcasts =
      for _ <- 1..2 do
        assert_receive %Phoenix.Socket.Broadcast{
          event: "table_changed",
          payload: %{
            tableId: table_id,
            clientTransactionId: ^replace_client_transaction_id
          }
        }

        table_id
      end

    assert Enum.sort(replace_broadcasts) == Enum.sort([left.id, right.id])

    assert Backend.Tables.serialize_table(workspace.id, left.id).values
           |> Enum.any?(
             &(&1.type == :relation && &1.rowId == left_row.id &&
                 &1.value == [replacement_right_row.id])
           )

    refute Backend.Tables.serialize_table(workspace.id, right.id).values
           |> Enum.any?(&(&1.type == :relation && &1.rowId == right_row.id))

    assert Backend.Tables.serialize_table(workspace.id, right.id).values
           |> Enum.any?(
             &(&1.type == :relation && &1.rowId == replacement_right_row.id &&
                 &1.value == [left_row.id])
           )

    remove_client_transaction_id = Ecto.UUID.generate()

    remove_payload =
      relation_transaction_payload(
        workspace.id,
        remove_client_transaction_id,
        "removeTableRelation",
        left.id,
        left_row.id,
        left_field.id,
        replacement_right_row.id
      )

    remove = request(recycle(replace), "transactions:submit", remove_payload)
    assert %{"status" => "ok"} = json_response(remove, 200)

    remove_broadcasts =
      for _ <- 1..2 do
        assert_receive %Phoenix.Socket.Broadcast{
          event: "table_changed",
          payload: %{
            tableId: table_id,
            clientTransactionId: ^remove_client_transaction_id
          }
        }

        table_id
      end

    assert Enum.sort(remove_broadcasts) == Enum.sort([left.id, right.id])

    refute Enum.any?(
             Backend.Tables.serialize_table(workspace.id, left.id).values,
             &(&1.type == :relation && &1.rowId == left_row.id)
           )

    refute Enum.any?(
             Backend.Tables.serialize_table(workspace.id, right.id).values,
             &(&1.type == :relation && &1.rowId == replacement_right_row.id)
           )
  end

  test "a failed relation operation rolls back earlier operations in the transaction", %{
    conn: conn
  } do
    workspace = Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "Relation Rollback"}))

    %{conn: conn, user: user} =
      register_and_log_in_user(conn, %{
        workspace: workspace,
        email: "relation-rollback@example.local"
      })

    root = Blocks.create_root_page!(workspace, user, "Root")
    left = Blocks.create_child!(root, user, %{type: :table, text: "Left"})
    right = Blocks.create_child!(Repo.get!(Block, root.id), user, %{type: :table, text: "Right"})

    left_row =
      Backend.Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => left.id
      })

    right_row =
      Backend.Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => right.id
      })

    left_field =
      Backend.Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => left.id,
        "name" => "Right",
        "type" => "relation",
        "rank" => "a2",
        "config" => %{"targetTableId" => right.id, "cardinality" => "many"}
      })

    client_transaction_id = Ecto.UUID.generate()

    valid_operation =
      relation_operation(
        "addTableRelation",
        workspace.id,
        left,
        left_row,
        left_field,
        right_row.id
      )

    invalid_operation =
      relation_operation(
        "addTableRelation",
        workspace.id,
        left,
        left_row,
        left_field,
        Ecto.UUID.generate()
      )

    BackendWeb.Endpoint.subscribe("page:#{left.id}")
    BackendWeb.Endpoint.subscribe("page:#{right.id}")

    conn =
      request(conn, "transactions:submit", %{
        requestId: Ecto.UUID.generate(),
        workspaceId: workspace.id,
        deviceId: "relation-rollback-device",
        transactions: [
          %{
            clientTransactionId: client_transaction_id,
            clientCreatedAt: "2026-08-26T15:00:00Z",
            operations: [valid_operation, invalid_operation]
          }
        ]
      })

    assert %{"status" => "error"} = json_response(conn, 400)

    refute Enum.any?(
             Backend.Tables.serialize_table(workspace.id, left.id).values,
             &(&1.type == :relation)
           )

    refute Repo.get_by(Transaction,
             workspace_id: workspace.id,
             client_transaction_id: client_transaction_id
           )

    refute_receive %Phoenix.Socket.Broadcast{event: "table_changed"}, 50
  end

  test "one transaction creates and links a many-page inverse for a one-page relation", %{
    conn: conn
  } do
    workspace = Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "Automatic Inverse"}))

    %{conn: conn, user: user} =
      register_and_log_in_user(conn, %{
        workspace: workspace,
        email: "automatic-inverse@example.local"
      })

    root = Blocks.create_root_page!(workspace, user, "Root")
    sales = Blocks.create_child!(root, user, %{type: :table, text: "Sales"})

    products =
      Blocks.create_child!(Repo.get!(Block, root.id), user, %{type: :table, text: "Products"})

    product_field =
      Backend.Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => sales.id,
        "name" => "Product",
        "type" => "relation",
        "rank" => "a2",
        "config" => %{"targetTableId" => products.id, "cardinality" => "one"}
      })

    inverse_field_id = Ecto.UUID.generate()

    conn =
      request(conn, "transactions:submit", %{
        requestId: Ecto.UUID.generate(),
        workspaceId: workspace.id,
        deviceId: "automatic-inverse-device",
        transactions: [
          %{
            clientTransactionId: Ecto.UUID.generate(),
            clientCreatedAt: "2026-08-29T14:00:00Z",
            operations: [
              %{
                command: "createTableField",
                pointer: %{
                  table: "table_field",
                  id: inverse_field_id,
                  workspaceId: workspace.id
                },
                path: [],
                args: %{
                  tableId: products.id,
                  name: "Sales",
                  type: "relation",
                  rank: "a2",
                  config: %{targetTableId: sales.id, cardinality: "many"}
                }
              },
              %{
                command: "updateTableField",
                pointer: %{
                  table: "table_field",
                  id: product_field.id,
                  workspaceId: workspace.id
                },
                path: [],
                args: %{
                  tableId: sales.id,
                  config: %{
                    targetTableId: products.id,
                    cardinality: "one",
                    twoWayFieldId: inverse_field_id
                  }
                }
              }
            ]
          }
        ]
      })

    assert %{"status" => "ok"} = json_response(conn, 200)

    assert Repo.get!(Field, product_field.id).config == %{
             "targetTableId" => products.id,
             "cardinality" => "one",
             "twoWayFieldId" => inverse_field_id
           }

    assert Repo.get!(Field, inverse_field_id).config == %{
             "targetTableId" => sales.id,
             "cardinality" => "many",
             "twoWayFieldId" => product_field.id
           }
  end

  test "GET /api/sync/table returns updated field metadata", %{conn: conn} do
    workspace =
      Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "Table Sync Workspace"}))

    %{conn: conn, user: user} =
      register_and_log_in_user(conn, %{workspace: workspace, email: "table-sync@example.local"})

    root = Blocks.create_root_page!(workspace, user, "Root")

    table =
      Blocks.create_child!(Repo.get!(Block, root.id), user, %{type: :table, text: "Table"})

    field_id = Ecto.UUID.generate()

    conn =
      request(conn, "transactions:submit", %{
        requestId: Ecto.UUID.generate(),
        workspaceId: workspace.id,
        deviceId: "device-table-sync",
        transactions: [
          %{
            clientTransactionId: Ecto.UUID.generate(),
            clientCreatedAt: "2026-08-22T12:05:00Z",
            operations: [
              %{
                command: "createTableField",
                pointer: %{table: "table_field", id: field_id, workspaceId: workspace.id},
                path: [],
                args: %{tableId: table.id, name: "Name", type: "text", rank: "a1", config: %{}}
              },
              %{
                command: "updateTableField",
                pointer: %{table: "table_field", id: field_id, workspaceId: workspace.id},
                path: [],
                args: %{tableId: table.id, name: "Product"}
              }
            ]
          }
        ]
      })

    assert %{"status" => "ok"} = json_response(conn, 200)

    conn = get(conn, ~p"/api/sync/table/#{table.id}")
    response = json_response(conn, 200)
    refute Map.has_key?(response, "revision")
    assert %{"fields" => fields} = response
    assert %{"type" => "title"} = Enum.find(fields, &(&1["type"] == "title"))
    assert %{"id" => ^field_id, "name" => "Product"} = Enum.find(fields, &(&1["id"] == field_id))
    assert Enum.count(fields, &(&1["system"] == true)) == 4
  end

  test "transactions:submit creates multiple fields with the same display name", %{conn: conn} do
    workspace =
      Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "Duplicate Field Names Workspace"}))

    %{conn: conn, user: user} =
      register_and_log_in_user(conn, %{
        workspace: workspace,
        email: "duplicate-fields@example.local"
      })

    root = Blocks.create_root_page!(workspace, user, "Root")

    table =
      Blocks.create_child!(Repo.get!(Block, root.id), user, %{type: :table, text: "Table"})

    first_field_id = Ecto.UUID.generate()
    second_field_id = Ecto.UUID.generate()

    conn =
      request(conn, "transactions:submit", %{
        requestId: Ecto.UUID.generate(),
        workspaceId: workspace.id,
        deviceId: "device-duplicate-fields",
        transactions: [
          %{
            clientTransactionId: Ecto.UUID.generate(),
            clientCreatedAt: "2026-08-22T12:15:00Z",
            operations: [
              %{
                command: "createTableField",
                pointer: %{table: "table_field", id: first_field_id, workspaceId: workspace.id},
                path: [],
                args: %{tableId: table.id, name: "Text", type: "text", rank: "a1", config: %{}}
              },
              %{
                command: "createTableField",
                pointer: %{table: "table_field", id: second_field_id, workspaceId: workspace.id},
                path: [],
                args: %{tableId: table.id, name: "Text", type: "text", rank: "a2", config: %{}}
              }
            ]
          }
        ]
      })

    assert %{"status" => "ok"} = json_response(conn, 200)

    conn = get(conn, ~p"/api/sync/table/#{table.id}")

    assert %{"fields" => fields} = json_response(conn, 200)
    created_fields = Enum.filter(fields, &(&1["id"] in [first_field_id, second_field_id]))
    assert Enum.map(created_fields, & &1["id"]) == [first_field_id, second_field_id]
    assert Enum.map(created_fields, & &1["name"]) == ["Text", "Text"]
  end

  test "transactions:submit creates multiple table rows", %{conn: conn} do
    workspace =
      Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "Multiple Rows Workspace"}))

    %{conn: conn, user: user} =
      register_and_log_in_user(conn, %{workspace: workspace, email: "multiple-rows@example.local"})

    root = Blocks.create_root_page!(workspace, user, "Root")

    table =
      Blocks.create_child!(Repo.get!(Block, root.id), user, %{type: :table, text: "Table"})

    first_row_id = Ecto.UUID.generate()
    second_row_id = Ecto.UUID.generate()

    conn =
      request(conn, "transactions:submit", %{
        requestId: Ecto.UUID.generate(),
        workspaceId: workspace.id,
        deviceId: "device-multiple-rows",
        transactions: [
          %{
            clientTransactionId: Ecto.UUID.generate(),
            clientCreatedAt: "2026-08-22T12:20:00Z",
            operations: [
              %{
                command: "createTableRow",
                pointer: %{table: "block", id: first_row_id, workspaceId: workspace.id},
                path: [],
                args: %{tableId: table.id}
              },
              %{
                command: "createTableRow",
                pointer: %{table: "block", id: second_row_id, workspaceId: workspace.id},
                path: [],
                args: %{tableId: table.id}
              }
            ]
          }
        ]
      })

    assert %{"status" => "ok"} = json_response(conn, 200)

    conn = get(conn, ~p"/api/sync/table/#{table.id}")
    assert %{"rows" => rows} = json_response(conn, 200)
    assert Enum.map(rows, & &1["id"]) == [first_row_id, second_row_id]
    assert Enum.map(rows, & &1["type"]) == ["page", "page"]
    assert Enum.map(rows, & &1["parentId"]) == [table.id, table.id]
    assert Repo.get!(Block, table.id).children == []

    assert Repo.get!(Backend.Tables.Row, first_row_id).rank <
             Repo.get!(Backend.Tables.Row, second_row_id).rank

    row_page_conn = request(recycle(conn), "page:load", %{pageId: first_row_id})

    assert %{"pageId" => ^first_row_id, "blocks" => [%{"id" => ^first_row_id, "type" => "page"}]} =
             json_response(row_page_conn, 200)

    delete_conn =
      request(recycle(conn), "transactions:submit", %{
        requestId: Ecto.UUID.generate(),
        workspaceId: workspace.id,
        deviceId: "device-multiple-rows",
        transactions: [
          %{
            clientTransactionId: Ecto.UUID.generate(),
            clientCreatedAt: "2026-08-22T12:21:00Z",
            operations: [
              %{
                command: "deleteTableRow",
                pointer: %{table: "block", id: first_row_id, workspaceId: workspace.id},
                path: [],
                args: %{tableId: table.id}
              }
            ]
          }
        ]
      })

    assert %{"status" => "ok"} = json_response(delete_conn, 200)
    assert Repo.get!(Block, first_row_id).alive == false
    assert Repo.get!(Block, table.id).children == []

    after_delete_conn = get(recycle(delete_conn), ~p"/api/sync/table/#{table.id}")
    assert %{"rows" => [%{"id" => ^second_row_id}]} = json_response(after_delete_conn, 200)
  end

  test "transactions:submit rejects duplicate block creates instead of silently ignoring them",
       %{
         conn: conn
       } do
    workspace =
      Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "Duplicate Blocks Workspace"}))

    %{conn: conn} =
      register_and_log_in_user(conn, %{
        workspace: workspace,
        email: "duplicate-blocks@example.local"
      })

    block_id = Ecto.UUID.generate()
    space_id = Backend.Permissions.first_shared_space!(workspace.id).id

    first =
      request(conn, "transactions:submit", %{
        requestId: Ecto.UUID.generate(),
        workspaceId: workspace.id,
        deviceId: "device-duplicate-blocks",
        transactions: [
          %{
            clientTransactionId: Ecto.UUID.generate(),
            clientCreatedAt: "2026-08-22T12:25:00Z",
            operations: [
              %{
                command: "set",
                pointer: %{table: "block", id: block_id, workspaceId: workspace.id},
                path: [],
                args: %{
                  id: block_id,
                  type: "page",
                  space_id: space_id,
                  alive: true,
                  children: [],
                  properties: %{}
                }
              }
            ]
          }
        ]
      })

    assert %{"status" => "ok"} = json_response(first, 200)

    second =
      request(conn, "transactions:submit", %{
        requestId: Ecto.UUID.generate(),
        workspaceId: workspace.id,
        deviceId: "device-duplicate-blocks",
        transactions: [
          %{
            clientTransactionId: Ecto.UUID.generate(),
            clientCreatedAt: "2026-08-22T12:26:00Z",
            operations: [
              %{
                command: "set",
                pointer: %{table: "block", id: block_id, workspaceId: workspace.id},
                path: [],
                args: %{
                  id: block_id,
                  type: "page",
                  space_id: space_id,
                  alive: true,
                  children: [],
                  properties: %{}
                }
              }
            ]
          }
        ]
      })

    assert %{"status" => "error", "error" => error} = json_response(second, 400)
    assert error =~ "constraint"
  end

  test "transactions:submit applies explicit row ordering and canonical title operations", %{
    conn: conn
  } do
    workspace =
      Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "Explicit Row Operations"}))

    %{conn: conn, user: user} =
      register_and_log_in_user(conn, %{
        workspace: workspace,
        email: "explicit-row-operations@example.local"
      })

    root = Blocks.create_root_page!(workspace, user, "Root")
    table = Blocks.create_child!(root, user, %{type: :table, text: "Table"})

    view =
      Blocks.create_child!(Repo.get!(Block, table.id), user, %{
        type: :table_view,
        text: "View",
        properties: %{"tableBlockId" => table.id}
      })

    title_field = Repo.get_by!(Field, table_id: table.id, type: :title, alive: true)
    first_row_id = Ecto.UUID.generate()
    second_row_id = Ecto.UUID.generate()

    conn =
      request(conn, "transactions:submit", %{
        requestId: Ecto.UUID.generate(),
        workspaceId: workspace.id,
        deviceId: "device-explicit-rows",
        transactions: [
          %{
            clientTransactionId: Ecto.UUID.generate(),
            clientCreatedAt: "2026-08-24T16:00:00Z",
            operations: [
              %{
                command: "createTableRow",
                pointer: %{table: "block", id: first_row_id, workspaceId: workspace.id},
                path: [],
                args: %{tableId: table.id}
              },
              %{
                command: "createTableRow",
                pointer: %{table: "block", id: second_row_id, workspaceId: workspace.id},
                path: [],
                args: %{tableId: table.id}
              },
              %{
                command: "setTableCell",
                pointer: %{
                  table: "table_cell",
                  id: "#{first_row_id}:#{title_field.id}",
                  workspaceId: workspace.id
                },
                path: [],
                args: %{
                  tableId: table.id,
                  rowId: first_row_id,
                  fieldId: title_field.id,
                  value: "First page"
                }
              },
              %{
                command: "reorderTableRow",
                pointer: %{table: "block", id: second_row_id, workspaceId: workspace.id},
                path: [],
                args: %{tableId: table.id, viewId: view.id, beforeRowId: first_row_id}
              }
            ]
          }
        ]
      })

    assert %{"status" => "ok"} = json_response(conn, 200)

    sync_conn = get(recycle(conn), ~p"/api/sync/table/#{table.id}?viewId=#{view.id}")

    assert %{
             "fields" => fields,
             "rows" => [%{"id" => ^second_row_id}, %{"id" => ^first_row_id}],
             "values" => values
           } = json_response(sync_conn, 200)

    assert %{"id" => title_field_id, "type" => "title"} =
             Enum.find(fields, &(&1["type"] == "title"))

    assert title_field_id == title_field.id

    assert Enum.find(values, &(&1["rowId"] == first_row_id && &1["fieldId"] == title_field.id))[
             "value"
           ] == "First page"

    assert Repo.get!(Block, first_row_id).text == "First page"

    invalid_conn =
      request(recycle(conn), "transactions:submit", %{
        requestId: Ecto.UUID.generate(),
        workspaceId: workspace.id,
        deviceId: "device-explicit-rows",
        transactions: [
          %{
            clientTransactionId: Ecto.UUID.generate(),
            clientCreatedAt: "2026-08-24T16:01:00Z",
            operations: [
              %{
                command: "setTableCell",
                pointer: %{
                  table: "table_cell",
                  id: "#{first_row_id}:#{title_field.id}",
                  workspaceId: workspace.id
                },
                path: [],
                args: %{
                  tableId: table.id,
                  rowId: first_row_id,
                  fieldId: title_field.id,
                  value: false
                }
              }
            ]
          }
        ]
      })

    assert %{"status" => "error", "error" => "title value must be a string or null"} =
             json_response(invalid_conn, 400)

    assert Repo.get!(Block, first_row_id).text == "First page"
  end

  test "editing an opened row page invalidates its containing table", %{conn: conn} do
    workspace = Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "Row Page Invalidation"}))

    %{conn: conn, user: user} =
      register_and_log_in_user(conn, %{
        workspace: workspace,
        email: "row-page-invalidation@example.local"
      })

    root = Blocks.create_root_page!(workspace, user, "Root")
    table = Blocks.create_child!(root, user, %{type: :table, text: "Table"})

    row =
      Backend.Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id
      })

    BackendWeb.Endpoint.subscribe("page:#{table.id}")

    conn =
      request(conn, "transactions:submit", %{
        requestId: Ecto.UUID.generate(),
        workspaceId: workspace.id,
        deviceId: "row-page-device",
        transactions: [
          %{
            clientTransactionId: Ecto.UUID.generate(),
            clientCreatedAt: "2026-08-24T16:10:00Z",
            operations: [
              %{
                command: "textUpdate",
                pointer: %{table: "block", id: row.id, workspaceId: workspace.id},
                path: [],
                args: %{update: text_update("A")}
              }
            ]
          }
        ]
      })

    assert %{"status" => "ok"} = json_response(conn, 200)

    assert_receive %Phoenix.Socket.Broadcast{
      event: "table_changed",
      payload: %{tableId: table_id, pageId: page_id}
    }

    assert table_id == table.id
    assert page_id == table.id
  end

  test "updating a value a rollup reads syncs the rollup's table", %{conn: conn} do
    workspace = Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "Rollup Realtime"}))

    %{conn: conn, user: user} =
      register_and_log_in_user(conn, %{
        workspace: workspace,
        email: "rollup-realtime@example.local"
      })

    root = Blocks.create_root_page!(workspace, user, "Root")

    products =
      Blocks.create_child!(Repo.get!(Block, root.id), user, %{
        type: :table,
        text: "Products"
      })

    sales =
      Blocks.create_child!(Repo.get!(Block, root.id), user, %{type: :table, text: "Sales"})

    product =
      Backend.Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => products.id
      })

    sale =
      Backend.Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => sales.id
      })

    relation =
      Backend.Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => products.id,
        "name" => "Sales",
        "type" => "relation",
        "rank" => "a2",
        "config" => %{"targetTableId" => sales.id, "cardinality" => "many"}
      })

    amount =
      Backend.Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => sales.id,
        "name" => "Amount",
        "type" => "number",
        "rank" => "a2",
        "config" => %{"format" => "number", "precision" => 2}
      })

    rollup =
      Backend.Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => products.id,
        "name" => "Revenue",
        "type" => "rollup",
        "rank" => "a3",
        "config" => %{
          "relationFieldId" => relation.id,
          "targetFieldId" => amount.id,
          "aggregation" => "sum"
        }
      })

    Backend.Tables.add_relation!(workspace.id, user.id, %{
      "tableId" => products.id,
      "rowId" => product.id,
      "fieldId" => relation.id,
      "targetRowId" => sale.id
    })

    BackendWeb.Endpoint.subscribe("page:#{products.id}")
    BackendWeb.Endpoint.subscribe("page:#{sales.id}")
    client_transaction_id = Ecto.UUID.generate()

    conn =
      request(conn, "transactions:submit", %{
        requestId: Ecto.UUID.generate(),
        workspaceId: workspace.id,
        deviceId: "rollup-realtime-device",
        transactions: [
          %{
            clientTransactionId: client_transaction_id,
            clientCreatedAt: "2026-08-28T12:00:00Z",
            operations: [
              %{
                command: "setTableCell",
                pointer: %{
                  table: "table_cell",
                  id: "#{sale.id}:#{amount.id}",
                  workspaceId: workspace.id
                },
                path: [],
                args: %{
                  tableId: sales.id,
                  rowId: sale.id,
                  fieldId: amount.id,
                  value: "12"
                }
              }
            ]
          }
        ]
      })

    assert %{"status" => "ok"} = json_response(conn, 200)

    value =
      Backend.Tables.serialize_table(workspace.id, products.id).values
      |> Enum.find(&(&1.rowId == product.id and &1.fieldId == rollup.id))

    assert %{valueType: :number, value: "12"} = value.value

    broadcasts =
      for _ <- 1..2 do
        assert_receive %Phoenix.Socket.Broadcast{
          event: "table_changed",
          payload: %{tableId: table_id, clientTransactionId: ^client_transaction_id}
        }

        table_id
      end

    assert MapSet.new(broadcasts) == MapSet.new([products.id, sales.id])
  end

  test "POST transactions creates and syncs date, multi-select, and status values", %{conn: conn} do
    workspace =
      Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "Property Transaction Workspace"}))

    %{conn: conn, user: user} =
      register_and_log_in_user(conn, %{
        workspace: workspace,
        email: "property-transaction@example.local"
      })

    root = Blocks.create_root_page!(workspace, user, "Root")
    table = Blocks.create_child!(root, user, %{type: :table, text: "Table"})

    row_id = Ecto.UUID.generate()
    date_id = Ecto.UUID.generate()
    tags_id = Ecto.UUID.generate()
    status_id = Ecto.UUID.generate()
    tag_id = Ecto.UUID.generate()

    create_conn =
      request(conn, "transactions:submit", %{
        requestId: Ecto.UUID.generate(),
        workspaceId: workspace.id,
        deviceId: "property-device",
        transactions: [
          %{
            clientTransactionId: Ecto.UUID.generate(),
            clientCreatedAt: "2026-08-25T08:00:00Z",
            operations: [
              %{
                command: "createTableRow",
                pointer: %{table: "block", id: row_id, workspaceId: workspace.id},
                path: [],
                args: %{tableId: table.id}
              },
              %{
                command: "createTableField",
                pointer: %{table: "table_field", id: date_id, workspaceId: workspace.id},
                path: [],
                args: %{
                  tableId: table.id,
                  name: "Window",
                  type: "datetime",
                  rank: "a2",
                  config: %{dateFormat: "iso", includeTime: false}
                }
              },
              %{
                command: "createTableField",
                pointer: %{table: "table_field", id: tags_id, workspaceId: workspace.id},
                path: [],
                args: %{
                  tableId: table.id,
                  name: "Tags",
                  type: "multi_select",
                  rank: "a3",
                  config: %{}
                }
              },
              %{
                command: "createTableField",
                pointer: %{table: "table_field", id: status_id, workspaceId: workspace.id},
                path: [],
                args: %{
                  tableId: table.id,
                  name: "Status",
                  type: "status",
                  rank: "a4",
                  config: %{}
                }
              },
              %{
                command: "createTableFieldOption",
                pointer: %{table: "table_field_option", id: tag_id, workspaceId: workspace.id},
                path: [],
                args: %{
                  tableId: table.id,
                  fieldId: tags_id,
                  name: "Important",
                  color: "red",
                  rank: "a1"
                }
              }
            ]
          }
        ]
      })

    assert %{"status" => "ok"} = json_response(create_conn, 200)

    done = Repo.get_by!(Backend.Tables.FieldOption, field_id: status_id, group: "complete")

    set_conn =
      request(recycle(conn), "transactions:submit", %{
        requestId: Ecto.UUID.generate(),
        workspaceId: workspace.id,
        deviceId: "property-device",
        transactions: [
          %{
            clientTransactionId: Ecto.UUID.generate(),
            clientCreatedAt: "2026-08-25T08:01:00Z",
            operations: [
              %{
                command: "setTableCell",
                pointer: %{
                  table: "table_cell",
                  id: "#{row_id}:#{date_id}",
                  workspaceId: workspace.id
                },
                path: [],
                args: %{
                  tableId: table.id,
                  rowId: row_id,
                  fieldId: date_id,
                  value: 1_787_616_000_000
                }
              },
              %{
                command: "setTableCell",
                pointer: %{
                  table: "table_cell",
                  id: "#{row_id}:#{tags_id}",
                  workspaceId: workspace.id
                },
                path: [],
                args: %{tableId: table.id, rowId: row_id, fieldId: tags_id, value: [tag_id]}
              },
              %{
                command: "setTableCell",
                pointer: %{
                  table: "table_cell",
                  id: "#{row_id}:#{status_id}",
                  workspaceId: workspace.id
                },
                path: [],
                args: %{tableId: table.id, rowId: row_id, fieldId: status_id, value: done.id}
              }
            ]
          }
        ]
      })

    assert %{"status" => "ok"} = json_response(set_conn, 200)

    sync = get(recycle(conn), ~p"/api/sync/table/#{table.id}") |> json_response(200)

    assert Enum.find(sync["values"], &(&1["fieldId"] == date_id))["value"] == 1_787_616_000_000

    assert Enum.find(sync["values"], &(&1["fieldId"] == tags_id))["value"] == [tag_id]
    assert Enum.find(sync["values"], &(&1["fieldId"] == status_id))["value"] == done.id

    assert Enum.map(Enum.find(sync["fields"], &(&1["id"] == status_id))["options"], & &1["group"]) ==
             ["to_do", "in_progress", "complete"]
  end

  test "POST transactions creates and syncs person fields", %{conn: conn} do
    workspace =
      Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "Person Transaction Workspace"}))

    %{conn: conn, user: user} =
      register_and_log_in_user(conn, %{
        workspace: workspace,
        email: "person-transaction@example.local"
      })

    member =
      Backend.DataCase.workspace_user_fixture!(workspace, %{
        email: "person-transaction-member@example.local",
        name: "Assigned Member"
      })

    root = Blocks.create_root_page!(workspace, user, "Root")
    table = Blocks.create_child!(root, user, %{type: :table, text: "Table"})

    row_id = Ecto.UUID.generate()
    field_id = Ecto.UUID.generate()

    response =
      request(conn, "transactions:submit", %{
        requestId: Ecto.UUID.generate(),
        workspaceId: workspace.id,
        deviceId: "person-device",
        transactions: [
          %{
            clientTransactionId: Ecto.UUID.generate(),
            clientCreatedAt: "2026-09-05T08:00:00Z",
            operations: [
              %{
                command: "createTableRow",
                pointer: %{table: "block", id: row_id, workspaceId: workspace.id},
                path: [],
                args: %{tableId: table.id}
              },
              %{
                command: "createTableField",
                pointer: %{table: "table_field", id: field_id, workspaceId: workspace.id},
                path: [],
                args: %{
                  tableId: table.id,
                  name: "Assignee",
                  type: "person",
                  rank: "a2",
                  config: %{cardinality: "one"}
                }
              },
              %{
                command: "setTableCell",
                pointer: %{
                  table: "table_cell",
                  id: "#{row_id}:#{field_id}",
                  workspaceId: workspace.id
                },
                path: [],
                args: %{tableId: table.id, rowId: row_id, fieldId: field_id, value: [member.id]}
              }
            ]
          }
        ]
      })

    assert %{"status" => "ok"} = json_response(response, 200)
    sync = get(recycle(conn), ~p"/api/sync/table/#{table.id}") |> json_response(200)
    assert Enum.find(sync["values"], &(&1["fieldId"] == field_id))["value"] == [member.id]

    assert %{"name" => "Assigned Member", "active" => true} =
             Enum.find(sync["people"], &(&1["id"] == member.id))
  end

  test "POST transactions creates generated fields and changes per-view visibility", %{conn: conn} do
    workspace = Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "System field workspace"}))

    %{conn: conn, user: user} =
      register_and_log_in_user(conn, %{
        workspace: workspace,
        email: "system-field-transaction@example.local"
      })

    root = Blocks.create_root_page!(workspace, user, "Root")
    table = Blocks.create_child!(root, user, %{type: :table, text: "Table"})

    view =
      Blocks.create_child!(Repo.get!(Block, table.id), user, %{
        type: :table_view,
        text: "View",
        properties: %{"tableBlockId" => table.id}
      })

    row_id = Ecto.UUID.generate()
    created_time_id = Repo.get_by!(Field, table_id: table.id, type: :created_time).id
    unique_id = Repo.get_by!(Field, table_id: table.id, type: :unique_id).id

    conn =
      request(conn, "transactions:submit", %{
        requestId: Ecto.UUID.generate(),
        workspaceId: workspace.id,
        deviceId: "system-field-device",
        transactions: [
          %{
            clientTransactionId: Ecto.UUID.generate(),
            clientCreatedAt: "2026-08-25T12:00:00Z",
            operations: [
              %{
                command: "createTableRow",
                pointer: %{table: "block", id: row_id, workspaceId: workspace.id},
                path: [],
                args: %{tableId: table.id}
              },
              %{
                command: "updateTableField",
                pointer: %{table: "table_field", id: unique_id, workspaceId: workspace.id},
                path: [],
                args: %{tableId: table.id, config: %{prefix: "ISSUE"}}
              },
              %{
                command: "setTableViewFieldVisibility",
                pointer: %{table: "block", id: view.id, workspaceId: workspace.id},
                path: [],
                args: %{tableId: table.id, fieldId: created_time_id, visible: true}
              },
              %{
                command: "reorderTableViewField",
                pointer: %{table: "block", id: view.id, workspaceId: workspace.id},
                path: [],
                args: %{
                  tableId: table.id,
                  fieldId: created_time_id,
                  beforeFieldId: Repo.get_by!(Field, table_id: table.id, type: :title).id
                }
              }
            ]
          }
        ]
      })

    assert %{"status" => "ok"} = json_response(conn, 200)
    assert Repo.get!(Block, view.id).properties["fieldVisibility"] == %{created_time_id => true}
    assert hd(Repo.get!(Block, view.id).properties["fieldOrder"]) == created_time_id

    sync =
      get(recycle(conn), ~p"/api/sync/table/#{table.id}?viewId=#{view.id}") |> json_response(200)

    assert hd(sync["fields"])["id"] == created_time_id

    assert Enum.find(sync["values"], &(&1["fieldId"] == unique_id))["value"] == %{
             "prefix" => "ISSUE",
             "number" => "1"
           }

    assert is_binary(Enum.find(sync["values"], &(&1["fieldId"] == created_time_id))["value"])

    delete_conn =
      request(recycle(conn), "transactions:submit", %{
        requestId: Ecto.UUID.generate(),
        workspaceId: workspace.id,
        deviceId: "system-field-device",
        transactions: [
          %{
            clientTransactionId: Ecto.UUID.generate(),
            clientCreatedAt: "2026-08-25T12:01:00Z",
            operations: [
              %{
                command: "deleteTableField",
                pointer: %{table: "table_field", id: created_time_id, workspaceId: workspace.id},
                path: [],
                args: %{tableId: table.id}
              }
            ]
          }
        ]
      })

    assert %{"status" => "error", "error" => "system fields cannot be deleted"} =
             json_response(delete_conn, 400)

    assert Repo.get!(Field, created_time_id).alive
  end

  # Events are numbered once delivered, which tests don't do: the latest by when it was appended.
  defp latest_event(workspace_id) do
    Repo.one(
      from event in Event,
        where: event.workspace_id == ^workspace_id,
        order_by: [desc: event.inserted_at, desc: event.id],
        limit: 1
    )
  end

  defp relation_transaction_payload(
         workspace_id,
         client_transaction_id,
         command,
         table_id,
         row_id,
         field_id,
         target_row_id
       ) do
    %{
      requestId: Ecto.UUID.generate(),
      workspaceId: workspace_id,
      deviceId: "relation-realtime-device",
      transactions: [
        %{
          clientTransactionId: client_transaction_id,
          clientCreatedAt: "2026-08-26T14:00:00Z",
          operations: [
            relation_operation(
              command,
              workspace_id,
              table_id,
              row_id,
              field_id,
              target_row_id
            )
          ]
        }
      ]
    }
  end

  defp relation_operation(
         command,
         workspace_id,
         %Block{} = table,
         %Block{} = row,
         %Field{} = field,
         target_row_id
       ) do
    relation_operation(command, workspace_id, table.id, row.id, field.id, target_row_id)
  end

  defp relation_operation(command, workspace_id, table_id, row_id, field_id, target_row_id) do
    %{
      command: command,
      pointer: %{
        table: "table_cell",
        id: "#{row_id}:#{field_id}",
        workspaceId: workspace_id
      },
      path: [],
      args: %{
        tableId: table_id,
        rowId: row_id,
        fieldId: field_id,
        targetRowId: target_row_id
      }
    }
  end

  defp text_state(block), do: Map.fetch!(Blocks.text_states([block.id]), block.id)

  defp text_update(text, state \\ nil),
    do: Base.encode64(TextCrdt.put_plain_text(state && %{text_state: state}, text).text_state)

  defp text_update_payload(workspace, block, text, state) do
    %{
      requestId: Ecto.UUID.generate(),
      workspaceId: workspace.id,
      deviceId: "text-device",
      transactions: [
        %{
          clientTransactionId: Ecto.UUID.generate(),
          clientCreatedAt: "2026-10-05T10:00:00Z",
          operations: [
            %{
              command: "textUpdate",
              pointer: %{table: "block", id: block.id, workspaceId: workspace.id},
              path: [],
              args: %{update: text_update(text, state)}
            }
          ]
        }
      ]
    }
  end
end
