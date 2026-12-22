# Development data: one workspace, two users who can both edit, a few pages and tables.
#
#     mix run priv/repo/seeds.exs
#
# Sign in with workspace `test`, email `test@example.com` or `test2@example.com`, password `test`.
# Running it again does nothing once the workspace exists.

defmodule Backend.Seeds do
  import Ecto.Query

  alias Backend.{Accounts, Operations, Permissions, Repo, Tables, TextCrdt, Workspaces}
  alias Backend.Accounts.{AuthIdentity, PasswordCredential}
  alias Backend.Permissions.Role

  @slug "test"
  @password "test"

  def run do
    if Workspaces.get_workspace_by_identifier(@slug) do
      IO.puts("Seeds: workspace #{inspect(@slug)} exists, nothing to do")
    else
      seed!()
    end
  end

  defp seed! do
    {:ok, {test, workspace, _identity, _root}} =
      Accounts.register_workspace(%{
        name: "Test",
        email: "test@example.com",
        password: String.duplicate(@password, 3),
        workspace_name: "Test Workspace",
        workspace_slug: @slug
      })

    {:ok, {test2, _identity}} =
      Accounts.register_workspace_user(workspace, %{
        name: "Test 2",
        email: "test2@example.com",
        password: String.duplicate(@password, 3)
      })

    # Real passwords need 12 characters; dev users get the short one directly.
    for user <- [test, test2], do: put_short_password!(user)

    space = Permissions.first_shared_space!(workspace.id)
    editor = Repo.get_by!(Role, workspace_id: workspace.id, seed_key: "editor")

    {:ok, _binding} =
      Permissions.create_binding(test, workspace, %{
        principal_type: "user",
        principal_id: test2.id,
        role_id: editor.id,
        scope_type: "space",
        scope_id: space.id,
        applies_to_children: true
      })

    seed_pages!(workspace, test, space)
    seed_tasks!(workspace, test, space)
    seed_reading_list!(workspace, test2, space)
    seed_team_tasks!(workspace, test, test2, space)

    IO.puts("""
    Seeds: workspace #{inspect(@slug)}
      test@example.com  / #{@password} (owner)
      test2@example.com / #{@password} (editor)
    """)
  end

  defp put_short_password!(user) do
    identity = Repo.get_by!(AuthIdentity, workspace_user_id: user.id, type: "password")
    hash = Pbkdf2.hash_pwd_salt(@password, digest: :sha256)

    {1, _} =
      from(credential in PasswordCredential, where: credential.auth_identity_id == ^identity.id)
      |> Repo.update_all(set: [hashed_password: hash])
  end

  defp seed_pages!(workspace, user, space) do
    welcome = top_level!(workspace, user, space, "page", "Welcome")

    blocks!(workspace, user, welcome, [
      {"heading_1", "Welcome to the test workspace"},
      {"text", "Seeded development data. Edit freely; `mix ecto.reset` brings it back."},
      {"heading_2", "Signing in"},
      {"bullet_list", "test@example.com, password test (owner)"},
      {"bullet_list", "test2@example.com, password test (editor)"},
      {"todo", "Open this page as both users and edit it at the same time"},
      {"quote", "Two users on one page is the quickest way to see live updates."}
    ])

    notes = top_level!(workspace, user, space, "page", "Project notes")

    blocks!(workspace, user, notes, [
      {"text", "Notes that link to sub-pages."},
      {"heading_2", "Open questions"},
      {"numbered_list", "How should offline edits merge with branch edits?"},
      {"numbered_list", "Which table views do we need first?"}
    ])

    meeting = child_page!(workspace, user, notes, "Weekly meeting")

    blocks!(workspace, user, meeting, [
      {"todo", "Review last week's tasks"},
      {"todo", "Plan the next release"},
      {"code", "mix test && npm run check"}
    ])
  end

  defp seed_tasks!(workspace, user, space) do
    table = table!(workspace, user, space, "Tasks")
    title = Tables.ensure_required_fields!(workspace.id, user.id, table).id

    status = field!(workspace, user, table, "Status", "select", "a1")
    todo = option!(workspace, user, table, status, "To do", "gray", "a0")

    view!(workspace, user, table, "To do", %{
      fieldId: status,
      operator: "equals",
      value: todo
    })

    doing = option!(workspace, user, table, status, "Doing", "blue", "a1")
    done = option!(workspace, user, table, status, "Done", "green", "a2")
    due = field!(workspace, user, table, "Due", "datetime", "a2")
    estimate = field!(workspace, user, table, "Estimate", "number", "a3")
    urgent = field!(workspace, user, table, "Urgent", "boolean", "a4")
    notes = field!(workspace, user, table, "Notes", "text", "a5")

    rows = [
      {"Set up the dev server", done, "2026-10-01", "2", false, "Postgres in Docker"},
      {"Seed development data", done, "2026-10-05", "1", false, nil},
      {"Offline merge for tables", doing, "2026-10-24", "5", true, "Cells first, then rows"},
      {"Relations between tables", todo, "2026-11-02", "3", false, nil},
      {"Board view", todo, "2026-11-15", "8", false, "Group by Status"}
    ]

    for {name, option, date, hours, flag, note} <- rows do
      row = row!(workspace, user, table)
      due_ms = DateTime.new!(Date.from_iso8601!(date), ~T[00:00:00], "Etc/UTC") |> DateTime.to_unix(:millisecond)

      submit!(workspace, user, [
        cell(workspace, table, row, title, name),
        cell(workspace, table, row, status, option),
        cell(workspace, table, row, due, due_ms),
        cell(workspace, table, row, estimate, hours),
        cell(workspace, table, row, urgent, flag),
        cell(workspace, table, row, notes, note)
      ])
    end
  end

  defp seed_reading_list!(workspace, user, space) do
    table = table!(workspace, user, space, "Reading list")
    title = Tables.ensure_required_fields!(workspace.id, user.id, table).id
    author = field!(workspace, user, table, "Author", "text", "a1")
    read = field!(workspace, user, table, "Read", "boolean", "a2")

    for {name, by, done?} <- [
          {"Designing Data-Intensive Applications", "Martin Kleppmann", true},
          {"A Conflict-Free Replicated JSON Datatype", "Kleppmann, Beresford", false},
          {"Programming Phoenix LiveView", "Tate, DeBenedetto", false}
        ] do
      row = row!(workspace, user, table)

      submit!(workspace, user, [
        cell(workspace, table, row, title, name),
        cell(workspace, table, row, author, by),
        cell(workspace, table, row, read, done?)
      ])
    end
  end

  # A table in the owner's private space, shared with the other user, with a "My tasks" view
  # filtered to the current user.
  defp seed_team_tasks!(workspace, owner, assignee, space) do
    private = Permissions.ensure_personal_space!(workspace, owner.id)
    table = table!(workspace, owner, private, "Team tasks")
    viewer = Repo.get_by!(Role, workspace_id: workspace.id, seed_key: "viewer")

    {:ok, _binding} =
      Permissions.create_binding(owner, workspace, %{
        principal_type: "user",
        principal_id: assignee.id,
        role_id: viewer.id,
        scope_type: "resource",
        scope_id: table,
        applies_to_children: true
      })

    # Pages of a private space are listed in the owner's private section.
    Backend.Sidebar.add_page_to_private!(workspace, owner, table)
    title = Tables.ensure_required_fields!(workspace.id, owner.id, table).id
    person = field!(workspace, owner, table, "Assignee", "person", "a1")
    status = field!(workspace, owner, table, "Status", "select", "a2")
    todo = option!(workspace, owner, table, status, "To do", "gray", "a0")
    done = option!(workspace, owner, table, status, "Done", "green", "a1")

    for {name, user, option} <- [
          {"Write the release notes", assignee, todo},
          {"Review the sync protocol", assignee, done},
          {"Plan the offsite", owner, todo},
          {"Renew the certificates", owner, done},
          {"Update the onboarding guide", assignee, todo}
        ] do
      row = row!(workspace, owner, table)

      submit!(workspace, owner, [
        cell(workspace, table, row, title, name),
        cell(workspace, table, row, person, [user.id]),
        cell(workspace, table, row, status, option)
      ])
    end

    view =
      view!(workspace, owner, table, "My tasks", %{
        fieldId: person,
        operator: "contains",
        value: %{dynamic: "current_user"}
      })

    # A shared page that embeds the view: each user sees their own tasks in it.
    page = top_level!(workspace, owner, space, "page", "My work")
    blocks!(workspace, owner, page, [{"text", "Tasks assigned to you in Team tasks:"}])
    embed = Ecto.UUID.generate()

    submit!(workspace, owner, [
      set(workspace, embed, "database_view", "", %{properties: %{viewId: view}})
      | attach(workspace, page, embed)
    ])
  end

  defp view!(workspace, user, table, name, filter) do
    view = Ecto.UUID.generate()

    submit!(workspace, user, [
      set(workspace, view, "table_view", name, %{
        properties: %{
          tableBlockId: table,
          viewType: "grid",
          fieldOrder: [],
          fieldVisibility: %{},
          filter: filter,
          sort: []
        }
      }),
      op(workspace, "setParent", "block", view, [], %{parentId: table}),
      op(workspace, "listAfter", "block", table, ["children"], %{id: view})
    ])

    view
  end

  # The same operations the web client sends (apps/web/src/services.ts).

  defp top_level!(workspace, user, space, type, title) do
    id = Ecto.UUID.generate()

    submit!(workspace, user, [
      set(workspace, id, type, title, %{space_id: space.id, parent_id: nil})
    ])

    id
  end

  defp child_page!(workspace, user, parent_id, title) do
    id = Ecto.UUID.generate()

    submit!(workspace, user, [
      set(workspace, id, "page", title, %{}) | attach(workspace, parent_id, id)
    ])

    id
  end

  defp blocks!(workspace, user, parent_id, blocks) do
    operations =
      Enum.flat_map(blocks, fn {type, text} ->
        id = Ecto.UUID.generate()
        [set(workspace, id, type, text, %{}) | attach(workspace, parent_id, id)]
      end)

    submit!(workspace, user, operations)
  end

  defp table!(workspace, user, space, title) do
    table = Ecto.UUID.generate()
    view = Ecto.UUID.generate()

    submit!(workspace, user, [
      set(workspace, table, "table", title, %{space_id: space.id, parent_id: nil}),
      set(workspace, view, "table_view", title, %{
        properties: %{
          tableBlockId: table,
          viewType: "grid",
          fieldOrder: [],
          fieldVisibility: %{},
          filter: %{},
          sort: []
        }
      }),
      op(workspace, "setParent", "block", view, [], %{parentId: table}),
      op(workspace, "insertChildrenAfter", "block", table, ["children"], %{ids: [view]})
    ])

    table
  end

  defp field!(workspace, user, table, name, type, rank) do
    id = Ecto.UUID.generate()

    submit!(workspace, user, [
      op(workspace, "createTableField", "table_field", id, [], %{
        tableId: table,
        name: name,
        type: type,
        rank: rank,
        config: %{}
      })
    ])

    id
  end

  defp option!(workspace, user, table, field, name, color, rank) do
    id = Ecto.UUID.generate()

    submit!(workspace, user, [
      op(workspace, "createTableFieldOption", "table_field_option", id, [], %{
        tableId: table,
        fieldId: field,
        name: name,
        color: color,
        rank: rank
      })
    ])

    id
  end

  defp row!(workspace, user, table) do
    id = Ecto.UUID.generate()

    submit!(workspace, user, [op(workspace, "createTableRow", "block", id, [], %{tableId: table})])

    id
  end

  defp cell(workspace, table, row, field, value) do
    op(workspace, "setTableCell", "table_cell", "#{row}:#{field}", [], %{
      tableId: table,
      rowId: row,
      fieldId: field,
      value: value
    })
  end

  defp set(workspace, id, type, text, extra) do
    op(
      workspace,
      "set",
      "block",
      id,
      [],
      Map.merge(
        %{
          id: id,
          type: type,
          workspace_id: workspace.id,
          alive: true,
          children: [],
          properties: %{},
          textState: Base.encode64(TextCrdt.put_plain_text(text).text_state)
        },
        extra
      )
    )
  end

  defp attach(workspace, parent_id, id) do
    [
      op(workspace, "setParent", "block", id, [], %{parentId: parent_id}),
      op(workspace, "listAfter", "block", parent_id, ["children"], %{id: id})
    ]
  end

  defp op(workspace, command, table, id, path, args) do
    %{
      "command" => command,
      "pointer" => %{"table" => table, "id" => id, "workspaceId" => workspace.id},
      "path" => path,
      "args" => stringify(args)
    }
  end

  defp stringify(%{} = map) when not is_struct(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), stringify(value)} end)

  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)
  defp stringify(value), do: value

  defp submit!(workspace, user, operations) do
    Operations.submit!(
      %{
        "workspaceId" => workspace.id,
        "requestId" => Ecto.UUID.generate(),
        "deviceId" => "seeds",
        "transactions" => [
          %{
            "clientTransactionId" => Ecto.UUID.generate(),
            "clientCreatedAt" => DateTime.to_iso8601(DateTime.utc_now()),
            "operations" => operations
          }
        ]
      },
      user
    )
  end
end

Backend.Seeds.run()
