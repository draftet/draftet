defmodule Backend.Tables.RowIndexesConcurrencyTest do
  # Writes racing an index's creation or each other: each needs two transactions committing
  # for real (no sandbox transaction), so the workspace is deleted afterwards.
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Backend.{Accounts, Blocks, Repo, Tables}
  alias Backend.Tables.RowIndexes
  alias Backend.Workspaces.Workspace

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(Repo, :auto)
    suffix = System.unique_integer([:positive])

    {:ok, {user, workspace, _identity, root}} =
      Accounts.register_workspace(%{
        name: "Index races",
        email: "index-races-#{suffix}@example.local",
        password: "very-secure-password",
        workspace_name: "Index races #{suffix}"
      })

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.mode(Repo, :auto)
      Repo.delete_all(from w in Workspace, where: w.id == ^workspace.id)
      Ecto.Adapters.SQL.Sandbox.mode(Repo, :manual)
    end)

    table = Blocks.create_child!(root, user, %{type: :table, text: "T"})
    Tables.ensure_required_fields!(workspace.id, user.id, table.id)

    score =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => "Score",
        "type" => "number",
        "rank" => "b",
        "config" => %{}
      })

    stage =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => "Stage",
        "type" => "select",
        "rank" => "c",
        "config" => %{}
      })

    options =
      for rank <- ["a1", "a2"] do
        Tables.create_field_option!(workspace.id, user.id, Ecto.UUID.generate(), %{
          "tableId" => table.id,
          "fieldId" => stage.id,
          "name" => "Stage #{rank}",
          "rank" => rank
        }).id
      end

    title =
      Repo.one!(
        from field in Backend.Tables.Field,
          where: field.table_id == ^table.id and field.type == :title
      )

    rows =
      for value <- ["1", "2"] do
        row =
          Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{
            "tableId" => table.id
          })

        for {field_id, value} <- [{score.id, value}, {stage.id, hd(options)}] do
          Tables.set_cell!(workspace.id, user.id, %{
            "tableId" => table.id,
            "rowId" => row.id,
            "fieldId" => field_id,
            "value" => value
          })
        end

        row
      end

    %{
      workspace: workspace,
      user: user,
      table: table,
      score: score,
      stage: stage,
      options: options,
      title: title,
      rows: rows
    }
  end

  test "a row removed outright while an index is created leaves no entry", ctx do
    [row | _] = ctx.rows
    id = Ecto.UUID.dump!(row.id)
    # The removal holds its transaction open while the index is created.
    removal =
      hold(fn -> Repo.query!("DELETE FROM blocks WHERE id = $1", [id]) end)

    creation =
      Task.async(fn ->
        RowIndexes.declare!(ctx.workspace.id, ctx.table.id, "score", [ctx.score.id])
      end)

    Process.sleep(300)
    commit(removal)
    Task.await(creation, 10_000)

    assert_entries_match(ctx)
  end

  test "a row's title and its values written at once give the key of both", ctx do
    RowIndexes.declare!(ctx.workspace.id, ctx.table.id, "title_score", [
      ctx.title.id,
      ctx.score.id
    ])

    [row | _] = ctx.rows
    id = Ecto.UUID.dump!(row.id)

    # The title is written first and held; the values are written meanwhile, without the
    # row's lock the app's writes take.
    title =
      hold(fn -> Repo.query!("UPDATE table_rows SET title = 'renamed' WHERE id = $1", [id]) end)

    values =
      Task.async(fn ->
        Repo.query!(
          "UPDATE table_rows SET cell_values = cell_values || jsonb_build_object($2::text, 7) WHERE id = $1",
          [id, ctx.score.id]
        )
      end)

    Process.sleep(300)
    commit(title)
    Task.await(values, 10_000)

    assert_entries_match(ctx)
  end

  test "a row written while an index is built gets the key of its last write", ctx do
    index = RowIndexes.create!(ctx.workspace.id, ctx.table.id, "score", [ctx.score.id])
    [row | _] = ctx.rows

    # Locks the row, as the app's writes do, and holds it while the index is built.
    write =
      hold(fn ->
        Tables.set_cell!(ctx.workspace.id, ctx.user.id, %{
          "tableId" => ctx.table.id,
          "rowId" => row.id,
          "fieldId" => ctx.score.id,
          "value" => "7"
        })
      end)

    build = Task.async(fn -> RowIndexes.build!(index.id) end)
    Process.sleep(300)
    commit(write)
    assert Task.await(build, 10_000) == :ok

    assert_entries_match(ctx)
  end

  test "an option moved while an index is built gives its rows its new rank", ctx do
    index = RowIndexes.create!(ctx.workspace.id, ctx.table.id, "stage", [ctx.stage.id])

    move =
      hold(fn ->
        Repo.query!("UPDATE table_field_options SET rank = 'a9' WHERE id = $1", [
          Ecto.UUID.dump!(hd(ctx.options))
        ])
      end)

    build = Task.async(fn -> RowIndexes.build!(index.id) end)
    Process.sleep(300)
    commit(move)
    assert Task.await(build, 10_000) == :ok

    assert_entries_match(ctx)
  end

  # Runs `write` in a transaction left open until `commit/1`.
  defp hold(write) do
    test = self()

    task =
      Task.async(fn ->
        Repo.transaction(fn ->
          write.()
          send(test, :written)

          receive do
            :commit -> :ok
          end
        end)
      end)

    assert_receive :written, 5_000
    task
  end

  defp commit(task) do
    send(task.pid, :commit)
    Task.await(task, 10_000)
  end

  defp assert_entries_match(ctx) do
    [[missing, extra]] =
      Repo.query!(
        """
        WITH expected AS (
          SELECT row_index.id AS index_id, key AS value_key, row.id AS row_id
          FROM table_row_index_kinds AS row_index
          JOIN table_rows AS row ON row.table_id = row_index.table_id,
          table_row_index_keys(row_index.kinds, row_index.field_ids, row_index.descending,
            row.cell_values,
            table_row_index_row_fields(row.title, row.created_at, row.updated_at, row.created_by, row.number),
            row.rank) AS key
          WHERE row_index.table_id = $1 AND row.alive
        ),
        stored AS (
          SELECT entry.index_id, entry.value_key, entry.row_id
          FROM table_row_index_entries AS entry
          JOIN table_row_indexes AS row_index ON row_index.id = entry.index_id
          WHERE row_index.table_id = $1
        )
        SELECT (SELECT count(*) FROM (SELECT * FROM expected EXCEPT SELECT * FROM stored) AS m),
               (SELECT count(*) FROM (SELECT * FROM stored EXCEPT SELECT * FROM expected) AS e)
        """,
        [Ecto.UUID.dump!(ctx.table.id)]
      ).rows

    assert {missing, extra} == {0, 0}
  end
end
