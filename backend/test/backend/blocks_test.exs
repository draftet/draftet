defmodule Backend.BlocksTest do
  use Backend.DataCase

  alias Backend.Blocks
  alias Backend.Blocks.Block
  alias Backend.Repo
  alias Backend.Workspaces.Workspace

  test "get_root_page! returns the original workspace root when later parentless pages exist" do
    workspace = Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "Root Workspace"}))
    user = workspace_user_fixture!(workspace, %{email: "blocks-root@example.local"})
    root = Blocks.create_root_page!(workspace, user, "Workspace Root")

    Repo.insert!(
      Block.system_changeset(%Block{}, %{
        workspace_id: workspace.id,
        space_id: root.space_id,
        type: :page,
        alive: true,
        children: [],
        properties: %{},
        created_by: user.id,
        updated_by: user.id
      })
    )

    assert Blocks.get_root_page!(workspace).id == root.id
  end

  test "database constraints reject an actor from another workspace" do
    workspace = workspace_fixture!("Actor Workspace")
    owner = workspace_user_fixture!(workspace, %{account_type: "owner"})
    root = Blocks.create_root_page!(workspace, owner, "Root")

    other_workspace = workspace_fixture!("Other Actor Workspace")
    other_user = workspace_user_fixture!(other_workspace)

    assert_raise Ecto.ConstraintError, fn ->
      Blocks.create_child!(root, other_user, %{type: :page, text: "Cross workspace"})
    end
  end

  test "conversation roots are returned as containing pages" do
    workspace = workspace_fixture!("Conversation Root Workspace")
    owner = workspace_user_fixture!(workspace, %{account_type: "owner"})
    other_member = workspace_user_fixture!(workspace)
    space = Backend.Permissions.ensure_bootstrapped!(workspace)

    conversation =
      Repo.insert!(
        Block.system_changeset(%Block{}, %{
          workspace_id: workspace.id,
          space_id: space.id,
          type: :conversation,
          alive: true,
          children: [],
          properties: %{},
          created_by: owner.id,
          updated_by: owner.id
        })
      )

    assert Blocks.containing_page_ids(workspace.id, [conversation.id]) == [conversation.id]

    event = %Backend.Events.Event{
      id: Ecto.UUID.generate(),
      workspace_id: workspace.id,
      sequence: 1,
      type: "transaction.committed",
      schema_version: 1,
      actor_id: owner.id,
      data: %{
        "blockIds" => [conversation.id],
        "contentChanged" => true,
        "sectionsChanged" => true
      }
    }

    assert {:deliver,
            %{
              type: "page.changed",
              data: %{pageIds: [conversation_id], sectionsChanged: false}
            }} = Backend.WorkspaceDelivery.Projector.project(event, other_member)

    assert conversation_id == conversation.id
  end

  test "table view properties are normalized and validated" do
    table_id = Ecto.UUID.generate()

    changeset =
      Block.changeset(%Block{}, %{
        workspace_id: Ecto.UUID.generate(),
        space_id: Ecto.UUID.generate(),
        type: :table_view,
        alive: true,
        properties: %{
          "tableBlockId" => table_id,
          "viewType" => "grid",
          "fieldOrder" => [Ecto.UUID.generate()],
          "filter" => %{},
          "sort" => []
        }
      })

    assert changeset.valid?
    assert Ecto.Changeset.get_change(changeset, :properties)["tableBlockId"] == table_id
    assert Ecto.Changeset.get_change(changeset, :properties)["viewType"] == "grid"
  end

  test "table view properties default to an unconnected grid view" do
    changeset =
      Block.changeset(%Block{}, %{
        workspace_id: Ecto.UUID.generate(),
        space_id: Ecto.UUID.generate(),
        type: :table_view,
        alive: true,
        properties: %{}
      })

    assert changeset.valid?

    assert Ecto.Changeset.get_change(changeset, :properties) == %{
             "tableBlockId" => nil,
             "viewType" => "grid",
             "fieldOrder" => [],
             "fieldVisibility" => %{},
             "filter" => %{},
             "defaultFilter" => %{},
             "sort" => [],
             "sortLocked" => false,
             "html" => "",
             "groupByFieldId" => nil,
             "hideEmptyGroups" => false,
             "groupOrder" => [],
             "dateFieldId" => nil,
             "endDateFieldId" => nil,
             "calendarRange" => "month",
             "timelineScale" => "month",
             "timelineShowTable" => true,
             "cardSize" => "medium",
             "columnWidths" => %{},
             "frozenColumns" => 0,
             "wrapCells" => false
           }
  end

  test "table views allow html viewType with custom markup up to 2 MiB" do
    table_id = Ecto.UUID.generate()

    changeset =
      Block.changeset(%Block{}, %{
        workspace_id: Ecto.UUID.generate(),
        space_id: Ecto.UUID.generate(),
        type: :table_view,
        alive: true,
        properties: %{
          "tableBlockId" => table_id,
          "viewType" => "html",
          "html" => "<div id=\"root\"></div>"
        }
      })

    assert changeset.valid?
    props = Ecto.Changeset.get_change(changeset, :properties)
    assert props["viewType"] == "html"
    assert props["html"] == "<div id=\"root\"></div>"

    too_big =
      Block.changeset(%Block{}, %{
        workspace_id: Ecto.UUID.generate(),
        space_id: Ecto.UUID.generate(),
        type: :table_view,
        alive: true,
        properties: %{
          "tableBlockId" => table_id,
          "viewType" => "html",
          "html" => String.duplicate("a", 2_097_153)
        }
      })

    refute too_big.valid?
  end

  test "embed blocks accept https URLs and reject unsafe schemes or credentials" do
    valid =
      Block.changeset(%Block{}, %{
        workspace_id: Ecto.UUID.generate(),
        space_id: Ecto.UUID.generate(),
        type: :embed,
        alive: true,
        properties: %{"url" => "https://www.youtube.com/watch?v=dQw4w9WgXcQ", "height" => 480}
      })

    assert valid.valid?
    props = Ecto.Changeset.get_change(valid, :properties)
    assert props["url"] == "https://www.youtube.com/watch?v=dQw4w9WgXcQ"
    assert props["height"] == 480
    assert props["width"] == nil
    assert props["caption"] == ""

    empty =
      Block.changeset(%Block{}, %{
        workspace_id: Ecto.UUID.generate(),
        space_id: Ecto.UUID.generate(),
        type: :embed,
        alive: true,
        properties: %{}
      })

    assert empty.valid?
    assert Ecto.Changeset.get_change(empty, :properties)["height"] == nil
    assert Ecto.Changeset.get_change(empty, :properties)["width"] == nil

    sized =
      Block.changeset(%Block{}, %{
        workspace_id: Ecto.UUID.generate(),
        space_id: Ecto.UUID.generate(),
        type: :embed,
        alive: true,
        properties: %{"url" => "https://example.com", "width" => 65, "height" => 360}
      })

    assert sized.valid?
    assert Ecto.Changeset.get_change(sized, :properties)["width"] == 65

    refute Block.changeset(%Block{}, %{
             workspace_id: Ecto.UUID.generate(),
             space_id: Ecto.UUID.generate(),
             type: :embed,
             alive: true,
             properties: %{"url" => "https://example.com", "width" => 10}
           }).valid?

    assert Block.changeset(%Block{}, %{
             workspace_id: Ecto.UUID.generate(),
             space_id: Ecto.UUID.generate(),
             type: :embed,
             alive: true,
             properties: %{"url" => "https://example.com", "width" => 160}
           }).valid?

    refute Block.changeset(%Block{}, %{
             workspace_id: Ecto.UUID.generate(),
             space_id: Ecto.UUID.generate(),
             type: :embed,
             alive: true,
             properties: %{"url" => "https://example.com", "width" => 300}
           }).valid?

    page_full =
      Block.changeset(%Block{}, %{
        workspace_id: Ecto.UUID.generate(),
        space_id: Ecto.UUID.generate(),
        type: :page,
        alive: true,
        properties: %{"fullWidth" => true}
      })

    assert page_full.valid?
    assert Ecto.Changeset.get_change(page_full, :properties)["fullWidth"] == true

    image_sized =
      Block.changeset(%Block{}, %{
        workspace_id: Ecto.UUID.generate(),
        space_id: Ecto.UUID.generate(),
        type: :image,
        alive: true,
        properties: %{"width" => 60}
      })

    assert image_sized.valid?
    assert Ecto.Changeset.get_change(image_sized, :properties)["width"] == 60

    refute Block.changeset(%Block{}, %{
             workspace_id: Ecto.UUID.generate(),
             space_id: Ecto.UUID.generate(),
             type: :image,
             alive: true,
             properties: %{"width" => 5}
           }).valid?

    for bad_url <- [
          "http://example.com",
          "javascript:alert(1)",
          "data:text/html,<script>alert(1)</script>",
          "https://user:pass@example.com/secret"
        ] do
      bad =
        Block.changeset(%Block{}, %{
          workspace_id: Ecto.UUID.generate(),
          space_id: Ecto.UUID.generate(),
          type: :embed,
          alive: true,
          properties: %{"url" => bad_url}
        })

      refute bad.valid?, "expected #{bad_url} to be rejected"
    end
  end

  test "html blocks hold HTML only; app pages their UI bundles, functions and tables" do
    block = fn type, properties ->
      Block.changeset(%Block{}, %{
        workspace_id: Ecto.UUID.generate(),
        space_id: Ecto.UUID.generate(),
        type: type,
        alive: true,
        properties: properties
      })
    end

    assert Ecto.Changeset.get_change(block.(:html, %{}), :properties) == %{
             "html" => "",
             "height" => nil
           }
    assert block.(:html, %{"html" => "<p>Hi</p>"}).valid?
    refute block.(:html, %{"viewIds" => []}).valid?
    refute block.(:html, %{"html" => String.duplicate("x", 200_001)}).valid?

    assert Ecto.Changeset.get_change(block.(:app, %{}), :properties) ==
             %{"uiHashes" => %{}, "functionsHash" => nil, "tables" => [], "icon" => nil}

    table_id = Ecto.UUID.generate()
    ui_hash = Backend.Apps.Blobs.sha256_hex("<p>App</p>")

    saved =
      block.(:app, %{
        "uiHashes" => %{"index" => ui_hash},
        "tables" => [%{"alias" => "tasks", "tableId" => table_id}]
      })

    assert saved.valid?

    assert Ecto.Changeset.get_change(saved, :properties)["tables"] ==
             [%{"alias" => "tasks", "tableId" => table_id}]

    refute block.(:app, %{"tables" => [%{"alias" => "tasks", "tableId" => "not-a-uuid"}]}).valid?
    refute block.(:app, %{"tables" => [%{"alias" => "1bad", "tableId" => table_id}]}).valid?

    refute block.(:app, %{
             "tables" => [
               %{"alias" => "tasks", "tableId" => table_id},
               %{"alias" => "tasks", "tableId" => Ecto.UUID.generate()}
             ]
           }).valid?

    refute block.(:app, %{"functionsHash" => "not-a-sha256"}).valid?
    refute block.(:app, %{"uiHashes" => %{"index" => "not-a-sha256"}}).valid?
    refute block.(:app, %{"functions" => "export const x = 1;"}).valid?
    refute block.(:app, %{"ui" => %{"main" => "<p>inline</p>"}}).valid?
    refute block.(:app, %{"script" => "x"}).valid?
  end

  test "table view properties support core layouts and layout settings" do
    field_id = Ecto.UUID.generate()

    for layout <- ~w(grid board list calendar gallery timeline html) do
      cs =
        Block.changeset(%Block{}, %{
          workspace_id: Ecto.UUID.generate(),
          space_id: Ecto.UUID.generate(),
          type: :table_view,
          alive: true,
          properties: %{
            "viewType" => layout,
            "groupByFieldId" => field_id,
            "hideEmptyGroups" => true,
            "dateFieldId" => field_id,
            "calendarRange" => "week",
            "timelineScale" => "quarter",
            "timelineShowTable" => false,
            "cardSize" => "large"
          }
        })

      assert cs.valid?, "expected #{layout} layout to be valid"
    end

    refute Block.changeset(%Block{}, %{
             workspace_id: Ecto.UUID.generate(),
             space_id: Ecto.UUID.generate(),
             type: :table_view,
             alive: true,
             properties: %{"viewType" => "gallery", "cardSize" => "huge"}
           }).valid?

    refute Block.changeset(%Block{}, %{
             workspace_id: Ecto.UUID.generate(),
             space_id: Ecto.UUID.generate(),
             type: :table_view,
             alive: true,
             properties: %{"viewType" => "timeline", "timelineScale" => "decade"}
           }).valid?

    assert Block.changeset(%Block{}, %{
             workspace_id: Ecto.UUID.generate(),
             space_id: Ecto.UUID.generate(),
             type: :table_view,
             alive: true,
             properties: %{"viewType" => "board", "groupOrder" => ["done", "todo", "__none__"]}
           }).valid?

    refute Block.changeset(%Block{}, %{
             workspace_id: Ecto.UUID.generate(),
             space_id: Ecto.UUID.generate(),
             type: :table_view,
             alive: true,
             properties: %{"viewType" => "board", "groupOrder" => ["done", "done"]}
           }).valid?
  end

  test "table view properties reject invalid metadata" do
    changeset =
      Block.changeset(%Block{}, %{
        workspace_id: Ecto.UUID.generate(),
        space_id: Ecto.UUID.generate(),
        type: :table_view,
        alive: true,
        properties: %{"tableBlockId" => "not-a-uuid", "viewType" => "unknown", "extra" => true}
      })

    refute changeset.valid?
    assert {"invalid", _details} = changeset.errors[:properties]
  end

  test "table view properties reject duplicate field order entries" do
    field_id = Ecto.UUID.generate()

    changeset =
      Block.changeset(%Block{}, %{
        workspace_id: Ecto.UUID.generate(),
        space_id: Ecto.UUID.generate(),
        type: :table_view,
        alive: true,
        properties: %{"fieldOrder" => [field_id, field_id]}
      })

    refute changeset.valid?
    assert {"invalid", _details} = changeset.errors[:properties]
  end
end
