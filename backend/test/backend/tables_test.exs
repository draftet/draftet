defmodule Backend.TablesTest do
  use Backend.DataCase

  alias Backend.Accounts.WorkspaceUser
  alias Backend.Blocks.Block
  alias Backend.Tables

  alias Backend.Tables.{
    Field,
    FieldOption,
    Row
  }

  alias Backend.Repo

  test "stores user-defined tables with typed values and relations" do
    workspace = workspace_fixture!("Tables Workspace")

    user =
      workspace_user_fixture!(workspace, %{
        email: "tables@example.local",
        name: "Tables User",
        account_type: "owner"
      })

    page_block = insert_block!(workspace, user, :page, "Sales")
    products_block = insert_block!(workspace, user, :table, "Products", page_block.id)
    sales_block = insert_block!(workspace, user, :table, "Sales", page_block.id)

    page_block
    |> Block.changeset(%{children: [products_block.id, sales_block.id], updated_by: user.id})
    |> Repo.update!()

    product_title = insert_field!(workspace, products_block.id, user, "Name", :title, "a0")
    product_name = insert_field!(workspace, products_block.id, user, "Description", :text, "a1")
    product_status = insert_field!(workspace, products_block.id, user, "Status", :select, "a2")
    _sales_title = insert_field!(workspace, sales_block.id, user, "Name", :title, "a0")
    sales_product = insert_field!(workspace, sales_block.id, user, "Product", :relation, "a1")
    sales_amount = insert_field!(workspace, sales_block.id, user, "Amount", :number, "a2")
    sales_date = insert_field!(workspace, sales_block.id, user, "Sold at", :datetime, "a3")
    sales_paid = insert_field!(workspace, sales_block.id, user, "Paid", :boolean, "a4")
    _product_revenue = insert_field!(workspace, products_block.id, user, "Revenue", :rollup, "a3")

    active =
      Repo.insert!(
        FieldOption.changeset(%FieldOption{}, %{
          workspace_id: workspace.id,
          table_id: products_block.id,
          field_id: product_status.id,
          name: "Active",
          color: "green",
          rank: "a1"
        })
      )

    product_row = insert_row!(workspace, products_block.id, user)
    sale_row = insert_row!(workspace, sales_block.id, user)
    sold_at = ~U[2026-08-22 10:00:00.000000Z]

    Tables.set_cell!(workspace.id, user.id, %{
      "tableId" => products_block.id,
      "rowId" => product_row.id,
      "fieldId" => product_title.id,
      "value" => "Desk"
    })

    put_cell!(workspace.id, user.id, product_row.id, product_name, "Desk")
    put_cell!(workspace.id, user.id, product_row.id, product_status, active.id)
    put_cell!(workspace.id, user.id, sale_row.id, sales_amount, Decimal.new("99.95"))

    sold_at_ms = DateTime.to_unix(sold_at, :millisecond)
    put_cell!(workspace.id, user.id, sale_row.id, sales_date, sold_at_ms)

    put_cell!(workspace.id, user.id, sale_row.id, sales_paid, true)

    put_cell!(workspace.id, user.id, sale_row.id, sales_product, [product_row.id])

    assert Repo.aggregate(Field, :count) == 9
    assert Repo.get!(Block, product_row.id).text == "Desk"

    refute cell_value(product_row.id, product_title.id)
    assert cell_value(sale_row.id, sales_amount.id) == Decimal.new("99.95")
    assert cell_value(sale_row.id, sales_date.id) == sold_at_ms

    assert Repo.aggregate(
             from(b in Block,
               where: b.type == :page and b.parent_id in ^[products_block.id, sales_block.id]
             ),
             :count
           ) == 2

    assert length(relation_edges()) == 1
    assert Repo.get!(Block, products_block.id).parent_id == page_block.id
    assert Repo.get!(Block, page_block.id).children == [products_block.id, sales_block.id]
    assert Repo.get!(Block, products_block.id).children == []
    assert Repo.get!(Block, sales_block.id).children == []
    assert Repo.get!(Row, product_row.id).rank
    assert Repo.get!(Row, sale_row.id).rank

    available_tables = Tables.serialize_table(workspace.id, products_block.id).availableTables

    assert MapSet.new(Enum.map(available_tables, & &1.id)) ==
             MapSet.new([products_block.id, sales_block.id])

    assert_raise Ecto.NoResultsError, fn ->
      Tables.set_cell!(workspace.id, user.id, %{
        "tableId" => sales_block.id,
        "rowId" => product_row.id,
        "fieldId" => sales_amount.id,
        "value" => "1"
      })
    end
  end

  test "uses the row page title as the required title field value" do
    {workspace, user, _database, table} = create_table_fixture!("title")
    [title_field] = Repo.all(from f in Field, where: f.table_id == ^table.id and f.type == :title)

    row =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => table.id})

    Tables.set_cell!(workspace.id, user.id, %{
      "tableId" => table.id,
      "rowId" => row.id,
      "fieldId" => title_field.id,
      "value" => "Canonical title"
    })

    synced = Tables.serialize_table(workspace.id, table.id)
    assert %{type: :title} = Enum.find(synced.fields, &(&1.type == :title))

    assert %{value: "Canonical title", rowId: row_id, fieldId: field_id} =
             Enum.find(synced.values, &(&1.type == :title))

    assert row_id == row.id
    assert field_id == title_field.id
    assert Repo.get!(Block, row.id).text == "Canonical title"
    assert cell_count() == 0

    assert_raise ArgumentError, "the title field cannot be deleted", fn ->
      Tables.delete_field!(workspace.id, user.id, title_field.id, %{"tableId" => table.id})
    end
  end

  test "relation table discovery includes tables across the workspace" do
    {workspace, user, root, first_table} = create_table_fixture!("relation-discovery")

    other_page =
      Backend.Blocks.create_child!(Repo.get!(Block, root.id), user, %{
        type: :page,
        text: "Other page"
      })

    second_table =
      Backend.Blocks.create_child!(Repo.get!(Block, other_page.id), user, %{
        type: :table,
        text: "Other table"
      })

    available = Tables.serialize_table(workspace.id, first_table.id).availableTables
    available_by_id = Map.new(available, &{&1.id, &1})

    assert Map.has_key?(available_by_id, first_table.id)
    assert available_by_id[second_table.id].name == "Other table"
  end

  test "reorders, moves, deletes, restores, and permanently deletes row pages" do
    {workspace, user, database, source} = create_table_fixture!("rows")

    target =
      Backend.Blocks.create_child!(Repo.get!(Block, database.id), user, %{
        type: :table,
        text: "Target"
      })

    first =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => source.id})

    second =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => source.id})

    view = create_table_view!(user, database, source)
    other_view = create_table_view!(user, database, source)

    Tables.reorder_row!(workspace.id, user.id, second.id, %{
      "tableId" => source.id,
      "viewId" => view.id,
      "beforeRowId" => first.id
    })

    assert Enum.map(Tables.serialize_table(workspace.id, source.id).rows, & &1.id) ==
             [first.id, second.id]

    assert Enum.map(Tables.serialize_table(workspace.id, source.id, view.id).rows, & &1.id) ==
             [second.id, first.id]

    assert Enum.map(
             Tables.serialize_table(workspace.id, source.id, other_view.id).rows,
             & &1.id
           ) == [first.id, second.id]

    assert Repo.aggregate(from(r in Row, where: r.positions != ^%{}), :count) == 1
    assert Repo.get!(Block, source.id).children == [view.id, other_view.id]

    Tables.move_row!(workspace.id, user.id, second.id, %{
      "sourceTableId" => source.id,
      "targetTableId" => target.id
    })

    assert Repo.get!(Block, second.id).parent_id == target.id
    assert Repo.get!(Row, second.id).table_id == target.id
    assert Repo.get!(Block, source.id).children == [view.id, other_view.id]
    assert Repo.get!(Block, target.id).children == []
    assert Repo.aggregate(from(r in Row, where: r.positions != ^%{}), :count) == 0

    Tables.delete_row!(workspace.id, user.id, second.id, %{"tableId" => target.id})
    refute Repo.get!(Block, second.id).alive
    assert Repo.get!(Block, target.id).children == []

    Tables.restore_row!(workspace.id, user.id, second.id, %{"tableId" => target.id})
    assert Repo.get!(Block, second.id).alive
    assert Repo.get!(Row, second.id).alive

    Tables.delete_row!(workspace.id, user.id, second.id, %{"tableId" => target.id})
    Tables.permanently_delete_row!(workspace.id, user.id, second.id, %{"tableId" => target.id})
    refute Repo.get(Block, second.id)
  end

  test "rows keep their order when the ranks between two of them run out" do
    {workspace, user, database, table} = create_table_fixture!("rebalance")
    view = create_table_view!(user, database, table)
    first = insert_row!(workspace, table.id, user)
    last = insert_row!(workspace, table.id, user)

    # Each halves the gap before the last row: 2^32 is used up after some 32.
    placed =
      for _ <- 1..40 do
        id = Ecto.UUID.generate()

        Tables.duplicate_row!(workspace.id, user.id, id, %{
          "tableId" => table.id,
          "sourceRowId" => first.id,
          "beforeRowId" => last.id
        })

        id
      end

    row_ids = fn view_id ->
      Enum.map(Tables.serialize_table(workspace.id, table.id, view_id).rows, & &1.id)
    end

    assert row_ids.(nil) == [first.id] ++ placed ++ [last.id]

    reversed = Enum.reverse(placed)

    for id <- reversed do
      Tables.reorder_row!(workspace.id, user.id, id, %{
        "tableId" => table.id,
        "viewId" => view.id,
        "beforeRowId" => last.id
      })
    end

    assert row_ids.(view.id) == [first.id] ++ reversed ++ [last.id]
    assert row_ids.(nil) == [first.id] ++ placed ++ [last.id]

    # To the start, and to the end.
    reorder = &%{"tableId" => table.id, "viewId" => view.id, "beforeRowId" => &1}
    Tables.reorder_row!(workspace.id, user.id, last.id, reorder.(first.id))
    Tables.reorder_row!(workspace.id, user.id, first.id, reorder.(nil))
    assert row_ids.(view.id) == [last.id] ++ reversed ++ [first.id]

    assert_raise ArgumentError, "target is not in the ordered collection", fn ->
      Tables.reorder_row!(workspace.id, user.id, first.id, reorder.(first.id))
    end
  end

  test "duplicates a row page subtree and its editable property values" do
    {workspace, user, _database, table} = create_table_fixture!("duplicate-row")

    field =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => "Description",
        "type" => "text",
        "rank" => "a2",
        "config" => %{}
      })

    source =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => table.id})

    child =
      Backend.Blocks.create_child!(Repo.get!(Block, source.id), user, %{type: :text, text: "Body"})

    Tables.set_cell!(workspace.id, user.id, %{
      "tableId" => table.id,
      "rowId" => source.id,
      "fieldId" => field.id,
      "value" => "Copied value"
    })

    duplicate_id = Ecto.UUID.generate()

    duplicate =
      Tables.duplicate_row!(workspace.id, user.id, duplicate_id, %{
        "tableId" => table.id,
        "sourceRowId" => source.id
      })

    assert duplicate.parent_id == table.id
    assert Repo.get!(Block, table.id).children == []

    assert Enum.map(Tables.serialize_table(workspace.id, table.id).rows, & &1.id) ==
             [source.id, duplicate.id]

    assert [cloned_child_id] = Repo.get!(Block, duplicate.id).children
    refute cloned_child_id == child.id
    assert Repo.get!(Block, cloned_child_id).text == "Body"

    assert cell_value(duplicate.id, field.id) == "Copied value"
  end

  test "reorders and converts fields, rewriting their values" do
    {workspace, user, _database, table} = create_table_fixture!("fields")

    text_field =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => "Amount",
        "type" => "text",
        "rank" => "a2",
        "config" => %{}
      })

    other_field =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => "Other",
        "type" => "text",
        "rank" => "a3",
        "config" => %{}
      })

    row =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => table.id})

    Tables.set_cell!(workspace.id, user.id, %{
      "tableId" => table.id,
      "rowId" => row.id,
      "fieldId" => text_field.id,
      "value" => "42.50"
    })

    Tables.convert_field!(workspace.id, user.id, text_field.id, %{
      "tableId" => table.id,
      "type" => "number",
      "config" => %{}
    })

    assert cell_value(row.id, text_field.id) == Decimal.new("42.50")

    Tables.reorder_field!(workspace.id, user.id, other_field.id, %{
      "tableId" => table.id,
      "beforeFieldId" => text_field.id
    })

    visible_fields =
      Tables.serialize_table(workspace.id, table.id).fields
      |> Enum.reject(& &1.system)

    assert [%{type: :title}, %{id: other_id}, %{id: amount_id}] = visible_fields

    assert other_id == other_field.id
    assert amount_id == text_field.id

    Tables.delete_field!(workspace.id, user.id, other_field.id, %{"tableId" => table.id})
    refute Repo.get!(Field, other_field.id).alive
    Tables.restore_field!(workspace.id, user.id, other_field.id, %{"tableId" => table.id})
    assert Repo.get!(Field, other_field.id).alive

    Tables.delete_field!(workspace.id, user.id, other_field.id, %{"tableId" => table.id})

    Tables.permanently_delete_field!(workspace.id, user.id, other_field.id, %{
      "tableId" => table.id
    })

    refute Repo.get(Field, other_field.id)
  end

  test "manages select options through explicit ordered operations" do
    {workspace, user, _database, table} = create_table_fixture!("options")

    field =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => "Status",
        "type" => "select",
        "rank" => "a2",
        "config" => %{}
      })

    first =
      Tables.create_field_option!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "fieldId" => field.id,
        "name" => "First",
        "rank" => "a1"
      })

    second =
      Tables.create_field_option!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "fieldId" => field.id,
        "name" => "Second",
        "rank" => "a2"
      })

    Tables.reorder_field_option!(workspace.id, user.id, second.id, %{
      "tableId" => table.id,
      "fieldId" => field.id,
      "beforeOptionId" => first.id
    })

    assert [second.id, first.id] ==
             Repo.all(
               from option in FieldOption,
                 where: option.field_id == ^field.id and option.alive == true,
                 order_by: [asc: option.rank, asc: option.id],
                 select: option.id
             )

    synced_field =
      workspace.id
      |> Tables.serialize_table(table.id)
      |> Map.fetch!(:fields)
      |> Enum.find(&(&1.id == field.id))

    assert Enum.map(synced_field.options, & &1.id) == [second.id, first.id]

    duplicate_label =
      Tables.create_field_option!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "fieldId" => field.id,
        "name" => "Second",
        "rank" => "a3"
      })

    refute duplicate_label.id == second.id

    assert Repo.aggregate(
             from(option in FieldOption,
               where: option.field_id == ^field.id and option.name == "Second"
             ),
             :count
           ) == 2

    Tables.update_field_option!(workspace.id, user.id, first.id, %{
      "tableId" => table.id,
      "fieldId" => field.id,
      "name" => "Renamed"
    })

    Tables.delete_field_option!(workspace.id, user.id, first.id, %{
      "tableId" => table.id,
      "fieldId" => field.id
    })

    refute Repo.get!(FieldOption, first.id).alive

    Tables.restore_field_option!(workspace.id, user.id, first.id, %{
      "tableId" => table.id,
      "fieldId" => field.id
    })

    assert Repo.get!(FieldOption, first.id).alive

    row =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => table.id})

    put_cell!(workspace.id, user.id, row.id, field, first.id)

    Tables.delete_field_option!(workspace.id, user.id, first.id, %{
      "tableId" => table.id,
      "fieldId" => field.id
    })

    refute cell_value(row.id, field.id)
  end

  test "integrity audit reports no issues for a valid table" do
    {workspace, _user, _database, _table} = create_table_fixture!("audit")
    assert Backend.Tables.Integrity.audit(workspace.id) == []
  end

  test "integrity audit detects and relation writes repair a missing reciprocal edge" do
    {workspace, user, database, left} = create_table_fixture!("audit-relation-edge")

    right =
      Backend.Blocks.create_child!(Repo.get!(Block, database.id), user, %{
        type: :table,
        text: "Right"
      })

    left_row =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => left.id})

    right_row =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => right.id})

    {left_field, right_field} = create_two_way_fields!(workspace, user, left, right)
    set_cell!(workspace, user, left, left_row, left_field, [right_row.id])

    put_cell!(workspace.id, user.id, right_row.id, right_field, [])

    left_id = left.id
    left_row_id = left_row.id

    assert [
             %{
               kind: :relation_inverse_edge_missing,
               id: ^left_id,
               related_id: ^left_row_id
             }
           ] = Backend.Tables.Integrity.audit(workspace.id)

    set_cell!(workspace, user, left, left_row, left_field, [right_row.id])
    assert Backend.Tables.Integrity.audit(workspace.id) == []
  end

  test "integrity audit detects and field updates repair a broken relation pair" do
    {workspace, user, database, left} = create_table_fixture!("audit-relation-pair")

    right =
      Backend.Blocks.create_child!(Repo.get!(Block, database.id), user, %{
        type: :table,
        text: "Right"
      })

    {left_field, right_field} = create_two_way_fields!(workspace, user, left, right)

    from(field in Field, where: field.id == ^right_field.id)
    |> Repo.update_all(set: [config: Map.delete(right_field.config, "twoWayFieldId")])

    assert Enum.any?(Backend.Tables.Integrity.audit(workspace.id), fn issue ->
             issue.kind == :relation_pair_config_mismatch and issue.id == left.id and
               issue.related_id == left_field.id
           end)

    Tables.update_field!(workspace.id, user.id, left_field.id, %{
      "tableId" => left.id,
      "config" => left_field.config
    })

    assert Backend.Tables.Integrity.audit(workspace.id) == []
  end

  test "integrity audit detects stored one-relation cardinality violations" do
    {workspace, user, database, left} = create_table_fixture!("audit-relation-cardinality")

    right =
      Backend.Blocks.create_child!(Repo.get!(Block, database.id), user, %{
        type: :table,
        text: "Right"
      })

    left_row =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => left.id})

    right_rows =
      for _ <- 1..2,
          do:
            Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{
              "tableId" => right.id
            })

    field = create_relation_field!(workspace, user, left, right, "Right", "one")

    put_cell!(workspace.id, user.id, left_row.id, field, Enum.map(right_rows, & &1.id))

    assert Enum.any?(Backend.Tables.Integrity.audit(workspace.id), fn issue ->
             issue.kind == :relation_cardinality_mismatch and issue.id == left.id and
               issue.related_id == left_row.id
           end)
  end

  test "database constraints reject storing row membership in table children" do
    {workspace, user, _database, table} = create_table_fixture!("duplicate-membership")

    row =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => table.id})

    assert_raise Ecto.ConstraintError, fn ->
      Repo.transaction(fn ->
        table
        |> Repo.reload!()
        |> Block.changeset(%{children: [row.id, row.id], updated_by: user.id})
        |> Repo.update!()
      end)
    end
  end

  test "deferred database constraints reject a live page in a table that isn't a row's" do
    {workspace, user, _database, table} = create_table_fixture!("missing-membership")

    row =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => table.id})

    assert_raise Postgrex.Error, ~r/invalid table structure/, fn ->
      Repo.transaction(fn ->
        row
        |> Repo.reload!()
        |> Block.changeset(%{table_row: false, updated_by: user.id})
        |> Repo.update!()

        Repo.query!("SET CONSTRAINTS blocks_validate_table_structure IMMEDIATE")
      end)
    end

    assert Repo.get!(Block, table.id).children == []
    assert Repo.get!(Block, row.id).table_row
  end

  test "deferred database constraints require one live title field" do
    {workspace, _user, _database, table} = create_table_fixture!("required-title")
    title = Repo.get_by!(Field, table_id: table.id, type: :title, alive: true)

    assert_raise Postgrex.Error, ~r/must have exactly one live title field/, fn ->
      Repo.transaction(fn ->
        title |> Field.changeset(%{alive: false}) |> Repo.update!()
        Repo.query!("SET CONSTRAINTS table_fields_validate_structure IMMEDIATE")
      end)
    end

    assert Repo.get!(Field, title.id).alive
    assert Backend.Tables.Integrity.audit(workspace.id) == []
  end

  test "field mutations cannot cross table ownership" do
    {workspace, user, database, table} = create_table_fixture!("field-ownership")

    other =
      Backend.Blocks.create_child!(Repo.get!(Block, database.id), user, %{
        type: :table,
        text: "Other"
      })

    field =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => "Value",
        "type" => "text",
        "rank" => "a2",
        "config" => %{}
      })

    assert_raise Ecto.NoResultsError, fn ->
      Tables.update_field!(workspace.id, user.id, field.id, %{
        "tableId" => other.id,
        "name" => "Wrong table"
      })
    end
  end

  test "strictly validates cell values and stores null as absence" do
    {workspace, user, _database, table} = create_table_fixture!("strict-values")

    row =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => table.id})

    fields =
      for {name, type, rank} <- [
            {"Text", "text", "a2"},
            {"Number", "number", "a3"},
            {"Boolean", "boolean", "a4"},
            {"Date", "datetime", "a5"}
          ],
          into: %{} do
        field =
          Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
            "tableId" => table.id,
            "name" => name,
            "type" => type,
            "rank" => rank,
            "config" =>
              if(type == "datetime",
                do: %{"dateFormat" => "iso", "includeTime" => true},
                else: %{}
              )
          })

        {type, field}
      end

    assert_raise ArgumentError, "text value must be a string or null", fn ->
      set_cell!(workspace, user, table, row, fields["text"], 123)
    end

    assert_raise ArgumentError, "number value must be a decimal string or null", fn ->
      set_cell!(workspace, user, table, row, fields["number"], 12.5)
    end

    assert_raise ArgumentError, "boolean value must be true or false", fn ->
      set_cell!(workspace, user, table, row, fields["boolean"], "false")
    end

    assert_raise ArgumentError, "boolean value must be true or false", fn ->
      set_cell!(workspace, user, table, row, fields["boolean"], nil)
    end

    assert_raise ArgumentError, ~r/datetime value must be a Unix epoch millisecond integer or null/, fn ->
      set_cell!(workspace, user, table, row, fields["datetime"], "tomorrow")
    end

    assert_raise KeyError, fn ->
      Tables.set_cell!(workspace.id, user.id, %{
        "tableId" => table.id,
        "rowId" => row.id,
        "fieldId" => fields["text"].id
      })
    end

    set_cell!(workspace, user, table, row, fields["text"], "hello")
    set_cell!(workspace, user, table, row, fields["number"], "12.500")
    set_cell!(workspace, user, table, row, fields["boolean"], false)

    dt_ms = DateTime.to_unix(~U[2026-08-24 10:34:56.000Z], :millisecond)
    set_cell!(workspace, user, table, row, fields["datetime"], dt_ms)

    values = Tables.serialize_table(workspace.id, table.id).values
    assert Enum.find(values, &(&1.fieldId == fields["number"].id)).value == "12.5"
    assert Enum.find(values, &(&1.fieldId == fields["boolean"].id)).value == false
    assert Enum.find(values, &(&1.fieldId == fields["datetime"].id)).value == dt_ms

    for {type, field} <- fields, type != "boolean" do
      set_cell!(workspace, user, table, row, field, nil)
      refute cell_value(row.id, field.id)
    end
  end

  test "stores date ranges, multi-select values, and grouped statuses end to end" do
    {workspace, user, _database, table} = create_table_fixture!("property-types")

    row =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => table.id})

    date =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => "Window",
        "type" => "datetime",
        "rank" => "a2",
        "config" => %{"dateFormat" => "iso", "includeTime" => false}
      })

    tags =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => "Tags",
        "type" => "multi_select",
        "rank" => "a3",
        "config" => %{}
      })

    status =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => "Status",
        "type" => "status",
        "rank" => "a4",
        "config" => %{}
      })

    first_tag =
      Tables.create_field_option!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "fieldId" => tags.id,
        "name" => "Backend",
        "color" => "blue",
        "rank" => "a1"
      })

    second_tag =
      Tables.create_field_option!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "fieldId" => tags.id,
        "name" => "Urgent",
        "color" => "red",
        "rank" => "a2"
      })

    status_options =
      Repo.all(
        from option in FieldOption, where: option.field_id == ^status.id, order_by: option.rank
      )

    assert Enum.map(status_options, & &1.group) == ["to_do", "in_progress", "complete"]

    aug24 = DateTime.to_unix(~U[2026-08-24 00:00:00Z], :millisecond)
    set_cell!(workspace, user, table, row, date, aug24)

    set_cell!(workspace, user, table, row, tags, [second_tag.id, first_tag.id])
    set_cell!(workspace, user, table, row, status, List.last(status_options).id)

    response = Tables.serialize_table(workspace.id, table.id)

    assert Enum.find(response.values, &(&1.fieldId == date.id)).value == aug24

    assert Enum.find(response.values, &(&1.fieldId == tags.id)).value == [
             second_tag.id,
             first_tag.id
           ]

    assert Enum.find(response.values, &(&1.fieldId == status.id)).value ==
             List.last(status_options).id

    assert_raise Ecto.NoResultsError, fn ->
      set_cell!(workspace, user, table, row, status, first_tag.id)
    end

    Tables.delete_field_option!(workspace.id, user.id, second_tag.id, %{
      "tableId" => table.id,
      "fieldId" => tags.id
    })

    assert cell_value(row.id, tags.id) == [first_tag.id]
    assert cell_value(row.id, status.id)
    assert Backend.Tables.Integrity.audit(workspace.id) == []
  end

  test "status fields always use a configurable live default" do
    {workspace, user, database, table} = create_table_fixture!("status-default")
    existing_row = insert_row!(workspace, table.id, user)

    status =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => "Status",
        "type" => "status",
        "rank" => "a2",
        "config" => %{}
      })

    options =
      Repo.all(
        from option in FieldOption, where: option.field_id == ^status.id, order_by: option.rank
      )

    default = Enum.find(options, &(&1.id == status.config["defaultOptionId"]))
    assert default.name == "Not started"

    assert cell_value(existing_row.id, status.id) == default.id

    next_default = Enum.find(options, &(&1.group == "in_progress"))

    status =
      Tables.update_field!(workspace.id, user.id, status.id, %{
        "tableId" => table.id,
        "config" => %{"defaultOptionId" => next_default.id}
      })

    assert status.config["defaultOptionId"] == next_default.id

    new_row = insert_row!(workspace, table.id, user)

    assert cell_value(new_row.id, status.id) == next_default.id

    assert_raise ArgumentError, "status value must be an option UUID", fn ->
      set_cell!(workspace, user, table, new_row, status, nil)
    end

    done = Enum.find(options, &(&1.group == "complete"))
    set_cell!(workspace, user, table, existing_row, status, done.id)

    Tables.delete_field_option!(workspace.id, user.id, done.id, %{
      "tableId" => table.id,
      "fieldId" => status.id
    })

    assert cell_value(existing_row.id, status.id) == next_default.id

    assert_raise ArgumentError, "the default status option cannot be deleted", fn ->
      Tables.delete_field_option!(workspace.id, user.id, next_default.id, %{
        "tableId" => table.id,
        "fieldId" => status.id
      })
    end

    target_table =
      Backend.Blocks.create_child!(Repo.get!(Block, database.id), user, %{
        type: :table,
        text: "Target"
      })

    target_status =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => target_table.id,
        "name" => "Status",
        "type" => "status",
        "rank" => "a2",
        "config" => %{}
      })

    Tables.move_row!(workspace.id, user.id, new_row.id, %{
      "sourceTableId" => table.id,
      "targetTableId" => target_table.id
    })

    assert cell_value(new_row.id, target_status.id) == target_status.config["defaultOptionId"]

    assert Backend.Tables.Integrity.audit(workspace.id) == []
  end

  test "person fields store ordered workspace users and retain former members" do
    {workspace, user, database, table} = create_table_fixture!("person-field")

    member =
      workspace_user_fixture!(workspace, %{
        email: "person-member@example.local",
        name: "Person Member"
      })

    outsider_workspace = workspace_fixture!("Outsider Workspace")

    outsider =
      workspace_user_fixture!(outsider_workspace, %{
        email: "person-outsider@example.local",
        name: "Person Outsider"
      })

    row = insert_row!(workspace, table.id, user)

    field =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => "People",
        "type" => "person",
        "rank" => "a2",
        "config" => %{"cardinality" => "many"}
      })

    set_cell!(workspace, user, table, row, field, [member.id, user.id])

    assert cell_value(row.id, field.id) == [member.id, user.id]

    response = Tables.serialize_table(workspace.id, table.id)
    assert Enum.find(response.values, &(&1.fieldId == field.id)).value == [member.id, user.id]
    assert Enum.find(response.people, &(&1.id == member.id)).active

    source_table =
      Backend.Blocks.create_child!(Repo.get!(Block, database.id), user, %{
        type: :table,
        text: "Assignments"
      })

    relation =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => source_table.id,
        "name" => "Target",
        "type" => "relation",
        "rank" => "a2",
        "config" => %{"targetTableId" => table.id, "cardinality" => "many"}
      })

    rollup =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => source_table.id,
        "name" => "People",
        "type" => "rollup",
        "rank" => "a3",
        "config" => %{
          "relationFieldId" => relation.id,
          "targetFieldId" => field.id,
          "aggregation" => "show_original"
        }
      })

    source_row = insert_row!(workspace, source_table.id, user)
    set_cell!(workspace, user, source_table, source_row, relation, [row.id])

    assert %{value: %{valueType: :person, value: [member_id, user_id]}} =
             Enum.find(
               Tables.serialize_table(workspace.id, source_table.id).values,
               &(&1.fieldId == rollup.id)
             )

    assert member_id == member.id
    assert user_id == user.id

    assert_raise ArgumentError, "person field already contains rows with multiple people", fn ->
      Tables.update_field!(workspace.id, user.id, field.id, %{
        "tableId" => table.id,
        "config" => %{"cardinality" => "one"}
      })
    end

    set_cell!(workspace, user, table, row, field, [member.id])

    field =
      Tables.update_field!(workspace.id, user.id, field.id, %{
        "tableId" => table.id,
        "config" => %{"cardinality" => "one"}
      })

    assert field.config["cardinality"] == "one"

    assert_raise ArgumentError, "person must have access to the workspace", fn ->
      set_cell!(workspace, user, table, row, field, [outsider.id])
    end

    assert cell_value(row.id, field.id) == [member.id]

    member
    |> WorkspaceUser.changeset(%{status: "suspended"})
    |> Repo.update!()

    response = Tables.serialize_table(workspace.id, table.id)
    assert Enum.find(response.people, &(&1.id == member.id)).active == false
    assert Enum.find(response.values, &(&1.fieldId == field.id)).value == [member.id]

    assert_raise ArgumentError, "person must have access to the workspace", fn ->
      set_cell!(workspace, user, table, row, field, [member.id])
    end

    set_cell!(workspace, user, table, row, field, [])
    assert cell_count(field.id) == 0
    assert Backend.Tables.Integrity.audit(workspace.id) == []
  end

  test "validates conversion config before replacing values and cleans deleted fields" do
    {workspace, user, _database, table} = create_table_fixture!("field-cleanup")

    assert_raise Ecto.InvalidChangesetError, fn ->
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => "Invalid",
        "type" => "text",
        "rank" => "a1",
        "config" => %{"unknown" => true}
      })
    end

    field =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => "Value",
        "type" => "text",
        "rank" => "a2",
        "config" => %{}
      })

    row =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => table.id})

    set_cell!(workspace, user, table, row, field, "42")

    assert_raise Ecto.InvalidChangesetError, fn ->
      Tables.convert_field!(workspace.id, user.id, field.id, %{
        "tableId" => table.id,
        "type" => "number",
        "config" => %{"unknown" => true}
      })
    end

    assert cell_value(row.id, field.id) == "42"

    Tables.delete_field!(workspace.id, user.id, field.id, %{"tableId" => table.id})
    assert cell_count(field.id) == 0
  end

  test "writes select and relation cells through the same validated boundary" do
    {workspace, user, database, table} = create_table_fixture!("collection-values")

    target_table =
      Backend.Blocks.create_child!(Repo.get!(Block, database.id), user, %{
        type: :table,
        text: "Targets"
      })

    source_row =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => table.id})

    target_row =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => target_table.id
      })

    select_field =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => "Status",
        "type" => "select",
        "rank" => "a2",
        "config" => %{}
      })

    option =
      Tables.create_field_option!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "fieldId" => select_field.id,
        "name" => "Ready",
        "rank" => "a1"
      })

    relation_field =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => "Targets",
        "type" => "relation",
        "rank" => "a3",
        "config" => %{"targetTableId" => target_table.id, "cardinality" => "many"}
      })

    set_cell!(workspace, user, table, source_row, select_field, option.id)
    set_cell!(workspace, user, table, source_row, relation_field, [target_row.id])

    values = Tables.serialize_table(workspace.id, table.id).values

    assert %{type: :select, value: option_id} =
             Enum.find(values, &(&1.fieldId == select_field.id))

    assert option_id == option.id

    assert %{type: :relation, value: [target_id]} =
             Enum.find(values, &(&1.fieldId == relation_field.id))

    assert target_id == target_row.id

    assert_raise Ecto.NoResultsError, fn ->
      set_cell!(workspace, user, table, source_row, relation_field, [source_row.id])
    end

    set_cell!(workspace, user, table, source_row, select_field, nil)
    set_cell!(workspace, user, table, source_row, relation_field, nil)
    refute cell_value(source_row.id, select_field.id)
    refute Enum.any?(relation_edges(), &(&1.source_row_id == source_row.id))
  end

  test "two-way relations update both fields and enforce inverse cardinality" do
    {workspace, user, database, products} = create_table_fixture!("two-way-relations")

    sales =
      Backend.Blocks.create_child!(Repo.get!(Block, database.id), user, %{
        type: :table,
        text: "Sales"
      })

    product_a =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => products.id})

    product_b =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => products.id})

    sale =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => sales.id})

    product_sales =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => products.id,
        "name" => "Sales",
        "type" => "relation",
        "rank" => "a2",
        "config" => %{"targetTableId" => sales.id, "cardinality" => "many"}
      })

    sale_product =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => sales.id,
        "name" => "Product",
        "type" => "relation",
        "rank" => "a2",
        "config" => %{"targetTableId" => products.id, "cardinality" => "one"}
      })

    Tables.update_field!(workspace.id, user.id, product_sales.id, %{
      "tableId" => products.id,
      "config" => %{
        "targetTableId" => sales.id,
        "cardinality" => "many",
        "twoWayFieldId" => sale_product.id
      }
    })

    assert Repo.get!(Field, sale_product.id).config["twoWayFieldId"] == product_sales.id

    set_cell!(workspace, user, products, product_a, product_sales, [sale.id])

    assert relation_targets(workspace.id, products.id, product_a.id, product_sales.id) == [
             sale.id
           ]

    assert relation_targets(workspace.id, sales.id, sale.id, sale_product.id) == [product_a.id]

    set_cell!(workspace, user, products, product_b, product_sales, [sale.id])

    assert relation_targets(workspace.id, products.id, product_a.id, product_sales.id) == []

    assert relation_targets(workspace.id, products.id, product_b.id, product_sales.id) == [
             sale.id
           ]

    assert relation_targets(workspace.id, sales.id, sale.id, sale_product.id) == [product_b.id]

    Tables.remove_relation!(workspace.id, user.id, %{
      "tableId" => products.id,
      "rowId" => product_b.id,
      "fieldId" => product_sales.id,
      "targetRowId" => sale.id
    })

    assert relation_targets(workspace.id, products.id, product_b.id, product_sales.id) == []
    assert relation_targets(workspace.id, sales.id, sale.id, sale_product.id) == []

    Tables.add_relation!(workspace.id, user.id, %{
      "tableId" => products.id,
      "rowId" => product_a.id,
      "fieldId" => product_sales.id,
      "targetRowId" => sale.id
    })

    assert relation_targets(workspace.id, products.id, product_a.id, product_sales.id) == [
             sale.id
           ]

    assert relation_targets(workspace.id, sales.id, sale.id, sale_product.id) == [product_a.id]

    assert_raise Ecto.NoResultsError, fn ->
      Tables.add_relation!(workspace.id, user.id, %{
        "tableId" => products.id,
        "rowId" => product_b.id,
        "fieldId" => product_sales.id,
        "targetRowId" => Ecto.UUID.generate()
      })
    end

    assert relation_targets(workspace.id, products.id, product_a.id, product_sales.id) == [
             sale.id
           ]

    assert relation_targets(workspace.id, sales.id, sale.id, sale_product.id) == [product_a.id]
  end

  test "relation configuration rejects mismatched inverse fields without changing either field" do
    {workspace, user, database, source} = create_table_fixture!("relation-config")

    target =
      Backend.Blocks.create_child!(Repo.get!(Block, database.id), user, %{
        type: :table,
        text: "Target"
      })

    other =
      Backend.Blocks.create_child!(Repo.get!(Block, database.id), user, %{
        type: :table,
        text: "Other"
      })

    source_field =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => source.id,
        "name" => "Target",
        "type" => "relation",
        "rank" => "a2",
        "config" => %{"targetTableId" => target.id, "cardinality" => "many"}
      })

    wrong_inverse =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => target.id,
        "name" => "Other",
        "type" => "relation",
        "rank" => "a2",
        "config" => %{"targetTableId" => other.id, "cardinality" => "many"}
      })

    assert_raise ArgumentError, "inverse relation field must target the source table", fn ->
      Tables.update_field!(workspace.id, user.id, source_field.id, %{
        "tableId" => source.id,
        "config" => %{
          "targetTableId" => target.id,
          "cardinality" => "many",
          "twoWayFieldId" => wrong_inverse.id
        }
      })
    end

    refute Map.has_key?(Repo.get!(Field, source_field.id).config, "twoWayFieldId")
    refute Map.has_key?(Repo.get!(Field, wrong_inverse.id).config, "twoWayFieldId")
  end

  test "pairing populated one-way relation fields merges and mirrors their edges" do
    {workspace, user, database, left} = create_table_fixture!("relation-pair-existing")

    right =
      Backend.Blocks.create_child!(Repo.get!(Block, database.id), user, %{
        type: :table,
        text: "Right"
      })

    [left_a, left_b] =
      for _ <- 1..2,
          do:
            Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{
              "tableId" => left.id
            })

    [right_a, right_b] =
      for _ <- 1..2,
          do:
            Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{
              "tableId" => right.id
            })

    left_field = create_relation_field!(workspace, user, left, right, "Right", "many")
    right_field = create_relation_field!(workspace, user, right, left, "Left", "many")

    set_cell!(workspace, user, left, left_a, left_field, [right_a.id])
    set_cell!(workspace, user, right, right_b, right_field, [left_b.id])

    Tables.update_field!(workspace.id, user.id, left_field.id, %{
      "tableId" => left.id,
      "config" => %{
        "targetTableId" => right.id,
        "cardinality" => "many",
        "twoWayFieldId" => right_field.id
      }
    })

    assert_relation_pair!(workspace.id, left_field, right_field, left_a.id, right_a.id)
    assert_relation_pair!(workspace.id, left_field, right_field, left_b.id, right_b.id)
    assert length(relation_edges()) == 4
  end

  test "unpairing a two-way relation preserves both fields and their values" do
    {workspace, user, database, left} = create_table_fixture!("relation-unpair")

    right =
      Backend.Blocks.create_child!(Repo.get!(Block, database.id), user, %{
        type: :table,
        text: "Right"
      })

    left_row =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => left.id})

    right_row =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => right.id})

    {left_field, right_field} = create_two_way_fields!(workspace, user, left, right)
    set_cell!(workspace, user, left, left_row, left_field, [right_row.id])

    Tables.update_field!(workspace.id, user.id, left_field.id, %{
      "tableId" => left.id,
      "config" => %{"targetTableId" => right.id, "cardinality" => "many"}
    })

    assert relation_targets(workspace.id, left.id, left_row.id, left_field.id) == [right_row.id]
    assert relation_targets(workspace.id, right.id, right_row.id, right_field.id) == [left_row.id]
    refute Map.has_key?(Repo.get!(Field, left_field.id).config, "twoWayFieldId")
    refute Map.has_key?(Repo.get!(Field, right_field.id).config, "twoWayFieldId")
  end

  test "pairing populated fields rejects merged cardinality conflicts atomically" do
    {workspace, user, database, left} = create_table_fixture!("relation-pair-conflict")

    right =
      Backend.Blocks.create_child!(Repo.get!(Block, database.id), user, %{
        type: :table,
        text: "Right"
      })

    left_row =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => left.id})

    [right_a, right_b] =
      for _ <- 1..2,
          do:
            Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{
              "tableId" => right.id
            })

    left_field = create_relation_field!(workspace, user, left, right, "Right", "one")
    right_field = create_relation_field!(workspace, user, right, left, "Left", "many")
    set_cell!(workspace, user, left, left_row, left_field, [right_a.id])
    set_cell!(workspace, user, right, right_b, right_field, [left_row.id])

    assert_raise ArgumentError, "pairing relation fields would violate cardinality", fn ->
      Tables.update_field!(workspace.id, user.id, left_field.id, %{
        "tableId" => left.id,
        "config" => %{
          "targetTableId" => right.id,
          "cardinality" => "one",
          "twoWayFieldId" => right_field.id
        }
      })
    end

    assert relation_targets(workspace.id, left.id, left_row.id, left_field.id) == [right_a.id]
    assert relation_targets(workspace.id, right.id, right_b.id, right_field.id) == [left_row.id]
    refute Map.has_key?(Repo.get!(Field, left_field.id).config, "twoWayFieldId")
    refute Map.has_key?(Repo.get!(Field, right_field.id).config, "twoWayFieldId")
  end

  test "many-to-many replacements keep the inverse edges exact and duplicate-free" do
    {workspace, user, database, left} = create_table_fixture!("relation-many-many")

    right =
      Backend.Blocks.create_child!(Repo.get!(Block, database.id), user, %{
        type: :table,
        text: "Right"
      })

    left_row =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => left.id})

    [right_a, right_b, right_c] =
      for _ <- 1..3,
          do:
            Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{
              "tableId" => right.id
            })

    {left_field, right_field} = create_two_way_fields!(workspace, user, left, right)
    set_cell!(workspace, user, left, left_row, left_field, [right_a.id, right_b.id])
    set_cell!(workspace, user, left, left_row, left_field, [right_b.id, right_c.id])

    assert relation_targets(workspace.id, left.id, left_row.id, left_field.id) == [
             right_b.id,
             right_c.id
           ]

    assert relation_targets(workspace.id, right.id, right_a.id, right_field.id) == []
    assert relation_targets(workspace.id, right.id, right_b.id, right_field.id) == [left_row.id]
    assert relation_targets(workspace.id, right.id, right_c.id, right_field.id) == [left_row.id]
    assert length(relation_edges()) == 4
  end

  test "one-to-one relations displace the old pair when written from either side" do
    {workspace, user, database, left} = create_table_fixture!("relation-one-one")

    right =
      Backend.Blocks.create_child!(Repo.get!(Block, database.id), user, %{
        type: :table,
        text: "Right"
      })

    [left_a, left_b] =
      for _ <- 1..2,
          do:
            Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{
              "tableId" => left.id
            })

    [right_a, right_b] =
      for _ <- 1..2,
          do:
            Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{
              "tableId" => right.id
            })

    left_field = create_relation_field!(workspace, user, left, right, "Right", "one")
    right_field = create_relation_field!(workspace, user, right, left, "Left", "one")

    left_field =
      Tables.update_field!(workspace.id, user.id, left_field.id, %{
        "tableId" => left.id,
        "config" => %{
          "targetTableId" => right.id,
          "cardinality" => "one",
          "twoWayFieldId" => right_field.id
        }
      })

    right_field = Repo.get!(Field, right_field.id)
    set_cell!(workspace, user, left, left_a, left_field, [right_a.id])
    set_cell!(workspace, user, right, right_b, right_field, [left_a.id])

    assert relation_targets(workspace.id, right.id, right_a.id, right_field.id) == []
    assert_relation_pair!(workspace.id, left_field, right_field, left_a.id, right_b.id)

    set_cell!(workspace, user, right, right_b, right_field, [left_b.id])

    assert relation_targets(workspace.id, left.id, left_a.id, left_field.id) == []
    assert_relation_pair!(workspace.id, left_field, right_field, left_b.id, right_b.id)
    assert length(relation_edges()) == 2
  end

  test "repeating relation additions and removals is idempotent" do
    {workspace, user, database, left} = create_table_fixture!("relation-idempotent")

    right =
      Backend.Blocks.create_child!(Repo.get!(Block, database.id), user, %{
        type: :table,
        text: "Right"
      })

    left_row =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => left.id})

    right_row =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => right.id})

    {left_field, right_field} = create_two_way_fields!(workspace, user, left, right)

    for _ <- 1..3 do
      Tables.add_relation!(workspace.id, user.id, %{
        "tableId" => left.id,
        "rowId" => left_row.id,
        "fieldId" => left_field.id,
        "targetRowId" => right_row.id
      })
    end

    assert_relation_pair!(workspace.id, left_field, right_field, left_row.id, right_row.id)
    assert length(relation_edges()) == 2

    for _ <- 1..3 do
      Tables.remove_relation!(workspace.id, user.id, %{
        "tableId" => left.id,
        "rowId" => left_row.id,
        "fieldId" => left_field.id,
        "targetRowId" => right_row.id
      })
    end

    assert length(relation_edges()) == 0
  end

  test "two-way self relations use distinct fields and remain symmetric" do
    {workspace, user, _database, table} = create_table_fixture!("relation-self")

    [first, second] =
      for _ <- 1..2,
          do:
            Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{
              "tableId" => table.id
            })

    next_field = create_relation_field!(workspace, user, table, table, "Next", "many")
    previous_field = create_relation_field!(workspace, user, table, table, "Previous", "many")

    next_field =
      Tables.update_field!(workspace.id, user.id, next_field.id, %{
        "tableId" => table.id,
        "config" => %{
          "targetTableId" => table.id,
          "cardinality" => "many",
          "twoWayFieldId" => previous_field.id
        }
      })

    previous_field = Repo.get!(Field, previous_field.id)
    set_cell!(workspace, user, table, first, next_field, [second.id])
    assert_relation_pair!(workspace.id, next_field, previous_field, first.id, second.id)
    assert length(relation_edges()) == 2
  end

  test "moving a related row to another table removes both relation directions" do
    {workspace, user, database, left} = create_table_fixture!("relation-row-move")

    right =
      Backend.Blocks.create_child!(Repo.get!(Block, database.id), user, %{
        type: :table,
        text: "Right"
      })

    destination =
      Backend.Blocks.create_child!(Repo.get!(Block, database.id), user, %{
        type: :table,
        text: "Destination"
      })

    left_row =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => left.id})

    right_row =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => right.id})

    {left_field, right_field} = create_two_way_fields!(workspace, user, left, right)
    set_cell!(workspace, user, left, left_row, left_field, [right_row.id])

    Tables.move_row!(workspace.id, user.id, right_row.id, %{
      "sourceTableId" => right.id,
      "targetTableId" => destination.id
    })

    assert relation_targets(workspace.id, left.id, left_row.id, left_field.id) == []
    assert relation_targets(workspace.id, right.id, right_row.id, right_field.id) == []

    refute Enum.any?(
             relation_edges(),
             &(&1.source_row_id == right_row.id or &1.target_row_id == right_row.id)
           )
  end

  test "changing a relation target clears the changed field but preserves the former inverse" do
    {workspace, user, database, left} = create_table_fixture!("relation-target-change")

    right =
      Backend.Blocks.create_child!(Repo.get!(Block, database.id), user, %{
        type: :table,
        text: "Right"
      })

    replacement =
      Backend.Blocks.create_child!(Repo.get!(Block, database.id), user, %{
        type: :table,
        text: "Replacement"
      })

    left_row =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => left.id})

    right_row =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => right.id})

    {left_field, right_field} = create_two_way_fields!(workspace, user, left, right)
    set_cell!(workspace, user, left, left_row, left_field, [right_row.id])

    Tables.update_field!(workspace.id, user.id, left_field.id, %{
      "tableId" => left.id,
      "config" => %{"targetTableId" => replacement.id, "cardinality" => "many"}
    })

    assert relation_targets(workspace.id, left.id, left_row.id, left_field.id) == []
    assert relation_targets(workspace.id, right.id, right_row.id, right_field.id) == [left_row.id]
    refute Map.has_key?(Repo.get!(Field, right_field.id).config, "twoWayFieldId")
  end

  test "narrowing relation cardinality rejects existing multiple targets atomically" do
    {workspace, user, database, left} = create_table_fixture!("relation-cardinality-narrow")

    right =
      Backend.Blocks.create_child!(Repo.get!(Block, database.id), user, %{
        type: :table,
        text: "Right"
      })

    left_row =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => left.id})

    right_rows =
      for _ <- 1..2,
          do:
            Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{
              "tableId" => right.id
            })

    field = create_relation_field!(workspace, user, left, right, "Right", "many")
    set_cell!(workspace, user, left, left_row, field, Enum.map(right_rows, & &1.id))

    assert_raise ArgumentError,
                 "relation field already contains rows with multiple targets",
                 fn ->
                   Tables.update_field!(workspace.id, user.id, field.id, %{
                     "tableId" => left.id,
                     "config" => %{"targetTableId" => right.id, "cardinality" => "one"}
                   })
                 end

    assert Repo.get!(Field, field.id).config["cardinality"] == "many"

    assert relation_targets(workspace.id, left.id, left_row.id, field.id) ==
             Enum.map(right_rows, & &1.id)
  end

  test "deleting relation rows and fields removes reciprocal edges" do
    {workspace, user, database, left} = create_table_fixture!("relation-lifecycle")

    right =
      Backend.Blocks.create_child!(Repo.get!(Block, database.id), user, %{
        type: :table,
        text: "Right"
      })

    left_row =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => left.id})

    right_row =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => right.id})

    {left_field, right_field} = create_two_way_fields!(workspace, user, left, right)

    set_cell!(workspace, user, left, left_row, left_field, [right_row.id])
    duplicate_id = Ecto.UUID.generate()

    Tables.duplicate_row!(workspace.id, user.id, duplicate_id, %{
      "tableId" => left.id,
      "sourceRowId" => left_row.id
    })

    assert relation_targets(workspace.id, left.id, duplicate_id, left_field.id) == [right_row.id]

    assert relation_targets(workspace.id, right.id, right_row.id, right_field.id) ==
             [left_row.id, duplicate_id]

    Tables.delete_row!(workspace.id, user.id, right_row.id, %{"tableId" => right.id})

    refute Enum.any?(relation_edges(), &(&1.target_row_id == right_row.id))
    refute Enum.any?(relation_edges(), &(&1.source_row_id == right_row.id))

    Tables.restore_row!(workspace.id, user.id, right_row.id, %{"tableId" => right.id})
    set_cell!(workspace, user, left, left_row, left_field, [right_row.id])
    Tables.delete_field!(workspace.id, user.id, left_field.id, %{"tableId" => left.id})

    refute Enum.any?(relation_edges(), &(&1.source_field_id in [left_field.id, right_field.id]))

    refute Map.has_key?(Repo.get!(Field, right_field.id).config, "twoWayFieldId")
  end

  test "relations and rollups stay consistent through deletes, restores and repeated writes" do
    {workspace, user, database, products} = create_table_fixture!("relation-consistency")

    sales =
      Backend.Blocks.create_child!(Repo.get!(Block, database.id), user, %{
        type: :table,
        text: "Sales"
      })

    product =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => products.id})

    [first, second] =
      for _ <- 1..2 do
        Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => sales.id})
      end

    {product_sales, sale_products} = create_two_way_fields!(workspace, user, products, sales)

    amount =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => sales.id,
        "name" => "Amount",
        "type" => "number",
        "rank" => "a3",
        "config" => %{"format" => "number", "precision" => 2}
      })

    set_cell!(workspace, user, sales, first, amount, "10")
    set_cell!(workspace, user, sales, second, amount, "20")

    rollup = fn name, aggregation ->
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => products.id,
        "name" => name,
        "type" => "rollup",
        "rank" => "b#{name}",
        "config" => %{
          "relationFieldId" => product_sales.id,
          "targetFieldId" => amount.id,
          "aggregation" => aggregation
        }
      })
    end

    sum = rollup.("Sum", "sum")
    count = rollup.("Count", "count_values")

    check = fn expected_targets, expected_sum, expected_count ->
      assert Enum.sort(relation_targets(workspace.id, products.id, product.id, product_sales.id)) ==
               Enum.sort(expected_targets)

      for target <- [first, second] do
        expected = if target.id in expected_targets, do: [product.id], else: []
        assert relation_targets(workspace.id, sales.id, target.id, sale_products.id) == expected
      end

      values = Tables.serialize_table(workspace.id, products.id).values
      assert_rollup!(values, product.id, sum.id, expected_sum)
      assert_rollup!(values, product.id, count.id, expected_count)
    end

    # Written twice, as a retried transaction would: the same edges, counted once.
    for _ <- 1..2,
        do: set_cell!(workspace, user, products, product, product_sales, [first.id, second.id])

    check.([first.id, second.id], "30", "2")

    for _ <- 1..2 do
      Tables.remove_relation!(workspace.id, user.id, %{
        "tableId" => products.id,
        "rowId" => product.id,
        "fieldId" => product_sales.id,
        "targetRowId" => second.id
      })
    end

    check.([first.id], "10", "1")

    for _ <- 1..2 do
      Tables.add_relation!(workspace.id, user.id, %{
        "tableId" => products.id,
        "rowId" => product.id,
        "fieldId" => product_sales.id,
        "targetRowId" => second.id
      })
    end

    check.([first.id, second.id], "30", "2")

    # A deleted row leaves the relation and the rollups; restoring it doesn't link it again.
    Tables.delete_row!(workspace.id, user.id, second.id, %{"tableId" => sales.id})
    check.([first.id], "10", "1")
    Tables.restore_row!(workspace.id, user.id, second.id, %{"tableId" => sales.id})
    check.([first.id], "10", "1")

    # A changed value of a related row reaches the rollups.
    set_cell!(workspace, user, sales, first, amount, "15")
    check.([first.id], "15", "1")
  end

  test "rollups compute every supported aggregation and update with dependencies" do
    {workspace, user, database, products} = create_table_fixture!("rollup-engine")

    sales =
      Backend.Blocks.create_child!(Repo.get!(Block, database.id), user, %{
        type: :table,
        text: "Sales"
      })

    product =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => products.id})

    empty_product =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => products.id})

    sale_rows =
      for _ <- 1..3 do
        Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => sales.id})
      end

    product_sales =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => products.id,
        "name" => "Sales",
        "type" => "relation",
        "rank" => "a2",
        "config" => %{"targetTableId" => sales.id, "cardinality" => "many"}
      })

    sale_product =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => sales.id,
        "name" => "Product",
        "type" => "relation",
        "rank" => "a2",
        "config" => %{"targetTableId" => products.id, "cardinality" => "one"}
      })

    Tables.update_field!(workspace.id, user.id, product_sales.id, %{
      "tableId" => products.id,
      "config" => %{
        "targetTableId" => sales.id,
        "cardinality" => "many",
        "twoWayFieldId" => sale_product.id
      }
    })

    amount =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => sales.id,
        "name" => "Amount",
        "type" => "number",
        "rank" => "a3",
        "config" => %{"format" => "number", "precision" => 2}
      })

    sold_at =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => sales.id,
        "name" => "Sold at",
        "type" => "datetime",
        "rank" => "a4",
        "config" => %{"dateFormat" => "iso", "includeTime" => false}
      })

    tags =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => sales.id,
        "name" => "Tags",
        "type" => "multi_select",
        "rank" => "a5",
        "config" => %{}
      })

    first_tag =
      Tables.create_field_option!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => sales.id,
        "fieldId" => tags.id,
        "name" => "Online",
        "color" => "blue",
        "rank" => "a1"
      })

    second_tag =
      Tables.create_field_option!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => sales.id,
        "fieldId" => tags.id,
        "name" => "Retail",
        "color" => "green",
        "rank" => "a2"
      })

    rollups =
      for {name, aggregation, target_field, rank} <- [
            {"Original", "show_original", amount, "a21"},
            {"Unique", "show_unique", amount, "a22"},
            {"Count", "count", nil, "a3"},
            {"Count values", "count_values", amount, "a4"},
            {"Count unique", "count_unique", amount, "a5"},
            {"Count empty", "count_empty", amount, "a51"},
            {"Count not empty", "count_not_empty", amount, "a52"},
            {"Percent empty", "percent_empty", amount, "a53"},
            {"Percent not empty", "percent_not_empty", amount, "a54"},
            {"Sum", "sum", amount, "a6"},
            {"Average", "avg", amount, "a7"},
            {"Median", "median", amount, "a71"},
            {"Minimum", "min", amount, "a8"},
            {"Maximum", "max", amount, "a9"},
            {"Range", "range", amount, "a91"},
            {"Earliest", "earliest", sold_at, "b1"},
            {"Latest", "latest", sold_at, "b2"},
            {"Date range", "date_range", sold_at, "b3"}
          ],
          into: %{} do
        config = %{
          "relationFieldId" => product_sales.id,
          "aggregation" => aggregation
        }

        config =
          if target_field, do: Map.put(config, "targetFieldId", target_field.id), else: config

        field =
          Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
            "tableId" => products.id,
            "name" => name,
            "type" => "rollup",
            "rank" => rank,
            "config" => config
          })

        {aggregation, field}
      end

    tag_rollups =
      for {key, aggregation, rank} <- [
            {"values", "count_values", "c1"},
            {"rows", "count_not_empty", "c2"},
            {"unique", "show_unique", "c3"}
          ],
          into: %{} do
        field =
          Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
            "tableId" => products.id,
            "name" => "Tag #{key}",
            "type" => "rollup",
            "rank" => rank,
            "config" => %{
              "relationFieldId" => product_sales.id,
              "targetFieldId" => tags.id,
              "aggregation" => aggregation
            }
          })

        {key, field}
      end

    original_dates =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => products.id,
        "name" => "Original dates",
        "type" => "rollup",
        "rank" => "c4",
        "config" => %{
          "relationFieldId" => product_sales.id,
          "targetFieldId" => sold_at.id,
          "aggregation" => "show_original"
        }
      })

    Enum.each(sale_rows, fn sale ->
      Tables.add_relation!(workspace.id, user.id, %{
        "tableId" => sales.id,
        "rowId" => sale.id,
        "fieldId" => sale_product.id,
        "targetRowId" => product.id
      })
    end)

    [first_sale, second_sale, third_sale] = sale_rows
    set_cell!(workspace, user, sales, first_sale, amount, "10")
    set_cell!(workspace, user, sales, second_sale, amount, "20")
    set_cell!(workspace, user, sales, third_sale, amount, "20.0")

    jan2 = DateTime.to_unix(~U[2026-01-02 00:00:00Z], :millisecond)
    mar4 = DateTime.to_unix(~U[2026-03-04 00:00:00Z], :millisecond)
    set_cell!(workspace, user, sales, first_sale, sold_at, jan2)
    set_cell!(workspace, user, sales, second_sale, sold_at, mar4)
    set_cell!(workspace, user, sales, first_sale, tags, [first_tag.id, second_tag.id])
    set_cell!(workspace, user, sales, second_sale, tags, [first_tag.id])

    values = Tables.serialize_table(workspace.id, products.id).values
    assert_rollup!(values, product.id, rollups["show_original"].id, ["10", "20", "20"])
    assert_rollup!(values, product.id, rollups["show_unique"].id, ["10", "20"])
    assert_rollup!(values, product.id, rollups["count_values"].id, "3")
    assert_rollup!(values, product.id, rollups["count_unique"].id, "2")
    assert_rollup!(values, product.id, rollups["count_empty"].id, "0")
    assert_rollup!(values, product.id, rollups["count_not_empty"].id, "3")
    assert_rollup!(values, product.id, rollups["percent_empty"].id, "0")
    assert_rollup!(values, product.id, rollups["percent_not_empty"].id, "1")
    assert_rollup!(values, product.id, rollups["median"].id, "20")
    assert_rollup!(values, product.id, rollups["range"].id, "10")

    assert_rollup!(values, product.id, rollups["date_range"].id, %{
      "start" => jan2,
      "end" => mar4
    })

    assert_rollup!(values, product.id, tag_rollups["values"].id, "3")
    assert_rollup!(values, product.id, tag_rollups["rows"].id, "2")

    assert_rollup!(values, product.id, tag_rollups["unique"].id, [
      first_tag.id,
      second_tag.id
    ])

    assert_rollup!(values, product.id, original_dates.id, [jan2, mar4])

    set_cell!(workspace, user, sales, third_sale, amount, nil)
    values = Tables.serialize_table(workspace.id, products.id).values

    assert_rollup!(values, product.id, rollups["count"].id, "3")
    assert_rollup!(values, product.id, rollups["count_values"].id, "2")
    assert_rollup!(values, product.id, rollups["count_unique"].id, "2")
    assert_rollup!(values, product.id, rollups["count_empty"].id, "1")
    assert_rollup!(values, product.id, rollups["count_not_empty"].id, "2")

    assert_rollup!(
      values,
      product.id,
      rollups["percent_empty"].id,
      "0.3333333333333333333333333333333333"
    )

    assert_rollup!(
      values,
      product.id,
      rollups["percent_not_empty"].id,
      "0.6666666666666666666666666666666667"
    )

    assert_rollup!(values, product.id, rollups["sum"].id, "30")
    assert_rollup!(values, product.id, rollups["avg"].id, "15")
    assert_rollup!(values, product.id, rollups["min"].id, "10")
    assert_rollup!(values, product.id, rollups["max"].id, "20")
    assert_rollup!(values, product.id, rollups["earliest"].id, jan2)
    assert_rollup!(values, product.id, rollups["latest"].id, mar4)
    assert_rollup!(values, empty_product.id, rollups["count"].id, "0")
    assert_rollup!(values, empty_product.id, rollups["sum"].id, nil)
    assert_rollup!(values, empty_product.id, rollups["show_original"].id, [])

    formatted_sum =
      Tables.update_field!(workspace.id, user.id, rollups["sum"].id, %{
        "tableId" => products.id,
        "config" =>
          rollups["sum"].config
          |> Map.put("format", "currency")
          |> Map.put("precision", 2)
          |> Map.put("currency", "EUR")
      })

    assert formatted_sum.config["format"] == "currency"
    assert formatted_sum.config["precision"] == 2
    assert formatted_sum.config["currency"] == "EUR"

    set_cell!(workspace, user, sales, second_sale, amount, "40")
    values = Tables.serialize_table(workspace.id, products.id).values
    assert_rollup!(values, product.id, rollups["sum"].id, "50")
    assert_rollup!(values, product.id, rollups["avg"].id, "25")

    Tables.remove_relation!(workspace.id, user.id, %{
      "tableId" => sales.id,
      "rowId" => third_sale.id,
      "fieldId" => sale_product.id,
      "targetRowId" => product.id
    })

    values = Tables.serialize_table(workspace.id, products.id).values
    assert_rollup!(values, product.id, rollups["count"].id, "2")
    assert_rollup!(values, product.id, rollups["sum"].id, "50")

    Tables.delete_row!(workspace.id, user.id, second_sale.id, %{"tableId" => sales.id})
    values = Tables.serialize_table(workspace.id, products.id).values
    assert_rollup!(values, product.id, rollups["count"].id, "1")
    assert_rollup!(values, product.id, rollups["sum"].id, "10")
  end

  test "a sale displays and updates its related product price" do
    {workspace, user, database, products} = create_table_fixture!("sales-product-price")

    sales =
      Backend.Blocks.create_child!(Repo.get!(Block, database.id), user, %{
        type: :table,
        text: "Sales"
      })

    product =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => products.id
      })

    sale =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => sales.id})

    price =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => products.id,
        "name" => "Price",
        "type" => "number",
        "rank" => "a2",
        "config" => %{"format" => "currency", "precision" => 2, "currency" => "EUR"}
      })

    product_relation =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => sales.id,
        "name" => "Product",
        "type" => "relation",
        "rank" => "a2",
        "config" => %{"targetTableId" => products.id, "cardinality" => "one"}
      })

    price_rollup =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => sales.id,
        "name" => "Price",
        "type" => "rollup",
        "rank" => "a3",
        "config" => %{
          "relationFieldId" => product_relation.id,
          "targetFieldId" => price.id,
          "aggregation" => "show_original"
        }
      })

    set_cell!(workspace, user, products, product, price, "100")

    assert_rollup!(
      Tables.serialize_table(workspace.id, sales.id).values,
      sale.id,
      price_rollup.id,
      []
    )

    Tables.add_relation!(workspace.id, user.id, %{
      "tableId" => sales.id,
      "rowId" => sale.id,
      "fieldId" => product_relation.id,
      "targetRowId" => product.id
    })

    values = Tables.serialize_table(workspace.id, sales.id).values
    assert relation_targets(workspace.id, sales.id, sale.id, product_relation.id) == [product.id]
    assert_rollup!(values, sale.id, price_rollup.id, ["100"])

    set_cell!(workspace, user, products, product, price, "125.50")

    assert_rollup!(
      Tables.serialize_table(workspace.id, sales.id).values,
      sale.id,
      price_rollup.id,
      ["125.5"]
    )
  end

  test "rollup configuration rejects fields outside the relation target" do
    {workspace, user, database, source} = create_table_fixture!("rollup-config")

    target =
      Backend.Blocks.create_child!(Repo.get!(Block, database.id), user, %{
        type: :table,
        text: "Target"
      })

    unrelated =
      Backend.Blocks.create_child!(Repo.get!(Block, database.id), user, %{
        type: :table,
        text: "Other"
      })

    relation =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => source.id,
        "name" => "Target",
        "type" => "relation",
        "rank" => "a2",
        "config" => %{"targetTableId" => target.id, "cardinality" => "many"}
      })

    wrong_field =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => unrelated.id,
        "name" => "Amount",
        "type" => "number",
        "rank" => "a2",
        "config" => %{"format" => "number", "precision" => 2}
      })

    text_field =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => target.id,
        "name" => "Notes",
        "type" => "text",
        "rank" => "a2",
        "config" => %{}
      })

    number_field =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => target.id,
        "name" => "Amount",
        "type" => "number",
        "rank" => "a3",
        "config" => %{"format" => "number", "precision" => 2}
      })

    assert_raise ArgumentError,
                 "rollup target field must belong to the relation target table",
                 fn ->
                   Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
                     "tableId" => source.id,
                     "name" => "Invalid rollup",
                     "type" => "rollup",
                     "rank" => "a3",
                     "config" => %{
                       "relationFieldId" => relation.id,
                       "targetFieldId" => wrong_field.id,
                       "aggregation" => "sum"
                     }
                   })
                 end

    assert_raise ArgumentError, "rollup aggregation median requires a number field", fn ->
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => source.id,
        "name" => "Invalid median",
        "type" => "rollup",
        "rank" => "a4",
        "config" => %{
          "relationFieldId" => relation.id,
          "targetFieldId" => text_field.id,
          "aggregation" => "median"
        }
      })
    end

    assert_raise ArgumentError, "rollup aggregation date_range requires a date field", fn ->
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => source.id,
        "name" => "Invalid date range",
        "type" => "rollup",
        "rank" => "a5",
        "config" => %{
          "relationFieldId" => relation.id,
          "targetFieldId" => number_field.id,
          "aggregation" => "date_range"
        }
      })
    end
  end

  test "the integrity audit reports cells of fields from another table" do
    {workspace, user, database, table} = create_table_fixture!("cell-ownership")

    other_table =
      Backend.Blocks.create_child!(Repo.get!(Block, database.id), user, %{
        type: :table,
        text: "Other"
      })

    other_field =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => other_table.id,
        "name" => "Checked",
        "type" => "boolean",
        "rank" => "a2",
        "config" => %{}
      })

    row =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => table.id})

    assert Backend.Tables.Integrity.audit(workspace.id) == []
    put_cell!(workspace.id, user.id, row.id, %{other_field | table_id: table.id}, true)

    assert [%{kind: :cell_field_mismatch, id: table_id, related_id: row_id}] =
             Backend.Tables.Integrity.audit(workspace.id)

    assert {table_id, row_id} == {table.id, row.id}
  end

  test "cell writes check that options belong to the field" do
    {workspace, user, _database, table} = create_table_fixture!("valid-cell-options")

    row =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => table.id})

    text_field =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => "Text",
        "type" => "text",
        "rank" => "a2",
        "config" => %{}
      })

    select_field =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => "Status",
        "type" => "select",
        "rank" => "a3",
        "config" => %{}
      })

    option =
      Tables.create_field_option!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "fieldId" => select_field.id,
        "name" => "Ready",
        "rank" => "a1"
      })

    Tables.set_cell!(workspace.id, user.id, %{
      "tableId" => table.id,
      "rowId" => row.id,
      "fieldId" => text_field.id,
      "value" => "valid"
    })

    Tables.set_cell!(workspace.id, user.id, %{
      "tableId" => table.id,
      "rowId" => row.id,
      "fieldId" => select_field.id,
      "value" => option.id
    })

    assert_raise Ecto.NoResultsError, fn ->
      Tables.set_cell!(workspace.id, user.id, %{
        "tableId" => table.id,
        "rowId" => row.id,
        "fieldId" => select_field.id,
        "value" => Ecto.UUID.generate()
      })
    end

    assert cell_value(row.id, text_field.id) == "valid"
    assert cell_value(row.id, select_field.id) == option.id
    assert Backend.Tables.Integrity.audit(workspace.id) == []
  end

  test "system fields derive immutable row metadata and allocate monotonic unique IDs" do
    {workspace, user, database, table} = create_table_fixture!("system-fields")

    created_time = Repo.get_by!(Field, table_id: table.id, type: :created_time, alive: true)
    created_by = Repo.get_by!(Field, table_id: table.id, type: :created_by, alive: true)
    edited_time = Repo.get_by!(Field, table_id: table.id, type: :last_edited_time, alive: true)
    unique_id = Repo.get_by!(Field, table_id: table.id, type: :unique_id, alive: true)

    assert Repo.aggregate(
             from(field in Field,
               where:
                 field.table_id == ^table.id and field.alive == true and
                   field.type in [
                     :title,
                     :created_time,
                     :created_by,
                     :last_edited_time,
                     :unique_id
                   ]
             ),
             :count
           ) == 5

    Tables.ensure_required_fields!(workspace.id, user.id, table.id)

    assert Repo.aggregate(
             from(field in Field,
               where:
                 field.table_id == ^table.id and field.alive == true and
                   field.type in [
                     :title,
                     :created_time,
                     :created_by,
                     :last_edited_time,
                     :unique_id
                   ]
             ),
             :count
           ) == 5

    Tables.update_field!(workspace.id, user.id, unique_id.id, %{
      "tableId" => table.id,
      "config" => %{"prefix" => "TASK"}
    })

    first =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => table.id})

    second =
      Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => table.id})

    duplicate_id = Ecto.UUID.generate()

    Tables.duplicate_row!(workspace.id, user.id, duplicate_id, %{
      "tableId" => table.id,
      "sourceRowId" => first.id
    })

    unique_numbers =
      Repo.all(
        from row in Row,
          where: row.table_id == ^table.id,
          order_by: row.number,
          select: {row.id, row.number}
      )

    assert unique_numbers == [{first.id, 1}, {second.id, 2}, {duplicate_id, 3}]

    synced = Tables.serialize_table(workspace.id, table.id)
    values = Map.new(synced.values, &{{&1.rowId, &1.fieldId}, &1})
    fields = Map.new(synced.fields, &{&1.id, &1})

    assert fields[created_time.id].system == true
    assert fields[created_time.id].defaultVisible == false
    assert fields[unique_id.id].system == true
    assert fields[unique_id.id].defaultVisible == false
    assert fields[Repo.get_by!(Field, table_id: table.id, type: :title).id].defaultVisible == true
    assert values[{first.id, created_by.id}].value == user.id
    assert values[{first.id, unique_id.id}].value == %{prefix: "TASK", number: "1"}
    assert values[{second.id, unique_id.id}].value == %{prefix: "TASK", number: "2"}
    assert values[{duplicate_id, unique_id.id}].value == %{prefix: "TASK", number: "3"}
    assert values[{first.id, created_time.id}].value == DateTime.to_iso8601(first.inserted_at)
    assert values[{first.id, edited_time.id}].value == DateTime.to_iso8601(first.updated_at)
    assert synced.actors == [%{id: user.id, name: user.name, avatar: user.avatar}]

    notes =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => "Notes",
        "type" => "text",
        "rank" => "a6",
        "config" => %{}
      })

    Tables.set_cell!(workspace.id, user.id, %{
      "tableId" => table.id,
      "rowId" => first.id,
      "fieldId" => notes.id,
      "value" => "changed"
    })

    changed_row = Repo.get!(Row, first.id)
    changed_sync = Tables.serialize_table(workspace.id, table.id)
    changed_values = Map.new(changed_sync.values, &{{&1.rowId, &1.fieldId}, &1})

    assert changed_values[{first.id, created_time.id}].value ==
             DateTime.to_iso8601(first.inserted_at)

    assert changed_values[{first.id, edited_time.id}].value ==
             DateTime.to_iso8601(changed_row.updated_at)

    assert changed_values[{first.id, edited_time.id}].updatedBy == user.id

    Tables.delete_row!(workspace.id, user.id, second.id, %{"tableId" => table.id})
    Tables.restore_row!(workspace.id, user.id, second.id, %{"tableId" => table.id})
    assert Repo.get!(Row, second.id).number == 2

    assert_raise ArgumentError, "system fields cannot be deleted", fn ->
      Tables.delete_field!(workspace.id, user.id, unique_id.id, %{"tableId" => table.id})
    end

    assert_raise ArgumentError, "system field values are generated and cannot be written", fn ->
      Tables.set_cell!(workspace.id, user.id, %{
        "tableId" => table.id,
        "rowId" => first.id,
        "fieldId" => created_time.id,
        "value" => "2026-01-01T00:00:00Z"
      })
    end

    assert_raise ArgumentError, "system fields are created automatically", fn ->
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => "Another ID",
        "type" => "unique_id",
        "rank" => "a7",
        "config" => %{"prefix" => "OTHER"}
      })
    end

    target =
      Backend.Blocks.create_child!(Repo.get!(Block, database.id), user, %{
        type: :table,
        text: "Target"
      })

    target_unique_id = Repo.get_by!(Field, table_id: target.id, type: :unique_id, alive: true)

    Tables.update_field!(workspace.id, user.id, target_unique_id.id, %{
      "tableId" => target.id,
      "config" => %{"prefix" => "TARGET"}
    })

    Tables.move_row!(workspace.id, user.id, first.id, %{
      "sourceTableId" => table.id,
      "targetTableId" => target.id
    })

    assert %Row{table_id: target_id, number: 1} = Repo.get!(Row, first.id)
    assert target_id == target.id
  end

  test "table view field visibility is validated and persisted per view" do
    {workspace, user, database, table} = create_table_fixture!("field-visibility")
    title = Repo.get_by!(Field, table_id: table.id, type: :title, alive: true)
    view = create_table_view!(user, database, table)

    Tables.set_view_field_visibility!(workspace.id, user.id, view.id, %{
      "tableId" => table.id,
      "fieldId" => title.id,
      "visible" => false
    })

    assert Repo.get!(Block, view.id).properties["fieldVisibility"] == %{title.id => false}

    assert_raise ArgumentError, "visible must be a boolean", fn ->
      Tables.set_view_field_visibility!(workspace.id, user.id, view.id, %{
        "tableId" => table.id,
        "fieldId" => title.id,
        "visible" => "false"
      })
    end
  end

  test "table views keep independent field orders and preserve hidden field positions" do
    {workspace, user, database, table} = create_table_fixture!("view-field-order")
    title = Repo.get_by!(Field, table_id: table.id, type: :title, alive: true)

    alpha =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => "Alpha",
        "type" => "text",
        "rank" => "a00000002",
        "config" => %{}
      })

    beta =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => "Beta",
        "type" => "text",
        "rank" => "a00000003",
        "config" => %{}
      })

    view = create_table_view!(user, database, table)
    other_view = create_table_view!(user, database, table)
    canonical_ids = Enum.map(Tables.serialize_table(workspace.id, table.id).fields, & &1.id)

    Tables.reorder_view_field!(workspace.id, user.id, view.id, %{
      "tableId" => table.id,
      "fieldId" => beta.id,
      "beforeFieldId" => alpha.id
    })

    view_ids = Enum.map(Tables.serialize_table(workspace.id, table.id, view.id).fields, & &1.id)

    assert Enum.find_index(view_ids, &(&1 == beta.id)) <
             Enum.find_index(view_ids, &(&1 == alpha.id))

    assert Enum.map(Tables.serialize_table(workspace.id, table.id, other_view.id).fields, & &1.id) ==
             canonical_ids

    Tables.set_view_field_visibility!(workspace.id, user.id, view.id, %{
      "tableId" => table.id,
      "fieldId" => beta.id,
      "visible" => false
    })

    field_order_before = Repo.get!(Block, view.id).properties["fieldOrder"]

    Tables.reorder_view_field!(workspace.id, user.id, view.id, %{
      "tableId" => table.id,
      "fieldId" => alpha.id,
      "beforeFieldId" => title.id
    })

    reordered_view = Repo.get!(Block, view.id)
    assert beta.id in reordered_view.properties["fieldOrder"]
    assert reordered_view.properties["fieldVisibility"][beta.id] == false
    assert MapSet.new(reordered_view.properties["fieldOrder"]) == MapSet.new(field_order_before)

    gamma =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => "Gamma",
        "type" => "text",
        "rank" => "a00000004",
        "config" => %{}
      })

    assert List.last(Tables.serialize_table(workspace.id, table.id, view.id).fields).id ==
             gamma.id

    {_other_workspace, _other_user, _other_database, other_table} =
      create_table_fixture!("view-field-order-foreign")

    foreign_field = Repo.get_by!(Field, table_id: other_table.id, type: :title, alive: true)

    assert_raise Ecto.NoResultsError, fn ->
      Tables.reorder_view_field!(workspace.id, user.id, view.id, %{
        "tableId" => table.id,
        "fieldId" => alpha.id,
        "beforeFieldId" => foreign_field.id
      })
    end
  end

  defp insert_block!(workspace, user, type, title, parent_id \\ nil) do
    team = Backend.Permissions.ensure_bootstrapped!(workspace)

    Repo.insert!(
      Block.system_changeset(
        %Block{},
        Map.merge(Backend.TextCrdt.put_plain_text(title), %{
          workspace_id: workspace.id,
          space_id: team.id,
          type: type,
          alive: true,
          parent_id: parent_id,
          children: [],
          properties: %{},
          created_by: user.id,
          updated_by: user.id
        })
      )
    )
  end

  test "a row deleted or moved leaves no link to it in one-way relations" do
    {workspace, user, database, left} = create_table_fixture!("one-way-cleanup")
    Tables.ensure_required_fields!(workspace.id, user.id, left.id)

    right =
      Backend.Blocks.create_child!(Repo.get!(Block, database.id), user, %{
        type: :table,
        text: "Right"
      })

    Tables.ensure_required_fields!(workspace.id, user.id, right.id)
    field = create_relation_field!(workspace, user, left, right, "Right", "many")
    source = insert_row!(workspace, left.id, user)
    [kept, deleted] = for _ <- 1..2, do: insert_row!(workspace, right.id, user)
    set_cell!(workspace, user, left, source, field, [kept.id, deleted.id])

    Tables.delete_row!(workspace.id, user.id, deleted.id, %{"tableId" => right.id})
    assert cell_value(source.id, field.id) == [kept.id]

    other =
      Backend.Blocks.create_child!(Repo.get!(Block, database.id), user, %{
        type: :table,
        text: "Other"
      })

    Tables.ensure_required_fields!(workspace.id, user.id, other.id)

    Tables.move_row!(workspace.id, user.id, kept.id, %{
      "sourceTableId" => right.id,
      "targetTableId" => other.id
    })

    refute cell_value(source.id, field.id)
    refute Map.has_key?(Repo.get!(Row, source.id).cell_edits, field.id)
  end

  test "a run of row writes keeps the order of its tables" do
    {workspace, user, database, left} = create_table_fixture!("batch-order")
    Tables.ensure_required_fields!(workspace.id, user.id, left.id)

    right =
      Backend.Blocks.create_child!(Repo.get!(Block, database.id), user, %{
        type: :table,
        text: "Right"
      })

    Tables.ensure_required_fields!(workspace.id, user.id, right.id)
    field = create_relation_field!(workspace, user, left, right, "Right", "many")
    amount = insert_field!(workspace, right.id, user, "Amount", :number, "b1")
    source = insert_row!(workspace, left.id, user)
    target_id = Ecto.UUID.generate()

    Repo.transaction(fn ->
      Tables.tracking_writes(fn ->
        Tables.apply_row_batch!(workspace.id, user.id, [
          %{
            "command" => "createTableRow",
            "pointer" => %{"id" => target_id},
            "args" => %{"tableId" => right.id}
          },
          %{
            "command" => "setTableCell",
            "args" => %{
              "tableId" => right.id,
              "rowId" => target_id,
              "fieldId" => amount.id,
              "value" => "1.25"
            }
          },
          %{
            "command" => "setTableCell",
            "args" => %{
              "tableId" => left.id,
              "rowId" => source.id,
              "fieldId" => field.id,
              "value" => [target_id]
            }
          }
        ])
      end)
    end)

    assert cell_value(source.id, field.id) == [target_id]
    # A number, as a later write stores it.
    assert cell_value(target_id, amount.id) == Decimal.new("1.25")
  end

  test "a row's page is deleted or moved only with its row" do
    {workspace, user, _database, table} = create_table_fixture!("row-page-kept")
    Tables.ensure_required_fields!(workspace.id, user.id, table.id)
    row = insert_row!(workspace, table.id, user)

    assert_raise ArgumentError, ~r/with its row/, fn ->
      Repo.transaction(fn ->
        Repo.get!(Block, row.id) |> Block.changeset(%{alive: false}) |> Repo.update!()
        Tables.touch_for_block_changes!(workspace.id, user.id, [row.id])
      end)
    end
  end

  test "a filter matching any of several values stays within the conditions around it" do
    {workspace, user, database, left} = create_table_fixture!("contains-any")
    Tables.ensure_required_fields!(workspace.id, user.id, left.id)

    right =
      Backend.Blocks.create_child!(Repo.get!(Block, database.id), user, %{
        type: :table,
        text: "Right"
      })

    Tables.ensure_required_fields!(workspace.id, user.id, right.id)
    field = create_relation_field!(workspace, user, left, right, "Right", "many")
    checked = insert_field!(workspace, left.id, user, "Checked", :boolean, "b1")
    [a, b] = for _ <- 1..2, do: insert_row!(workspace, right.id, user)
    [yes, no] = for _ <- 1..2, do: insert_row!(workspace, left.id, user)
    set_cell!(workspace, user, left, yes, checked, true)
    set_cell!(workspace, user, left, no, checked, false)
    for row <- [yes, no], do: set_cell!(workspace, user, left, row, field, [b.id])

    result =
      Backend.Tables.RowQuery.query(workspace.id, Repo.get!(Block, left.id), nil, user, %{
        "filter" => %{
          "operator" => "and",
          "conditions" => [
            %{"fieldId" => checked.id, "operator" => "equals", "value" => true},
            %{"fieldId" => field.id, "operator" => "contains_any", "value" => [a.id, b.id]}
          ]
        }
      })

    assert Enum.map(result.rows, & &1.id) == [yes.id]
  end

  defp set_cell!(workspace, user, table, row, field, value) do
    Tables.set_cell!(workspace.id, user.id, %{
      "tableId" => table.id,
      "rowId" => row.id,
      "fieldId" => field.id,
      "value" => value
    })
  end

  defp create_two_way_fields!(workspace, user, left, right) do
    left_field = create_relation_field!(workspace, user, left, right, "Right", "many")
    right_field = create_relation_field!(workspace, user, right, left, "Left", "many")

    left_field =
      Tables.update_field!(workspace.id, user.id, left_field.id, %{
        "tableId" => left.id,
        "config" => %{
          "targetTableId" => right.id,
          "cardinality" => "many",
          "twoWayFieldId" => right_field.id
        }
      })

    {left_field, Repo.get!(Field, right_field.id)}
  end

  defp create_relation_field!(workspace, user, source, target, name, cardinality) do
    Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
      "tableId" => source.id,
      "name" => name,
      "type" => "relation",
      "rank" => "a2",
      "config" => %{"targetTableId" => target.id, "cardinality" => cardinality}
    })
  end

  defp assert_relation_pair!(workspace_id, left_field, right_field, left_row_id, right_row_id) do
    assert relation_targets(workspace_id, left_field.table_id, left_row_id, left_field.id) == [
             right_row_id
           ]

    assert relation_targets(workspace_id, right_field.table_id, right_row_id, right_field.id) == [
             left_row_id
           ]
  end

  defp relation_targets(_workspace_id, table_id, row_id, field_id) do
    for edge <- relation_edges(),
        edge.source_table_id == table_id and edge.source_row_id == row_id and
          edge.source_field_id == field_id,
        do: edge.target_row_id
  end

  defp assert_rollup!(values, row_id, field_id, expected) do
    assert %{type: :rollup, value: %{value: ^expected}} =
             Enum.find(values, &(&1.rowId == row_id and &1.fieldId == field_id))
  end

  test "writes to fields affect the tables rolling them up and two-way relations' targets" do
    {workspace, user, database, table} = create_table_fixture!("affected")
    plain = insert_field!(workspace, table.id, user, "Plain", :text, "b")
    rolled = insert_field!(workspace, table.id, user, "Rolled", :number, "c")

    source =
      Backend.Blocks.create_child!(Repo.get!(Block, database.id), user, %{
        type: :table,
        text: "Source"
      })

    relation =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => source.id,
        "name" => "Target",
        "type" => "relation",
        "rank" => "a2",
        "config" => %{"targetTableId" => table.id, "cardinality" => "many"}
      })

    Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
      "tableId" => source.id,
      "name" => "Sum",
      "type" => "rollup",
      "rank" => "a3",
      "config" => %{
        "relationFieldId" => relation.id,
        "targetFieldId" => rolled.id,
        "aggregation" => "sum"
      }
    })

    other =
      Backend.Blocks.create_child!(Repo.get!(Block, database.id), user, %{
        type: :table,
        text: "Other"
      })

    {left, _right} = create_two_way_fields!(workspace, user, table, other)

    affected = fn fields ->
      workspace.id |> Tables.relation_affected_table_ids(fields) |> Enum.uniq() |> Enum.sort()
    end

    assert affected.([{table.id, plain.id}]) == [table.id]
    assert affected.([{table.id, rolled.id}]) == Enum.sort([table.id, source.id])
    assert affected.([{table.id, left.id}]) == Enum.sort([table.id, other.id])

    assert affected.([{table.id, plain.id}, {table.id, rolled.id}, {table.id, left.id}]) ==
             Enum.sort([table.id, source.id, other.id])
  end

  test "cells of a row created in the same transaction keep to its table, its life and its links" do
    {workspace, user, database, table} = create_table_fixture!("created")
    note = insert_field!(workspace, table.id, user, "Note", :text, "b")

    other =
      Backend.Blocks.create_child!(Repo.get!(Block, database.id), user, %{
        type: :table,
        text: "Other"
      })

    elsewhere = insert_field!(workspace, other.id, user, "Elsewhere", :text, "b")
    link = create_relation_field!(workspace, user, table, other, "Link", "many")
    target = insert_row!(workspace, other.id, user)

    op = fn command, pointer, args ->
      %{
        "command" => command,
        "pointer" => Map.put(pointer, "workspaceId", workspace.id),
        "path" => [],
        "args" => args
      }
    end

    create = fn row_id ->
      op.("createTableRow", %{"table" => "block", "id" => row_id}, %{"tableId" => table.id})
    end

    cell = fn table_id, row_id, field, value ->
      op.("setTableCell", %{"table" => "table_cell", "id" => "#{row_id}:#{field.id}"}, %{
        "tableId" => table_id,
        "rowId" => row_id,
        "fieldId" => field.id,
        "value" => value
      })
    end

    delete = fn row_id ->
      op.("deleteTableRow", %{"table" => "block", "id" => row_id}, %{"tableId" => table.id})
    end

    submit = &Backend.PageWrites.submit(user, workspace.id, &1, "test")

    # Another table's field on the new row.
    row = Ecto.UUID.generate()

    assert_raise Ecto.NoResultsError, fn ->
      submit.([create.(row), cell.(other.id, row, elsewhere, "x")])
    end

    # A cell of the row once it's deleted.
    row = Ecto.UUID.generate()

    assert_raise Ecto.NoResultsError, fn ->
      submit.([create.(row), delete.(row), cell.(table.id, row, note, "x")])
    end

    # A link set, then cleared.
    row = Ecto.UUID.generate()

    assert {:ok, _} =
             submit.([
               create.(row),
               cell.(table.id, row, link, [target.id]),
               cell.(table.id, row, link, [])
             ])

    assert relation_targets(workspace.id, table.id, row, link.id) == []
  end

  test "a cell written after its field changes in the same transaction sees the change" do
    {workspace, user, _database, table} = create_table_fixture!("definitions")
    field = insert_field!(workspace, table.id, user, "Note", :text, "b")
    row = insert_row!(workspace, table.id, user)

    op = fn command, pointer, args ->
      %{
        "command" => command,
        "pointer" => Map.put(pointer, "workspaceId", workspace.id),
        "path" => [],
        "args" => args
      }
    end

    cell = fn value ->
      op.("setTableCell", %{"table" => "table_cell", "id" => "#{row.id}:#{field.id}"}, %{
        "tableId" => table.id,
        "rowId" => row.id,
        "fieldId" => field.id,
        "value" => value
      })
    end

    delete =
      op.("deleteTableField", %{"table" => "table_field", "id" => field.id}, %{
        "tableId" => table.id
      })

    # The field was looked up for the first cell; it's deleted before the second.
    assert_raise Ecto.NoResultsError, fn ->
      Backend.PageWrites.submit(user, workspace.id, [cell.("a"), delete, cell.("b")], "test")
    end

    assert {:ok, _} = Backend.PageWrites.submit(user, workspace.id, [cell.("a")], "test")
  end

  test "disabling row pages permanently deletes row pages, keeps pageless CRUD working, and lazily materializes on re-enable" do
    {workspace, user, _root, table} = create_table_fixture!("optional-row-pages")
    title_field = Repo.get_by!(Field, table_id: table.id, type: :title, alive: true)

    note_field =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => "Note",
        "type" => "text",
        "rank" => "b1",
        "config" => %{}
      })

    row1 = insert_row!(workspace, table.id, user)
    row2 = insert_row!(workspace, table.id, user)
    set_cell!(workspace, user, table, row1, title_field, "First")
    set_cell!(workspace, user, table, row1, note_field, "Keep me")
    set_cell!(workspace, user, table, row2, title_field, "Second")

    # Add page body content inside row 1's page.
    body_block =
      Backend.Blocks.create_child!(Repo.get!(Block, row1.id), user, %{
        type: :text,
        text: "Body paragraph"
      })

    assert %{pageCount: 2, pagesWithContentCount: 1} =
             Tables.row_page_stats(workspace.id, table.id)

    # Disabling row pages permanently deletes row pages and their descendant blocks.
    disabled = Tables.set_pages_enabled!(workspace.id, user.id, table.id, false)
    refute Tables.pages_enabled?(disabled)
    assert %{pageCount: 0, pagesWithContentCount: 0} =
             Tables.row_page_stats(workspace.id, table.id)

    assert Repo.get(Block, row1.id) == nil
    assert Repo.get(Block, body_block.id) == nil
    assert Repo.get(Block, row2.id) == nil

    # Rows and their properties remain intact and pass integrity checks.
    assert Backend.Tables.Integrity.audit(workspace.id) == []
    assert {:error, :not_found} = Backend.PageSync.load(user, row1.id)
    assert Repo.get(Block, row1.id) == nil

    {:ok, queried} = Tables.query_rows_for_user(disabled, %{}, user)
    assert Enum.map(queried.rows, & &1.text) == ["First", "Second"]
    assert Enum.any?(queried.values, &(&1.rowId == row1.id and &1.value == "Keep me"))

    # Creating, editing, duplicating, soft-deleting, restoring, and permanently deleting pageless rows.
    row3_id = Ecto.UUID.generate()
    _row3 = Tables.create_row!(workspace.id, user.id, row3_id, %{"tableId" => table.id})
    assert Repo.get(Block, row3_id) == nil

    assert {:ok, _} =
             Backend.PageWrites.submit(
               user,
               workspace.id,
               [
                 %{
                   "command" => "setTableCell",
                   "pointer" => %{
                     "table" => "table_cell",
                     "id" => "#{row3_id}:#{title_field.id}",
                     "workspaceId" => workspace.id
                   },
                   "path" => [],
                   "args" => %{
                     "tableId" => table.id,
                     "rowId" => row3_id,
                     "fieldId" => title_field.id,
                     "value" => "Third"
                   }
                 }
               ],
               "test"
             )

    # A guest without edit_content on the table is forbidden from editing a pageless row.
    {:ok, {guest, _}} =
      Backend.Accounts.register_workspace_user(workspace, %{
        name: "Viewer Guest",
        email: "pageless-viewer@example.local",
        password: "very-secure-password",
        account_type: "guest"
      })

    assert {:error, {:forbidden, _}} =
             Backend.PageWrites.submit(
               guest,
               workspace.id,
               [
                 %{
                   "command" => "setTableCell",
                   "pointer" => %{
                     "table" => "table_cell",
                     "id" => "#{row3_id}:#{title_field.id}",
                     "workspaceId" => workspace.id
                   },
                   "path" => [],
                   "args" => %{
                     "tableId" => table.id,
                     "rowId" => row3_id,
                     "fieldId" => title_field.id,
                     "value" => "Hacked"
                   }
                 }
               ],
               "test"
             )

    dup_id = Ecto.UUID.generate()

    Tables.duplicate_row!(workspace.id, user.id, dup_id, %{
      "tableId" => table.id,
      "sourceRowId" => row3_id
    })

    assert Repo.get(Block, dup_id) == nil
    Tables.delete_row!(workspace.id, user.id, dup_id, %{"tableId" => table.id})
    Tables.restore_row!(workspace.id, user.id, dup_id, %{"tableId" => table.id})
    Tables.delete_row!(workspace.id, user.id, dup_id, %{"tableId" => table.id})
    Tables.permanently_delete_row!(workspace.id, user.id, dup_id, %{"tableId" => table.id})
    assert Repo.get(Backend.Tables.Row, dup_id) == nil
    assert Backend.Tables.Integrity.audit(workspace.id) == []

    # Re-enabling pages is instant (no backfill) and lazily creates a row's page on first open.
    reenabled = Tables.set_pages_enabled!(workspace.id, user.id, table.id, true)
    assert Tables.pages_enabled?(reenabled)
    assert Repo.get(Block, row3_id) == nil
    assert Backend.Tables.Integrity.audit(workspace.id) == []

    assert {:ok, loaded} = Backend.PageSync.load(user, row3_id)
    assert loaded.pageId == row3_id
    page3 = Repo.get!(Block, row3_id)
    assert page3.table_row == true
    assert page3.text == "Third"

    # New rows created after re-enabling get backing pages immediately.
    row4_id = Ecto.UUID.generate()
    Tables.create_row!(workspace.id, user.id, row4_id, %{"tableId" => table.id})
    assert Repo.get!(Block, row4_id).table_row == true
    assert Backend.Tables.Integrity.audit(workspace.id) == []
  end

  defp create_table_fixture!(suffix) do
    workspace = workspace_fixture!("Tables #{suffix}")

    user =
      workspace_user_fixture!(workspace, %{
        email: "tables-#{suffix}@example.local",
        name: "Tables #{suffix}",
        account_type: "owner"
      })

    root = Backend.Blocks.create_root_page!(workspace, user, "Root")

    table =
      Backend.Blocks.create_child!(Repo.get!(Block, root.id), user, %{
        type: :table,
        text: "Table"
      })

    {workspace, user, root, table}
  end

  defp create_table_view!(user, _parent, table) do
    Backend.Blocks.create_child!(Repo.get!(Block, table.id), user, %{
      type: :table_view,
      text: "View",
      properties: %{"tableBlockId" => table.id}
    })
  end

  defp insert_field!(workspace, table_id, user, name, type, rank) do
    Repo.insert!(
      Field.changeset(%Field{}, %{
        workspace_id: workspace.id,
        table_id: table_id,
        name: name,
        type: type,
        config: %{},
        rank: rank,
        created_by: user.id,
        updated_by: user.id
      })
    )
  end

  defp insert_row!(workspace, table_id, user) do
    Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{"tableId" => table_id})
  end
end
