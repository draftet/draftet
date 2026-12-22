defmodule Backend.TableQueryCasesTest do
  @moduledoc """
  The server's answers to view queries over a table with varied values, written for the web
  app's `tableQuery.test.mjs`, which checks that devices answer the same from their copy
  (`Backend.TableSync`). Run this test after changing filter or order semantics; it rewrites
  `apps/web/src/tableQuery.cases.json`.
  """

  use Backend.DataCase

  alias Backend.{Accounts, Blocks, Repo, TableSync, Tables}
  alias Backend.Blocks.Block
  alias Backend.Tables.{Field, FieldOption, RowQuery}

  @cases_path Path.expand("../../../apps/web/src/tableQuery.cases.json", __DIR__)

  test "writes the server's answers to view queries" do
    {:ok, {user, workspace, _identity, root}} =
      Accounts.register_workspace(%{
        name: "Cases",
        email: "table-query-cases@example.local",
        password: "very-secure-password",
        workspace_name: "Cases"
      })

    {:ok, {other, _identity}} =
      Accounts.register_workspace_user(workspace, %{
        name: "Other",
        email: "table-query-other@example.local",
        password: "very-secure-password",
        # Sees rows only through the views shared with them.
        account_type: "guest"
      })

    table = Blocks.create_child!(root, user, %{type: :table, text: "T"})
    Tables.ensure_required_fields!(workspace.id, user.id, table.id)

    create = fn name, type, config ->
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => name,
        "type" => type,
        "rank" => "b#{name}",
        "config" => config
      })
    end

    text = create.("Text", "text", %{})
    number = create.("Number", "number", %{})
    done = create.("Done", "boolean", %{})
    due = create.("Due", "datetime", %{})
    meeting = create.("Meeting", "datetime", %{"includeTime" => true})
    priority = create.("Priority", "select", %{})
    tags = create.("Tags", "multi_select", %{})
    owner = create.("Owner", "person", %{})
    links = create.("Links", "relation", %{"targetTableId" => table.id, "cardinality" => "many"})
    stage = create.("Stage", "status", %{})

    stages =
      Repo.all(
        from o in FieldOption,
          where: o.field_id == ^stage.id and o.alive,
          order_by: [asc: o.rank, asc: o.id]
      )

    options = fn field, names ->
      for {name, index} <- Enum.with_index(names) do
        Tables.create_field_option!(workspace.id, user.id, Ecto.UUID.generate(), %{
          "tableId" => table.id,
          "fieldId" => field.id,
          "name" => name,
          # Ranks out of creation order, so sorting by them shows.
          "rank" => "a#{rem(index * 7, 10)}"
        })
      end
    end

    [high, mid, low] = options.(priority, ["High", "Mid", "Low"])
    [red, green, blue] = options.(tags, ["Red", "Green", "Blue"])

    fields = Repo.all(from f in Field, where: f.table_id == ^table.id and f.alive)
    title = Enum.find(fields, &(&1.type == :title))

    titles = [
      "apple",
      "Äpfel",
      "ápple",
      "Apple",
      "banana",
      "b-c",
      "b c",
      "B",
      "",
      "zebra",
      "Zoo",
      "éclair",
      "eclair",
      "10 items",
      "2 items",
      "a_b",
      "a%b",
      "Straße",
      "apple",
      "mango"
    ]

    rows =
      for {name, index} <- Enum.with_index(titles) do
        row =
          Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{
            "tableId" => table.id
          })

        set = fn field, value ->
          Tables.set_cell!(workspace.id, user.id, %{
            "tableId" => table.id,
            "rowId" => row.id,
            "fieldId" => field.id,
            "value" => value
          })
        end

        if name != "", do: set.(title, name)
        if rem(index, 4) != 0, do: set.(text, Enum.at(titles, rem(index * 3, length(titles))))

        if rem(index, 5) != 0,
          do: set.(number, Enum.at(["1", "-2.5", "10", "2", "0", "1", "100.25"], rem(index, 7)))

        if rem(index, 3) != 0, do: set.(done, rem(index, 2) == 0)

        if rem(index, 6) != 0 do
          due_date = Enum.at(~w(2026-01-01 2025-12-31 2026-03-15 2026-01-02), rem(index, 4))
          due_ms = due_date |> Date.from_iso8601!() |> DateTime.new!(~T[00:00:00], "Etc/UTC") |> DateTime.to_unix(:millisecond)
          set.(due, due_ms)
        end

        if rem(index, 5) != 0 do
          iso =
            Enum.at(
              ~w(2026-01-01T10:30:00Z 2025-12-31T23:59:59Z 2026-01-01T00:00:00Z 2026-01-01T10:30:00.250Z),
              rem(index, 4)
            )

          {:ok, dt, 0} = DateTime.from_iso8601(iso)
          set.(meeting, DateTime.to_unix(dt, :millisecond))
        end

        if rem(index, 4) != 1, do: set.(priority, Enum.at([high, mid, low], rem(index, 3)).id)

        if rem(index, 3) != 1 do
          set.(
            tags,
            Enum.at([[red.id], [green.id, blue.id], [red.id, blue.id], [blue.id]], rem(index, 4))
          )
        end

        if rem(index, 2) == 0,
          do: set.(owner, [Enum.at([user.id, other.id], rem(index, 4) |> div(2))])

        if rem(index, 3) == 2, do: set.(owner, [user.id, other.id])
        if rem(index, 4) != 0, do: set.(stage, Enum.at(stages, rem(index, 3)).id)

        row
      end

    for {row, index} <- Enum.with_index(rows), rem(index, 3) == 0 do
      Tables.set_cell!(workspace.id, user.id, %{
        "tableId" => table.id,
        "rowId" => row.id,
        "fieldId" => links.id,
        "value" => [Enum.at(rows, rem(index + 1, length(rows))).id]
      })
    end

    for {row, index} <- Enum.with_index(rows), rem(index, 5) == 1 do
      Tables.set_cell!(workspace.id, user.id, %{
        "tableId" => table.id,
        "rowId" => row.id,
        "fieldId" => links.id,
        "value" => [Enum.at(rows, rem(index + 2, length(rows))).id, Enum.at(rows, 0).id]
      })
    end

    view =
      Blocks.create_child!(Repo.get!(Block, table.id), user, %{
        type: :table_view,
        text: "View",
        properties: %{"viewType" => "grid", "tableBlockId" => table.id}
      })

    for {moved, before} <- [{Enum.at(rows, 12), Enum.at(rows, 1)}, {Enum.at(rows, 3), nil}] do
      Tables.reorder_row!(workspace.id, user.id, moved.id, %{
        "tableId" => table.id,
        "viewId" => view.id,
        "beforeRowId" => before && before.id
      })
    end

    fields = Repo.all(from f in Field, where: f.table_id == ^table.id and f.alive)
    by_type = fn type -> Enum.find(fields, &(&1.type == type)) end

    condition = fn field, operator, value ->
      %{"fieldId" => field.id, "operator" => operator, "value" => value}
    end

    filters =
      [
        for(op <- ~w(equals not_equals contains starts_with), do: condition.(title, op, "apple")),
        [
          condition.(title, "contains", "B"),
          condition.(title, "contains", "_"),
          condition.(title, "contains", "%")
        ],
        [condition.(title, "equals", "äpfel"), condition.(title, "equals", "STRASSE")],
        for(op <- ~w(is_empty is_not_empty), do: condition.(title, op, nil)),
        for(
          op <- ~w(equals not_equals contains starts_with is_empty is_not_empty),
          do: condition.(text, op, "a")
        ),
        for(
          op <-
            ~w(equals not_equals greater_than greater_than_or_equal less_than less_than_or_equal is_empty is_not_empty),
          do: condition.(number, op, "1")
        ),
        [condition.(number, "between", ["0", "10"]), condition.(number, "less_than", "-1")],
        for(op <- ~w(equals not_equals), do: condition.(done, op, true)),
        [condition.(done, "equals", false), condition.(done, "not_equals", false)],
        for(
          op <-
            ~w(equals not_equals greater_than less_than greater_than_or_equal less_than_or_equal),
          do: condition.(due, op, "2026-01-01")
        ),
        [
          condition.(meeting, "between", ["2026-01-01T00:00:00Z", "2026-01-01T12:00:00Z"]),
          condition.(meeting, "greater_than", "2026-01-01T10:30:00+02:00"),
          condition.(meeting, "equals", "2026-01-01"),
          condition.(meeting, "greater_than", "2026-01-01T10:30:00Z"),
          condition.(due, "is_empty", nil)
        ],
        for(op <- ~w(equals not_equals), do: condition.(priority, op, high.id)),
        for(op <- ~w(in not_in), do: condition.(priority, op, [high.id, low.id])),
        [condition.(priority, "is_empty", nil), condition.(priority, "is_not_empty", nil)],
        [
          condition.(tags, "contains", blue.id),
          condition.(tags, "contains_any", [red.id, green.id]),
          condition.(tags, "contains_all", [red.id, blue.id]),
          condition.(tags, "is_empty", nil),
          condition.(tags, "is_not_empty", nil)
        ],
        [
          condition.(owner, "contains", other.id),
          condition.(owner, "contains_any", [user.id, other.id]),
          condition.(owner, "is_empty", nil)
        ],
        [
          condition.(links, "is_empty", nil),
          condition.(links, "is_not_empty", nil),
          condition.(links, "contains", Enum.at(rows, 1).id)
        ],
        [
          condition.(by_type.(:unique_id), "greater_than", "5"),
          condition.(by_type.(:unique_id), "between", ["3", "8"]),
          condition.(by_type.(:created_by), "equals", user.id),
          condition.(by_type.(:created_time), "is_not_empty", nil)
        ],
        # The operators not covered above, for every kind of field.
        [
          condition.(due, "between", ["2026-01-01", "2026-03-15"]),
          condition.(due, "is_not_empty", nil),
          condition.(meeting, "not_equals", "2026-01-01T10:30:00Z"),
          condition.(meeting, "less_than", "2026-01-01T10:30:00Z"),
          condition.(meeting, "greater_than_or_equal", "2026-01-01T10:30:00Z"),
          condition.(meeting, "less_than_or_equal", "2026-01-01T00:00:00Z"),
          condition.(meeting, "is_empty", nil),
          condition.(meeting, "is_not_empty", nil),
          condition.(owner, "contains_all", [user.id, other.id]),
          condition.(owner, "is_not_empty", nil),
          condition.(links, "contains_any", [Enum.at(rows, 0).id, Enum.at(rows, 4).id]),
          condition.(links, "contains_all", [Enum.at(rows, 0).id, Enum.at(rows, 8).id]),
          condition.(tags, "contains_all", [blue.id])
        ],
        for(
          op <- ~w(equals not_equals greater_than_or_equal less_than less_than_or_equal),
          do: condition.(by_type.(:unique_id), op, "7")
        ),
        [
          condition.(by_type.(:unique_id), "is_empty", nil),
          condition.(by_type.(:created_time), "greater_than", "2000-01-01"),
          condition.(by_type.(:created_time), "less_than", "2000-01-01"),
          condition.(by_type.(:created_time), "is_empty", nil),
          condition.(by_type.(:last_edited_time), "greater_than", "2000-01-01T00:00:00Z"),
          condition.(by_type.(:last_edited_time), "is_not_empty", nil),
          condition.(by_type.(:created_by), "not_equals", user.id),
          condition.(by_type.(:created_by), "in", [user.id, other.id]),
          condition.(by_type.(:created_by), "is_empty", nil)
        ],
        for(
          op <- ~w(equals not_equals),
          do: condition.(stage, op, Enum.at(stages, 1).id)
        ),
        [
          condition.(stage, "in", [Enum.at(stages, 0).id, Enum.at(stages, 2).id]),
          condition.(stage, "not_in", [Enum.at(stages, 0).id]),
          condition.(stage, "is_empty", nil),
          condition.(stage, "is_not_empty", nil)
        ],
        # Nested groups, and a group of one condition.
        [
          %{
            "operator" => "and",
            "conditions" => [
              %{
                "operator" => "or",
                "conditions" => [
                  condition.(priority, "equals", high.id),
                  condition.(priority, "is_empty", nil)
                ]
              },
              %{
                "operator" => "or",
                "conditions" => [
                  condition.(done, "equals", true),
                  %{"operator" => "and", "conditions" => [condition.(number, "less_than", "2")]}
                ]
              }
            ]
          },
          %{"operator" => "or", "conditions" => [condition.(title, "contains", "a")]}
        ],
        [
          %{
            "operator" => "or",
            "conditions" => [
              condition.(number, "greater_than", "5"),
              %{
                "operator" => "and",
                "conditions" => [
                  condition.(done, "equals", true),
                  condition.(tags, "contains", red.id)
                ]
              }
            ]
          }
        ]
      ]
      |> List.flatten()
      |> Enum.map(&%{"filter" => &1})

    orders =
      for field <- [
            title,
            text,
            number,
            done,
            due,
            meeting,
            priority,
            by_type.(:unique_id),
            by_type.(:created_by),
            by_type.(:created_time),
            by_type.(:last_edited_time),
            stage
          ],
          direction <- ~w(asc desc),
          nulls <- ~w(first last) do
        %{"orderBy" => [%{"fieldId" => field.id, "direction" => direction, "nulls" => nulls}]}
      end

    combined = [
      %{
        "orderBy" => [
          %{"fieldId" => priority.id, "direction" => "asc", "nulls" => "last"},
          %{"fieldId" => number.id, "direction" => "desc", "nulls" => "first"}
        ],
        "filter" => condition.(title, "is_not_empty", nil)
      },
      %{"orderBy" => []},
      %{"orderBy" => [], "viewId" => view.id}
    ]

    # Views shared with a user: their filter applies on top of any other, `current_user` the
    # Views with locked presentation filters (no longer row-level security).
    locked_view =
      Blocks.create_child!(Repo.get!(Block, table.id), user, %{
        type: :table_view,
        text: "Locked",
        properties: %{
          "viewType" => "grid",
          "tableBlockId" => table.id,
          "filter" => condition.(owner, "contains", %{"dynamic" => "current_user"})
        }
      })

    cases =
      for query <- filters ++ orders ++ combined do
        view_block = if query["viewId"], do: Repo.get!(Block, query["viewId"])
        actor = if query["actorId"] == other.id, do: other, else: user

        %{rows: result_rows} =
          RowQuery.query(
            workspace.id,
            table,
            view_block,
            actor,
            Map.merge(%{"limit" => 200}, Map.take(query, ["filter", "orderBy"]))
          )

        Map.merge(query, %{"expected" => Enum.map(result_rows, & &1.id)})
      end

    # What views show besides rows (`Tables.serialize_table_metadata_for_user/3`): a view with
    # its own order of fields, filter and sort, and one with a locked presentation filter.

    Backend.Tasks.create_source!(workspace.id, user.id, Ecto.UUID.generate(), %{
      "tableId" => table.id,
      "statusFieldId" => stage.id,
      "assigneeFieldId" => owner.id,
      "dueDateFieldId" => due.id
    })

    ordered =
      Blocks.create_child!(Repo.get!(Block, table.id), user, %{
        type: :table_view,
        text: "Ordered",
        properties: %{
          "viewType" => "grid",
          "tableBlockId" => table.id,
          "fieldOrder" => [priority.id, Ecto.UUID.generate(), number.id],
          "filter" => condition.(number, "greater_than", "1"),
          "sort" => [%{"fieldId" => title.id, "direction" => "desc", "nulls" => "last"}]
        }
      })

    metadata =
      for view_id <- [nil, view.id, ordered.id, locked_view.id] do
        properties = if view_id, do: Repo.get!(Block, view_id).properties

        expected =
          table
          |> Tables.serialize_table_metadata_for_user(view_id, user)
          |> Map.delete(:syncedAt)

        %{"viewId" => view_id, "properties" => properties, "expected" => expected}
      end

    {:ok, part} = TableSync.load(user, table.id, nil)

    cases_json = %{
      "tableId" => table.id,
      "fields" => part.fields,
      "rows" => part.rows,
      "positions" => part.positions,
      "viewFilters" => part.viewFilters,
      "taskSource" => part.taskSource,
      "cases" => cases,
      "metadata" => metadata
    }

    File.write!(@cases_path, Jason.encode_to_iodata!(cases_json, pretty: true))
    assert length(cases) > 50
    assert Repo.aggregate(FieldOption, :count) > 0
  end
end
