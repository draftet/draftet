defmodule Backend.TablesBulkTest do
  @moduledoc """
  Row counts, value ownership checks, and the bulk paths of field conversion and option
  deletion.
  """

  use Backend.DataCase

  alias Backend.{Blocks, Repo, Tables}
  alias Backend.Blocks.Block

  setup do
    workspace = workspace_fixture!("Tables bulk")

    user =
      workspace_user_fixture!(workspace, %{
        email: "tables-bulk@example.local",
        name: "Tables bulk",
        account_type: "owner"
      })

    root = Blocks.create_root_page!(workspace, user, "Root")
    table = create_table!(root, user, "Table")
    %{workspace: workspace, user: user, root: root, table: table}
  end

  describe "row counts" do
    test "follow every way rows are added and removed",
         %{workspace: workspace, user: user, root: root, table: table} do
      other = create_table!(root, user, "Other")
      attrs = %{"tableId" => table.id}
      create = fn -> Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), attrs) end
      [first, second, third] = for _ <- 1..3, do: create.()
      assert_counts([table, other])

      Tables.delete_row!(workspace.id, user.id, first.id, attrs)
      assert_counts([table])
      Tables.restore_row!(workspace.id, user.id, first.id, attrs)
      assert_counts([table])

      Tables.duplicate_row!(
        workspace.id,
        user.id,
        Ecto.UUID.generate(),
        Map.put(attrs, "sourceRowId", second.id)
      )

      assert_counts([table])

      Tables.move_row!(workspace.id, user.id, third.id, %{
        "sourceTableId" => table.id,
        "targetTableId" => other.id
      })

      assert_counts([table, other])

      Tables.delete_row!(workspace.id, user.id, second.id, attrs)
      Tables.permanently_delete_row!(workspace.id, user.id, second.id, attrs)
      assert_counts([table, other])
      assert row_count(table) == 2 and row_count(other) == 1
    end

    test "enforce the row limit", %{workspace: workspace, user: user, table: table} do
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => table.id})

      Repo.query!("UPDATE table_row_counts SET row_count = 1000000 WHERE table_id = $1", [
        Ecto.UUID.dump!(table.id)
      ])

      assert_raise ArgumentError, "a table cannot have more than 1000000 rows", fn ->
        Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{
          "tableId" => table.id
        })
      end
    end
  end

  describe "value ownership" do
    setup %{workspace: workspace, user: user, table: table} do
      row =
        Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => table.id})

      text = create_field!(workspace, user, table, "Text", "text")
      checked = create_field!(workspace, user, table, "Checked", "boolean")
      select = create_field!(workspace, user, table, "Select", "select")
      other_select = create_field!(workspace, user, table, "Other select", "select")
      %{row: row, text: text, checked: checked, select: select, other_select: other_select}
    end

    test "accepts valid values", %{workspace: workspace, user: user, table: table} = context do
      option = create_option!(workspace, user, table, context.select, "Ready")
      set_cell!(workspace, user, table, context.row, context.text, "valid")
      set_cell!(workspace, user, table, context.row, context.select, option.id)

      assert cell_value(context.row.id, context.select.id) == option.id
      assert Backend.Tables.Integrity.audit(workspace.id) == []
    end

    test "rejects a value of another field type", %{workspace: workspace} = context do
      put_cell!(workspace.id, nil, context.row.id, context.checked, "misplaced")
      assert [%{kind: :cell_field_mismatch}] = Backend.Tables.Integrity.audit(workspace.id)
    end

    test "rejects a value of a deleted row",
         %{workspace: workspace, user: user, table: table} = context do
      Tables.delete_row!(workspace.id, user.id, context.row.id, %{"tableId" => table.id})

      assert_raise Ecto.NoResultsError, fn ->
        set_cell!(workspace, user, table, context.row, context.text, "late")
      end
    end

    test "rejects an option of another field",
         %{workspace: workspace, user: user, table: table} = context do
      option = create_option!(workspace, user, table, context.other_select, "Elsewhere")

      assert_raise Ecto.NoResultsError, fn ->
        set_cell!(workspace, user, table, context.row, context.select, option.id)
      end

      put_cell!(workspace.id, user.id, context.row.id, context.select, option.id)
      assert [%{kind: :option_value_mismatch}] = Backend.Tables.Integrity.audit(workspace.id)
    end
  end

  test "converts more values than one chunk", %{workspace: workspace, user: user, table: table} do
    field = create_field!(workspace, user, table, "Amount", "number")
    rows = 5_050
    insert_rows!(workspace, user, table, rows)
    assert row_count(table) == rows

    Repo.query!(
      """
      UPDATE table_rows SET cell_values = jsonb_build_object($3::uuid::text, rank / 1024 + 0.5)
      WHERE workspace_id = $1 AND table_id = $2
      """,
      [Ecto.UUID.dump!(workspace.id), Ecto.UUID.dump!(table.id), Ecto.UUID.dump!(field.id)]
    )

    Tables.convert_field!(workspace.id, user.id, field.id, %{
      "tableId" => table.id,
      "type" => "text"
    })

    %{rows: stored} =
      Repo.query!(
        "SELECT cell_values -> $2::text FROM table_rows WHERE table_id = $1",
        [Ecto.UUID.dump!(table.id), field.id]
      )

    values = Enum.map(stored, &hd/1)
    assert Enum.all?(values, &is_binary/1)

    assert length(values) == rows
    numbers = MapSet.new(values, &Decimal.to_float(Decimal.new(&1)))
    assert MapSet.member?(numbers, 1.5) and MapSet.member?(numbers, rows + 0.5)
  end

  test "deleting an option used by many rows updates rollups over them",
       %{workspace: workspace, user: user, root: root, table: table} do
    select = create_field!(workspace, user, table, "Stage", "select")
    option = create_option!(workspace, user, table, select, "Doing")
    rows = for _ <- 1..30, do: create_row!(workspace, user, table)
    Enum.each(rows, &set_cell!(workspace, user, table, &1, select, option.id))

    summary = create_table!(root, user, "Summary")

    relation =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => summary.id,
        "name" => "Items",
        "type" => "relation",
        "rank" => "a2",
        "config" => %{"targetTableId" => table.id, "cardinality" => "many"}
      })

    rollup =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => summary.id,
        "name" => "Stages",
        "type" => "rollup",
        "rank" => "a3",
        "config" => %{
          "relationFieldId" => relation.id,
          "targetFieldId" => select.id,
          "aggregation" => "show_unique"
        }
      })

    summary_row = create_row!(workspace, user, summary)
    set_cell!(workspace, user, summary, summary_row, relation, Enum.map(rows, & &1.id))
    assert rollup_value(workspace, summary, rollup) != []

    Tables.delete_field_option!(workspace.id, user.id, option.id, %{
      "tableId" => table.id,
      "fieldId" => select.id
    })

    assert cell_count(select.id) == 0

    assert rollup_value(workspace, summary, rollup) in [nil, []]
  end

  describe "after a bulk write" do
    test "reminders and new-row triggers are looked up once, not per row",
         %{workspace: workspace, user: user, table: table} do
      due = create_field!(workspace, user, table, "Due", "datetime")
      other = create_field!(workspace, user, table, "Other date", "datetime")
      rows = for _ <- 1..20, do: create_row!(workspace, user, table)
      [first, second, third | _] = rows
      reminders = for row <- [first, second, third], do: remind!(user, table, row, due)

      {:ok, day} = DateTime.new(Date.add(Date.utc_today(), 30), ~T[12:00:00.000000])
      ms = DateTime.to_unix(day, :millisecond)

      queries =
        after_commit_queries(fn ->
          submit!(
            workspace,
            user,
            for(_ <- 1..20, do: row_op("createTableRow", table, Ecto.UUID.generate())) ++
              for(row <- rows, row.id != third.id, do: date_op(table, row, due, ms)) ++
              [date_op(table, third, other, ms), date_op(table, second, due, nil)]
          )
        end)

      # The active ones of the cells, then those two alone.
      assert Enum.count(queries, &(&1 =~ ~r/^SELECT.*"date_reminders"/)) <= 3
      assert Enum.count(queries, &(&1 =~ ~s("agent_triggers"))) <= 2

      [moved, cleared, untouched] = Enum.map(reminders, &Repo.reload!/1)
      assert DateTime.compare(moved.target_at, day) == :eq
      assert DateTime.compare(moved.fire_at, DateTime.add(day, -15 * 60)) == :eq
      assert moved.cancelled_at == nil
      assert cleared.cancelled_at
      # Another field of its row changed.
      assert untouched == third_reminder(reminders)

      queries =
        after_commit_queries(fn ->
          submit!(
            workspace,
            user,
            for(row <- rows, row.id != third.id, do: row_op("deleteTableRow", table, row.id))
          )
        end)

      assert Enum.count(queries, &(&1 =~ ~s("date_reminders"))) == 1
      [moved, _cleared, untouched] = Enum.map(reminders, &Repo.reload!/1)
      assert moved.cancelled_at
      assert untouched.cancelled_at == nil
    end
  end

  # Helpers

  defp third_reminder([_, _, third]), do: third

  defp remind!(user, table, row, field) do
    now = DateTime.utc_now()

    Repo.insert!(%Backend.Notifications.DateReminder{
      workspace_id: user.workspace_id,
      user_id: user.id,
      table_id: table.id,
      row_id: row.id,
      field_id: field.id,
      target_at: now,
      offset_minutes: 15,
      fire_at: now
    })
    |> Repo.reload!()
  end

  defp row_op(command, table, row_id) do
    %{
      "command" => command,
      "pointer" => %{"table" => "block", "id" => row_id},
      "path" => [],
      "args" => %{"tableId" => table.id}
    }
  end

  defp date_op(table, row, field, value) do
    %{
      "command" => "setTableCell",
      "pointer" => %{"table" => "table_cell", "id" => "#{row.id}:#{field.id}"},
      "path" => [],
      "args" => %{
        "tableId" => table.id,
        "rowId" => row.id,
        "fieldId" => field.id,
        "value" => value
      }
    }
  end

  defp submit!(workspace, user, operations) do
    Backend.Operations.submit!(
      %{
        "requestId" => Ecto.UUID.generate(),
        "workspaceId" => workspace.id,
        "actorId" => user.id,
        "deviceId" => "test",
        "transactions" => [
          %{
            "clientTransactionId" => Ecto.UUID.generate(),
            "clientCreatedAt" => DateTime.to_iso8601(DateTime.utc_now()),
            "clientCommitTimeMs" => System.system_time(:millisecond),
            "operations" => operations
          }
        ]
      },
      user
    )
  end

  defp after_commit_queries(fun) do
    me = self()
    handler = "tables-bulk-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:backend, :repo, :query],
      fn _, _, metadata, _ -> if self() == me, do: send(me, {handler, metadata.query}) end,
      nil
    )

    fun.()
    :telemetry.detach(handler)
    received_queries(handler, [])
  end

  defp received_queries(handler, queries) do
    receive do
      {^handler, query} -> received_queries(handler, [query | queries])
    after
      0 -> queries
    end
  end

  defp create_table!(database, user, name) do
    table = Blocks.create_child!(Repo.get!(Block, database.id), user, %{type: :table, text: name})
    Tables.ensure_required_fields!(table.workspace_id, user.id, table.id)
    table
  end

  defp create_field!(workspace, user, table, name, type) do
    Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
      "tableId" => table.id,
      "name" => name,
      "type" => type,
      "rank" => "b#{System.unique_integer([:positive])}",
      "config" => %{}
    })
  end

  defp create_option!(workspace, user, table, field, name) do
    Tables.create_field_option!(workspace.id, user.id, Ecto.UUID.generate(), %{
      "tableId" => table.id,
      "fieldId" => field.id,
      "name" => name,
      "rank" => "a#{System.unique_integer([:positive])}"
    })
  end

  defp create_row!(workspace, user, table),
    do: Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => table.id})

  defp set_cell!(workspace, user, table, row, field, value) do
    Tables.set_cell!(workspace.id, user.id, %{
      "tableId" => table.id,
      "rowId" => row.id,
      "fieldId" => field.id,
      "value" => value
    })
  end

  defp insert_rows!(workspace, user, table, count) do
    Repo.query!(
      """
      WITH pages AS (
        INSERT INTO blocks (id, workspace_id, type, alive, parent_id, children, properties,
                            created_by, updated_by, inserted_at, updated_at,
                            table_row, space_id, permission_mode)
        SELECT gen_random_uuid(), $1, 'page', TRUE, $2, '{}', '{}', $3, $3, now(), now(),
               TRUE, $4, 'inherit'
        FROM generate_series(1, $5) AS n
        RETURNING id, inserted_at
      )
      INSERT INTO table_rows (id, workspace_id, table_id, rank, number, created_at, created_by,
                              updated_at, updated_by)
      SELECT id, $1, $2, 1024 * row_number() OVER (ORDER BY id), row_number() OVER (ORDER BY id),
             inserted_at, $3, inserted_at, $3
      FROM pages
      """,
      [
        Ecto.UUID.dump!(workspace.id),
        Ecto.UUID.dump!(table.id),
        Ecto.UUID.dump!(user.id),
        Ecto.UUID.dump!(table.space_id),
        count
      ]
    )
  end

  defp assert_counts(tables) do
    for table <- tables do
      live =
        Repo.aggregate(
          from(row in Block,
            where: row.parent_id == ^table.id and row.type == :page and row.alive == true
          ),
          :count
        )

      assert row_count(table) == live
    end
  end

  defp row_count(table) do
    %{rows: rows} =
      Repo.query!("SELECT row_count FROM table_row_counts WHERE table_id = $1", [
        Ecto.UUID.dump!(table.id)
      ])

    case rows do
      [[count]] -> count
      [] -> 0
    end
  end

  defp rollup_value(workspace, table, rollup) do
    case Enum.find(
           Tables.serialize_table(workspace.id, table.id).values,
           &(&1.fieldId == rollup.id)
         ) do
      nil -> nil
      %{value: %{value: value}} -> value
      %{value: value} -> value
    end
  end
end
