defmodule BackendWeb.Requests.CellConflictsTest do
  use BackendWeb.ConnCase

  alias Backend.{Blocks, Repo, Tables}
  alias Backend.Tables.{Field, RowValues}
  alias Backend.Workspaces.Workspace

  setup %{conn: conn} do
    workspace = Repo.insert!(Workspace.changeset(%Workspace{}, %{name: "Conflicts"}))

    %{conn: conn, user: user} =
      register_and_log_in_user(conn, %{workspace: workspace, email: "conflicts@example.local"})

    root = Blocks.create_root_page!(workspace, user, "Root")
    table = Blocks.create_child!(root, user, %{type: :table, text: "Products"})
    title = Repo.get_by!(Field, table_id: table.id, type: :title, alive: true)

    row =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => table.id})

    ctx = %{conn: conn, workspace: workspace, user: user, table: table, title: title, row: row}
    Map.merge(ctx, %{text: field!(ctx, "Notes", "text"), number: field!(ctx, "Amount", "number")})
  end

  test "an edit of an unchanged cell is written, without a conflict", ctx do
    set!(ctx, ctx.text, "seen")
    assert %{"cellConflicts" => false} = submit(ctx, [edit(ctx, ctx.text, "mine", "seen")])
    assert value(ctx, ctx.text) == "mine"
    assert conflicts(ctx) == []
  end

  test "an edit of a cell changed meanwhile leaves it and is kept for its author", ctx do
    set!(ctx, ctx.text, "theirs")
    set!(ctx, ctx.title, "Row")

    assert %{"cellConflicts" => true} = submit(ctx, [edit(ctx, ctx.text, "mine", "seen")])
    assert value(ctx, ctx.text) == "theirs"

    assert [
             %{
               "value" => "mine",
               "current" => "theirs",
               "available" => true,
               "rowTitle" => "Row",
               "fieldName" => "Notes",
               "tableName" => "Products"
             }
           ] = conflicts(ctx)
  end

  test "titles, numbers and emptied cells conflict too; equal values don't", ctx do
    set!(ctx, ctx.title, "Theirs")
    set!(ctx, ctx.number, "10.0")

    assert %{"cellConflicts" => false} =
             submit(ctx, [
               edit(ctx, ctx.title, "Theirs", nil),
               edit(ctx, ctx.number, "10", "3")
             ])

    assert %{"cellConflicts" => true} =
             submit(ctx, [edit(ctx, ctx.title, "Mine", nil), edit(ctx, ctx.number, nil, "3")])

    assert title(ctx) == "Theirs"
    assert Decimal.equal?(value(ctx, ctx.number), 10)
    assert conflicts(ctx) |> Enum.map(& &1["value"]) |> Enum.sort() == [nil, "Mine"]
  end

  test "successive edits leave the last one; one back to the start leaves none", ctx do
    set!(ctx, ctx.text, "theirs")
    submit(ctx, [edit(ctx, ctx.text, "one", "seen")])
    submit(ctx, [edit(ctx, ctx.text, "two", "one")])
    assert [%{"value" => "two"}] = conflicts(ctx)

    submit(ctx, [edit(ctx, ctx.text, "seen", "two")])
    assert conflicts(ctx) == []
    assert value(ctx, ctx.text) == "theirs"
  end

  test "several edits of a cell in one transaction build on the first one's base", ctx do
    set!(ctx, ctx.text, "seen")
    submit(ctx, [edit(ctx, ctx.text, "one", "seen"), edit(ctx, ctx.text, "two", "one")])
    assert value(ctx, ctx.text) == "two"
  end

  test "edits from two devices are both kept", ctx do
    set!(ctx, ctx.text, "theirs")
    submit(ctx, [edit(ctx, ctx.text, "phone", "seen")])
    submit(ctx, [edit(ctx, ctx.text, "laptop", "seen")])
    assert conflicts(ctx) |> Enum.map(& &1["value"]) |> Enum.sort() == ["laptop", "phone"]
  end

  test "a transaction sent again says so again and adds nothing", ctx do
    set!(ctx, ctx.text, "theirs")
    payload = payload(ctx, [edit(ctx, ctx.text, "mine", "seen")])
    for _ <- 1..2, do: assert(%{"cellConflicts" => true} = send_payload(ctx, payload))
    assert [_] = conflicts(ctx)
  end

  test "using the kept value resolves the conflict, unless the cell changed again", ctx do
    set!(ctx, ctx.text, "theirs")
    submit(ctx, [edit(ctx, ctx.text, "mine", "seen")])
    [%{"id" => id}] = conflicts(ctx)
    use_mine = put_in(edit(ctx, ctx.text, "mine", "theirs"), [:args, :conflictId], id)

    set!(ctx, ctx.text, "newer")
    submit(ctx, [use_mine])
    assert value(ctx, ctx.text) == "newer"
    assert [%{"id" => ^id, "current" => "newer"}] = conflicts(ctx)

    submit(ctx, [put_in(use_mine, [:args, :base], "newer")])
    assert value(ctx, ctx.text) == "mine"
    assert conflicts(ctx) == []
  end

  test "lists are merged", ctx do
    field = field!(ctx, "Tags", "multi_select")
    [a, b, c] = for name <- ~w(A B C), do: option!(ctx, field, name)
    set!(ctx, field, [a, b])

    # Seen [a]; removed a and added c, while someone added b.
    assert %{"cellConflicts" => false} = submit(ctx, [edit(ctx, field, [c], [a])])
    assert value(ctx, field) == [b, c]
  end

  test "a deleted row's conflict still has the value entered, and only its author sees it", ctx do
    set!(ctx, ctx.text, "theirs")
    submit(ctx, [edit(ctx, ctx.text, "mine", "seen")])
    Tables.delete_row!(ctx.workspace.id, ctx.user.id, ctx.row.id, %{"tableId" => ctx.table.id})

    assert [%{"value" => "mine", "available" => false} = conflict] = conflicts(ctx)
    refute Map.has_key?(conflict, "current")

    %{conn: other} =
      register_and_log_in_user(build_conn(), %{
        workspace: ctx.workspace,
        email: "conflicts-other@example.local"
      })

    assert conflicts(%{ctx | conn: other}) == []
    delete(recycle(other), "/api/cell-conflicts/#{conflict["id"]}")
    assert [_] = conflicts(ctx)

    assert response(delete(recycle(ctx.conn), "/api/cell-conflicts/#{conflict["id"]}"), 204)
    assert conflicts(ctx) == []
  end

  test "an edit without a base sets the cell", ctx do
    set!(ctx, ctx.text, "theirs")
    operation = update_in(edit(ctx, ctx.text, "mine", nil), [:args], &Map.delete(&1, :base))
    assert %{"cellConflicts" => false} = submit(ctx, [operation])
    assert value(ctx, ctx.text) == "mine"
  end

  defp edit(ctx, field, value, base) do
    %{
      command: "setTableCell",
      pointer: %{table: "table_cell", id: "#{ctx.row.id}:#{field.id}"},
      path: [],
      args: %{
        tableId: ctx.table.id,
        rowId: ctx.row.id,
        fieldId: field.id,
        value: value,
        base: base
      }
    }
  end

  defp payload(ctx, operations) do
    %{
      requestId: Ecto.UUID.generate(),
      workspaceId: ctx.workspace.id,
      deviceId: "device",
      transactions: [
        %{
          clientTransactionId: Ecto.UUID.generate(),
          clientCreatedAt: "2026-08-24T16:00:00Z",
          operations: operations
        }
      ]
    }
  end

  defp submit(ctx, operations), do: send_payload(ctx, payload(ctx, operations))

  defp send_payload(ctx, payload),
    do: ctx.conn |> recycle() |> request("transactions:submit", payload) |> json_response(200)

  test "a clean edit isn't reported as a conflict because of an older one", ctx do
    set!(ctx, ctx.number, "1")
    submit(ctx, [edit(ctx, ctx.number, "5.0", "3")])

    assert %{"cellConflicts" => false} = submit(ctx, [edit(ctx, ctx.number, "2", "1")])
    assert [%{"value" => _}] = conflicts(ctx)

    # The cell gets the kept value after all: nothing is left to choose.
    assert %{"cellConflicts" => false} = submit(ctx, [edit(ctx, ctx.number, "5", "2")])
    assert conflicts(ctx) == []
  end

  test "a date that conflicts leaves the cell's reminders to the date it has", ctx do
    date = field!(ctx, "Due", "datetime")
    set!(ctx, date, 1_800_000_000_000)

    operations = [edit(ctx, date, nil, 1_700_000_000_000)]

    snapshot =
      Backend.Notifications.Triggers.snapshot_operations(ctx.workspace.id, [
        %{"operations" => operations |> Jason.encode!() |> Jason.decode!()}
      ])

    assert %{"cellConflicts" => true} = submit(ctx, operations)

    assert %{datetime_changes: [{_cell, 1_800_000_000_000}]} =
             Backend.Notifications.Triggers.diff_operations(ctx.workspace.id, snapshot)
  end

  test "the answer names the cells that conflicted", ctx do
    set!(ctx, ctx.text, "theirs")
    operations = [edit(ctx, ctx.text, "mine", "seen"), edit(ctx, ctx.number, "1", nil)]

    assert %{"cellConflicts" => true, "conflictCells" => [cell]} = submit(ctx, operations)
    assert cell == %{"rowId" => ctx.row.id, "fieldId" => ctx.text.id}
  end

  test "titling a row twice in the transaction that creates it isn't a conflict", ctx do
    id = Ecto.UUID.generate()

    create = %{
      command: "createTableRow",
      pointer: %{table: "table_row", id: id},
      path: [],
      args: %{tableId: ctx.table.id}
    }

    ctx = %{ctx | row: %{id: id}}
    operations = [create, edit(ctx, ctx.title, "One", nil), edit(ctx, ctx.title, "Two", "One")]
    assert %{"cellConflicts" => false} = submit(ctx, operations)
    assert Repo.get!(Backend.Tables.Row, id).title == "Two"
  end

  test "conflicts of a workspace that can't be one are refused", ctx do
    assert ctx.conn
           |> recycle()
           |> get("/api/workspaces/nothing/cell-conflicts")
           |> json_response(403)
  end

  defp conflicts(ctx) do
    ctx.conn
    |> recycle()
    |> get("/api/workspaces/#{ctx.workspace.id}/cell-conflicts")
    |> json_response(200)
    |> Map.fetch!("conflicts")
  end

  defp set!(ctx, field, value) do
    Tables.set_cell!(ctx.workspace.id, ctx.user.id, %{
      "tableId" => ctx.table.id,
      "rowId" => ctx.row.id,
      "fieldId" => field.id,
      "value" => value
    })
  end

  defp value(ctx, field), do: RowValues.values_by_row(field, [ctx.row.id])[ctx.row.id]
  defp title(ctx), do: Repo.get!(Backend.Tables.Row, ctx.row.id).title

  defp field!(ctx, name, type) do
    Tables.create_field!(ctx.workspace.id, ctx.user.id, Ecto.UUID.generate(), %{
      "tableId" => ctx.table.id,
      "name" => name,
      "type" => type,
      "rank" => "b#{System.unique_integer([:positive])}",
      "config" => %{}
    })
  end

  defp option!(ctx, field, name) do
    Tables.create_field_option!(ctx.workspace.id, ctx.user.id, Ecto.UUID.generate(), %{
      "tableId" => ctx.table.id,
      "fieldId" => field.id,
      "name" => name,
      "color" => "gray",
      "rank" => "a#{name}"
    }).id
  end
end
