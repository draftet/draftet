defmodule Backend.TableSyncTest do
  # The change log reads committed transactions, so these tests commit for real (no sandbox
  # transaction) and delete their workspace afterwards.
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Backend.{Accounts, Blocks, Repo, TableSync, Tables}
  alias Backend.Blocks.Block
  alias Backend.Workspaces.Workspace

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(Repo, :auto)
    suffix = System.unique_integer([:positive])

    {:ok, {user, workspace, _identity, root}} =
      Accounts.register_workspace(%{
        name: "Table Sync",
        email: "table-sync-#{suffix}@example.local",
        password: "very-secure-password",
        workspace_name: "Table Sync #{suffix}"
      })

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.mode(Repo, :auto)
      Repo.delete_all(from w in Workspace, where: w.id == ^workspace.id)
      Ecto.Adapters.SQL.Sandbox.mode(Repo, :manual)
    end)

    table = Blocks.create_child!(root, user, %{type: :table, text: "Table"})

    title = Tables.ensure_required_fields!(workspace.id, user.id, table.id)

    notes =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => "Notes",
        "type" => "text",
        "rank" => "b0",
        "config" => %{}
      })

    rows =
      for index <- 1..5 do
        row =
          Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{
            "tableId" => table.id
          })

        set!(workspace, user, table, row.id, notes, "Note #{index}")
        row
      end

    %{
      workspace: workspace,
      user: user,
      root: root,
      table: table,
      title: title,
      notes: notes,
      rows: rows
    }
  end

  test "loads a table in parts, with its schema and a cursor first", context do
    assert {:ok, first} = TableSync.load(context.user, context.table.id, nil, 2)
    assert first.hasMore and length(first.rows) == 2 and is_binary(first.cursor)
    notes = Enum.find(first.fields, &(&1.id == context.notes.id))
    assert is_integer(notes.n)

    assert Enum.all?(first.rows, fn [id, rank, _title, created_at, created_by | _] = row ->
             is_binary(id) and is_integer(rank) and is_binary(created_at) and
               created_by == context.user.id and
               Map.has_key?(cells(row), Integer.to_string(notes.n))
           end)

    assert Enum.map(first.people, & &1.id) == [context.user.id]

    rest = load_rest(context, first.after)
    ids = Enum.map(first.rows ++ rest, &hd/1)

    assert Enum.sort(ids) == context.rows |> Enum.map(& &1.id) |> Enum.sort()
    assert length(ids) == length(Enum.uniq(ids))
  end

  test "changes since a cursor send just what changed: one field, or the row gone", context do
    {:ok, %{cursor: cursor}} = TableSync.load(context.user, context.table.id, nil)
    [first, second | _] = context.rows

    set!(context.workspace, context.user, context.table, first.id, context.notes, "Edited")
    assert {:ok, changes} = TableSync.changes(context.user, context.table.id, cursor)

    # The row comes whole for its last edit, its cell on its own.
    assert [[first_id | _]] = changes.rows
    assert first_id == first.id
    assert changes.cells == [%{n: context.notes.number, rows: [[first.id, "Edited"]]}]
    assert changes.removed == [] and changes.fields == nil

    Tables.delete_row!(context.workspace.id, context.user.id, second.id, %{
      "tableId" => context.table.id
    })

    assert {:ok, later} = TableSync.changes(context.user, context.table.id, changes.cursor)
    assert second.id in later.removed

    assert {:ok, %{rows: [], cells: [], removed: []}} =
             TableSync.changes(context.user, context.table.id, later.cursor)
  end

  test "a transaction open during the load brings its own changes, not those before the load",
       context do
    [early, open | _] = context.rows
    test = self()

    task =
      Task.async(fn ->
        Repo.transaction(fn ->
          Repo.query!("SELECT pg_current_xact_id()")
          send(test, :open)
          receive do: (:write -> :ok)
          set!(context.workspace, context.user, context.table, open.id, context.notes, "Late")
          send(test, :written)
          receive do: (:commit -> :ok)
        end)
      end)

    assert_receive :open, 5_000
    set!(context.workspace, context.user, context.table, early.id, context.notes, "Early")
    send(task.pid, :write)
    assert_receive :written, 5_000

    {:ok, part} = TableSync.load(context.user, context.table.id, nil)

    assert {:ok, %{rows: [], cells: [], removed: []} = changes} =
             TableSync.changes(context.user, context.table.id, part.cursor)

    send(task.pid, :commit)
    Task.await(task)

    for cursor <- [part.cursor, changes.cursor] do
      assert {:ok, later} = TableSync.changes(context.user, context.table.id, cursor)
      assert later.cells == [%{n: context.notes.number, rows: [[open.id, "Late"]]}]
      assert Enum.map(later.rows, &hd/1) -- [open.id] == []
    end
  end

  test "rows restricted on their own aren't sent", context do
    {:ok, {member, _identity}} =
      Accounts.register_workspace_user(context.workspace, %{
        name: "Member",
        email: "table-sync-row-#{System.unique_integer([:positive])}@example.local",
        password: "very-secure-password",
        account_type: "member"
      })

    [secret | _] = context.rows
    every_row_view!(context)

    {:ok, _} =
      Backend.Permissions.update_resource(context.user, Repo.get!(Block, secret.id), %{
        permissionMode: "restricted"
      })

    {:ok, part} = TableSync.load(member, context.table.id, nil)
    ids = Enum.map(part.rows, &hd/1)
    refute secret.id in ids
    assert length(ids) == length(context.rows) - 1
  end

  test "relations show and link only rows the user can see", context do
    [source, secret, open | _] = context.rows

    relation =
      Tables.create_field!(context.workspace.id, context.user.id, Ecto.UUID.generate(), %{
        "tableId" => context.table.id,
        "name" => "Related",
        "type" => "relation",
        "rank" => "c0",
        "config" => %{"targetTableId" => context.table.id, "cardinality" => "many"}
      })

    set!(context.workspace, context.user, context.table, source.id, relation, [secret.id, open.id])

    restrict!(context, secret)
    member = member!(context)
    every_row_view!(context)
    key = Integer.to_string(relation.number)

    {:ok, %{rows: rows, cursor: cursor}} = TableSync.load(member, context.table.id, nil)
    row = Enum.find(rows, &(hd(&1) == source.id))
    assert cells(row)[key] == [open.id]

    set!(context.workspace, context.user, context.table, source.id, relation, [secret.id])
    {:ok, changes} = TableSync.changes(member, context.table.id, cursor)
    assert [%{rows: [[_, nil]]}] = Enum.filter(changes.cells, &(&1.n == relation.number))

    values =
      Tables.serialize_row_properties(context.workspace.id, source.id, member).values

    assert Enum.find(values, &(&1.fieldId == relation.id)) == nil

    payload = %{
      "transactions" => [
        %{
          "operations" => [
            %{
              "command" => "setTableCell",
              "pointer" => %{"table" => "table_cell", "id" => "#{source.id}:#{relation.id}"},
              "path" => [],
              "args" => %{
                "tableId" => context.table.id,
                "rowId" => source.id,
                "fieldId" => relation.id,
                "value" => [open.id, secret.id]
              }
            }
          ]
        }
      ]
    }

    assert {:error, {:forbidden, %{capability: "view"}}} =
             Backend.Authz.authorize_transactions(member, context.workspace, payload)

    assert :ok = Backend.Authz.authorize_transactions(context.user, context.workspace, payload)
  end

  test "users learn the ids only of rows they could see", context do
    [secret, shared, dropped, purged | _] = context.rows
    restrict!(context, secret)
    restrict!(context, shared)
    member = member!(context)
    every_row_view!(context)
    {:ok, %{cursor: cursor}} = TableSync.load(member, context.table.id, nil)

    # A row they never saw changes or goes: nothing.
    set!(context.workspace, context.user, context.table, secret.id, context.notes, "Edited")
    delete!(context, secret)
    assert {:ok, changes} = TableSync.changes(member, context.table.id, cursor)
    assert changes.rows == [] and changes.cells == [] and changes.removed == []

    # A row shared with them comes, though its block didn't change.
    {:ok, %{cursor: cursor}} = TableSync.load(member, context.table.id, nil)
    share!(context, shared, member)
    assert {:ok, changes} = TableSync.changes(member, context.table.id, cursor)
    assert Enum.map(changes.rows, &hd/1) == [shared.id]

    # Rows they lose, see deleted or deleted for good go.
    restrict!(context, dropped)
    delete!(context, purged)

    Tables.permanently_delete_row!(context.workspace.id, context.user.id, purged.id, %{
      "tableId" => context.table.id
    })

    assert {:ok, later} = TableSync.changes(member, context.table.id, changes.cursor)
    assert Enum.sort(later.removed) == Enum.sort([dropped.id, purged.id])
  end

  test "a view's manual order comes with its rows and its changes", context do
    view =
      Blocks.create_child!(Repo.get!(Block, context.table.id), context.user, %{
        type: :table_view,
        text: "Table",
        properties: %{"viewType" => "grid", "tableBlockId" => context.table.id}
      })

    {:ok, %{cursor: cursor}} = TableSync.load(context.user, context.table.id, nil)
    [first, _second, third | _] = context.rows

    Tables.reorder_row!(context.workspace.id, context.user.id, third.id, %{
      "tableId" => context.table.id,
      "viewId" => view.id,
      "beforeRowId" => first.id
    })

    assert {:ok, changes} = TableSync.changes(context.user, context.table.id, cursor)
    assert [%{view: view_id, rows: [[row_id, rank]]}] = changes.positions
    assert {view_id, row_id} == {view.id, third.id} and is_integer(rank)

    {:ok, part} = TableSync.load(context.user, context.table.id, nil)
    assert [[^view_id, ^row_id, ^rank]] = part.positions
  end

  test "a field's number isn't reused after it's deleted", context do
    create = fn name ->
      Tables.create_field!(context.workspace.id, context.user.id, Ecto.UUID.generate(), %{
        "tableId" => context.table.id,
        "name" => name,
        "type" => "text",
        "rank" => "z#{name}",
        "config" => %{}
      })
    end

    first = create.("First")
    Repo.delete!(first)
    second = create.("Second")
    assert second.number > first.number
  end

  test "a cursor older than the log's entries loads the table again", context do
    old = System.os_time(:second) - 31 * 24 * 3600

    assert {:ok, %{reload: true}} =
             TableSync.changes(context.user, context.table.id, "x.1.#{old}.all")

    assert {:error, :invalid_cursor} = TableSync.changes(context.user, context.table.id, "x.y")
  end

  test "only users who can view the table keep it", context do
    {:ok, {member, _identity}} =
      Accounts.register_workspace_user(context.workspace, %{
        name: "Member",
        email: "table-sync-member-#{System.unique_integer([:positive])}@example.local",
        password: "very-secure-password",
        account_type: "member"
      })

    {:ok, _} =
      Backend.Permissions.update_resource(context.user, Repo.get!(Block, context.root.id), %{
        permissionMode: "restricted"
      })

    assert {:error, :not_found} = TableSync.load(member, context.table.id, nil)
  end

  test "table viewers sync all non-restricted rows without view filters, and follow changes",
       context do
    member = member!(context)

    {:ok, _} =
      Backend.Permissions.update_resource(context.user, Repo.get!(Block, context.root.id), %{
        permissionMode: "restricted"
      })

    assert {:error, :not_found} = TableSync.load(member, context.table.id, nil)

    [visible_row, restricted_row | _] = context.rows
    restrict!(context, restricted_row)

    # Share the database as Viewer with `member`: whole-table sync skips individually restricted rows.
    share!(context, Repo.get!(Block, context.table.parent_id), member)

    assert {:ok, part} = TableSync.load(member, context.table.id, nil)
    synced_ids = Enum.map(part.rows, &hd/1)
    assert visible_row.id in synced_ids
    refute restricted_row.id in synced_ids
    assert part.viewFilters == %{}

    # Editing a visible row sends the cell delta; editing a restricted row stays hidden.
    set!(context.workspace, context.user, context.table, visible_row.id, context.notes, "Public")

    set!(
      context.workspace,
      context.user,
      context.table,
      restricted_row.id,
      context.notes,
      "Secret"
    )

    assert {:ok, changes} = TableSync.changes(member, context.table.id, part.cursor)
    assert changes.reload == false
    sent = Jason.encode!(changes)
    assert sent =~ visible_row.id
    refute sent =~ restricted_row.id
  end

  # Who can view the table reads it through its views: one shows every row.
  defp every_row_view!(context) do
    Blocks.create_child!(Repo.get!(Block, context.table.parent_id), context.user, %{
      type: :table_view,
      text: "Every row",
      properties: %{"viewType" => "grid", "tableBlockId" => context.table.id}
    })
  end

  defp member!(context) do
    {:ok, {member, _identity}} =
      Accounts.register_workspace_user(context.workspace, %{
        name: "Member",
        email: "table-sync-ids-#{System.unique_integer([:positive])}@example.local",
        password: "very-secure-password",
        account_type: "member"
      })

    member
  end

  test "SCIM group revocation and changing_access fallback force kept tables to reload",
       context do
    member = member!(context)

    row =
      Tables.create_row!(context.workspace.id, context.user.id, Ecto.UUID.generate(), %{
        "tableId" => context.table.id
      })

    restrict!(context, row)

    viewer =
      Repo.get_by!(Backend.Permissions.Role,
        workspace_id: context.workspace.id,
        seed_key: "viewer"
      )

    {:ok, group} =
      Backend.Accounts.SCIM.create_group(context.workspace, %{
        "displayName" => "Restricted Row Viewers",
        "members" => [%{"value" => member.id}]
      })

    {:ok, _binding} =
      Backend.Permissions.create_binding(context.user, context.workspace, %{
        principalType: "group",
        principalId: group.id,
        roleId: viewer.id,
        scopeType: "resource",
        scopeId: row.id
      })

    {:ok, initial} = TableSync.load(member, context.table.id, nil)
    assert Enum.any?(initial.rows, &(hd(&1) == row.id))

    # SCIM removes user from group -> TableSync.changes returns reload: true
    {:ok, _} =
      Backend.Accounts.SCIM.replace_group(context.workspace, group.id, %{
        "displayName" => "Restricted Row Viewers",
        "members" => []
      })

    assert {:ok, %{reload: true}} = TableSync.changes(member, context.table.id, initial.cursor)

    # After reload, restricted row is gone
    {:ok, reloaded} = TableSync.load(member, context.table.id, nil)
    refute Enum.any?(reloaded.rows, &(hd(&1) == row.id))

    # Direct share then changing_access fallback also triggers reload: true
    prev = Application.get_env(:backend, :page_access_loss_max_pairs)
    Application.put_env(:backend, :page_access_loss_max_pairs, 0)

    try do
      {:ok, direct} =
        Backend.Permissions.create_binding(context.user, context.workspace, %{
          principalType: "user",
          principalId: member.id,
          roleId: viewer.id,
          scopeType: "resource",
          scopeId: row.id
        })

      {:ok, loaded_with_row} = TableSync.load(member, context.table.id, nil)
      assert Enum.any?(loaded_with_row.rows, &(hd(&1) == row.id))

      {:ok, _} = Backend.Permissions.delete_binding(context.user, direct)

      assert {:ok, %{reload: true}} =
               TableSync.changes(member, context.table.id, loaded_with_row.cursor)
    after
      if is_nil(prev),
        do: Application.delete_env(:backend, :page_access_loss_max_pairs),
        else: Application.put_env(:backend, :page_access_loss_max_pairs, prev)
    end
  end

  defp restrict!(context, row) do
    {:ok, _} =
      Backend.Permissions.update_resource(context.user, Repo.get!(Block, row.id), %{
        permissionMode: "restricted"
      })
  end

  defp share!(context, row, member) do
    viewer =
      Repo.get_by!(Backend.Permissions.Role,
        workspace_id: context.workspace.id,
        seed_key: "viewer"
      )

    {:ok, _} =
      Backend.Permissions.create_binding(context.user, context.workspace, %{
        principalType: "user",
        principalId: member.id,
        roleId: viewer.id,
        scopeType: "resource",
        scopeId: row.id,
        appliesToChildren: true
      })
  end

  defp delete!(context, row) do
    Tables.delete_row!(context.workspace.id, context.user.id, row.id, %{
      "tableId" => context.table.id
    })
  end

  defp cells(row), do: row |> List.last() |> Jason.encode!() |> Jason.decode!()

  defp load_rest(context, after_id) do
    {:ok, part} = TableSync.load(context.user, context.table.id, after_id, 2)
    if part.hasMore, do: part.rows ++ load_rest(context, part.after), else: part.rows
  end

  defp set!(workspace, user, table, row_id, field, value) do
    Tables.set_cell!(workspace.id, user.id, %{
      "tableId" => table.id,
      "rowId" => row_id,
      "fieldId" => field.id,
      "value" => value
    })
  end
end
