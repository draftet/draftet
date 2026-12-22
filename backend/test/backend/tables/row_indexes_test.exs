defmodule Backend.Tables.RowIndexesTest do
  use Backend.DataCase

  alias Backend.{Accounts, Blocks, Repo, Tables}
  alias Backend.Blocks.Block
  alias Backend.Tables.{RowIndexes, RowQuery, RowValues}

  setup do
    {:ok, {user, workspace, _identity, root}} =
      Accounts.register_workspace(%{
        name: "Indexes",
        email: "row-indexes@example.local",
        password: "very-secure-password",
        workspace_name: "Indexes"
      })

    {:ok, {other, _identity}} =
      Accounts.register_workspace_user(workspace, %{
        name: "Other",
        email: "row-indexes-other@example.local",
        password: "very-secure-password",
        account_type: "member"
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

    system =
      Repo.all(
        from field in Backend.Tables.Field,
          where:
            field.table_id == ^table.id and
              field.type in [:title, :created_time, :last_edited_time, :created_by]
      )
      |> Map.new(&{&1.type, &1})

    fields = %{
      title: system.title,
      created_time: system.created_time,
      last_edited_time: system.last_edited_time,
      created_by: system.created_by,
      score: create.("Score", "number", %{}),
      due: create.("Due", "datetime", %{}),
      meeting: create.("Meeting", "datetime", %{"includeTime" => true}),
      done: create.("Done", "boolean", %{}),
      priority: create.("Priority", "select", %{}),
      tags: create.("Tags", "multi_select", %{}),
      owner: create.("Owner", "person", %{}),
      notes: create.("Notes", "text", %{})
    }

    options = fn field, count ->
      for index <- 1..count do
        Tables.create_field_option!(workspace.id, user.id, Ecto.UUID.generate(), %{
          "tableId" => table.id,
          "fieldId" => field.id,
          "name" => "Option #{index}",
          "rank" => "a#{index}"
        }).id
      end
    end

    priorities = options.(fields.priority, 3)
    tags = options.(fields.tags, 3)
    ctx = %{workspace: workspace, user: user, table: table, fields: fields}

    # The last two are one apart, but the same as floats.
    numbers =
      ["1", "-2.5", "10", "2", "0", "1", "100.25", "-1000000", "0.001"] ++
        ["9007199254740993", "9007199254740992"]

    dates =
      ~w(2026-01-01 2025-12-31 2026-03-15 2026-01-02 1969-07-20)
      |> Enum.map(&(Date.from_iso8601!(&1) |> DateTime.new!(~T[00:00:00], "Etc/UTC") |> DateTime.to_unix(:millisecond)))

    times =
      ~w(2026-01-01T10:30:00Z 2025-12-31T23:59:59Z 2026-01-01T00:00:00Z 2026-01-01T10:30:00.250Z)
      |> Enum.map(fn iso ->
        {:ok, dt, 0} = DateTime.from_iso8601(iso)
        DateTime.to_unix(dt, :millisecond)
      end)

    # Case, accents and punctuation, as text sorts by language rules.
    # Two share their first 200 characters, which is what text sorts by.
    long = String.duplicate("x", 200)

    titles =
      ["apple", "Banana", "Émile", "emil", "zebra", "a-b", "ab", "", "Zoë", "émile"] ++
        [long <> "b", long <> "a"]

    rows =
      for index <- 0..59 do
        row =
          Tables.create_row!(workspace.id, user.id, Ecto.UUID.generate(), %{
            "tableId" => table.id
          })

        set = fn key, value -> set!(ctx, row.id, key, value) end

        if rem(index, 5) != 0, do: set.(:score, Enum.at(numbers, rem(index, length(numbers))))
        if rem(index, 6) != 0, do: set.(:due, Enum.at(dates, rem(index, 5)))
        if rem(index, 4) != 0, do: set.(:meeting, Enum.at(times, rem(index, 4)))
        if rem(index, 3) != 0, do: set.(:done, rem(index, 2) == 0)
        if rem(index, 4) != 1, do: set.(:priority, Enum.at(priorities, rem(index, 3)))

        if rem(index, 3) != 1,
          do: set.(:tags, Enum.at([[hd(tags)], tl(tags), tags, []], rem(index, 4)))

        if rem(index, 2) == 0,
          do: set.(:owner, Enum.at([[user.id], [other.id], [user.id, other.id]], rem(index, 3)))

        if rem(index, 7) != 3, do: set.(:notes, Enum.at(titles, rem(index * 5, 12)))

        Repo.update_all(from(block in Block, where: block.id == ^row.id),
          set: [text: Enum.at(titles, rem(index, 12))]
        )

        row
      end

    Map.merge(ctx, %{other: other, priorities: priorities, tags: tags, rows: rows})
  end

  test "queries an index serves return the generic query's rows, page by page", ctx do
    [high, mid, _low] = ctx.priorities
    [red | _] = ctx.tags

    queries = [
      # Matched, then sorted.
      {[:priority, :score], %{"filter" => cond(ctx, :priority, "equals", high)},
       order(ctx, score: "asc")},
      {[:priority, {:score, :desc}], %{"filter" => cond(ctx, :priority, "equals", mid)},
       order(ctx, score: "desc")},
      # Bounds on the sorted field, descending.
      {[:priority, {:score, :desc}],
       %{
         "filter" =>
           all([
             cond(ctx, :priority, "equals", high),
             cond(ctx, :score, "greater_than_or_equal", "1"),
             cond(ctx, :score, "less_than", "100.25")
           ])
       }, order(ctx, score: "desc")},
      {[:done, :meeting],
       %{
         "filter" =>
           all([
             cond(ctx, :done, "equals", false),
             cond(ctx, :meeting, "between", ["2026-01-01T00:00:00Z", "2026-01-01T10:30:00Z"])
           ])
       }, order(ctx, meeting: "asc")},
      {[:owner, :due], %{"filter" => cond(ctx, :owner, "contains", ctx.user.id)},
       order(ctx, due: "asc")},
      {[:tags, {:due, :desc}],
       %{
         "filter" =>
           all([cond(ctx, :tags, "contains", red), cond(ctx, :due, "less_than", "2026-03-15")])
       }, order(ctx, due: "desc")},
      # Several sorts, a descending checkbox.
      {[:priority, {:done, :desc}, {:score, :desc}],
       %{"filter" => cond(ctx, :priority, "equals", high)},
       order(ctx, done: "desc", score: "desc")},
      # Nothing matched: the whole table, sorted.
      {[:due, :score], %{}, order(ctx, due: "asc", score: "asc")},
      {[:due, :score], %{"filter" => cond(ctx, :score, "greater_than", "1")},
       order(ctx, due: "asc", score: "asc")},
      {[{:created_time, :desc}], %{}, order(ctx, created_time: "desc")},
      # Every field matched, without a sort: the manual order.
      {[:priority], %{"filter" => cond(ctx, :priority, "equals", high)}, []},
      # Conditions the index doesn't cover, checked row by row.
      {[:priority],
       %{
         "filter" =>
           all([
             cond(ctx, :priority, "equals", mid),
             any([cond(ctx, :done, "equals", true), cond(ctx, :score, "greater_than", "5")]),
             cond(ctx, :notes, "is_empty", nil)
           ])
       }, []},
      {[:owner, :due],
       %{
         "filter" =>
           all([
             cond(ctx, :owner, "contains", ctx.user.id),
             cond(ctx, :priority, "not_equals", high)
           ])
       }, order(ctx, due: "asc")},
      # Text in language order, options in option order, the creator.
      {[:priority, :title], %{"filter" => cond(ctx, :priority, "equals", high)},
       order(ctx, title: "asc")},
      {[:notes], %{}, order(ctx, notes: "asc")},
      {[:done, :priority], %{"filter" => cond(ctx, :done, "equals", false)},
       order(ctx, priority: "asc")},
      {[:created_by, :score], %{}, order(ctx, created_by: "asc", score: "asc")},
      {[:title], %{"filter" => cond(ctx, :title, "equals", "Émile")}, []},
      # Read backwards: the one sorted field the other way round.
      {[:priority, :title], %{"filter" => cond(ctx, :priority, "equals", mid)},
       order(ctx, title: "desc")},
      {[:done, :priority], %{"filter" => cond(ctx, :done, "equals", true)},
       order(ctx, priority: "desc")},
      {[:owner, :due], %{"filter" => cond(ctx, :owner, "contains", ctx.other.id)},
       order(ctx, due: "desc")},
      {[:priority, :score],
       %{
         "filter" =>
           all([
             cond(ctx, :priority, "equals", high),
             cond(ctx, :score, "greater_than_or_equal", "1")
           ])
       }, order(ctx, score: "desc")},
      {[{:created_time, :desc}], %{}, order(ctx, created_time: "asc")},
      # Empty values: equal to the missing one (rechecked: an empty list is empty too), or
      # every value before it.
      {[:priority, :score], %{"filter" => cond(ctx, :priority, "is_empty", nil)},
       order(ctx, score: "asc")},
      {[:tags, :due], %{"filter" => cond(ctx, :tags, "is_empty", nil)}, order(ctx, due: "asc")},
      {[:owner, :due], %{"filter" => cond(ctx, :owner, "is_empty", nil)},
       order(ctx, due: "desc")},
      {[:done, {:score, :desc}], %{"filter" => cond(ctx, :done, "equals", false)},
       order(ctx, score: "desc")},
      {[:score], %{"filter" => cond(ctx, :score, "is_not_empty", nil)}, order(ctx, score: "asc")},
      {[:score], %{"filter" => cond(ctx, :score, "is_not_empty", nil)},
       order(ctx, score: "desc")},
      {[:priority, :due],
       %{
         "filter" =>
           all([cond(ctx, :priority, "equals", high), cond(ctx, :due, "is_not_empty", nil)])
       }, order(ctx, due: "desc")},
      # A sort on a field the filter fixes orders nothing.
      {[:score], %{"filter" => cond(ctx, :score, "equals", "1")}, order(ctx, score: "desc")},
      {[:done, :due],
       %{"filter" => all([cond(ctx, :done, "equals", true), cond(ctx, :score, "equals", "1")])},
       order(ctx, done: "asc", due: "asc")}
    ]

    expected = for {_spec, params, sort} <- queries, do: walk(ctx, params, sort)

    for spec <- queries |> Enum.map(&elem(&1, 0)) |> Enum.uniq(),
        do: declare!(ctx, spec)

    paths = capture_paths()

    for {{spec, params, sort}, rows} <- Enum.zip(queries, expected) do
      assert {spec, walk(ctx, params, sort)} == {spec, rows}
    end

    assert Enum.uniq(paths.()) == [:index]
  end

  test "options sort by their whole rank with an index and without", ctx do
    # Two ranks the same in their first 200 characters, the first after the second.
    [first, second | _] = ctx.priorities
    long = String.duplicate("x", 200)

    for {id, rank} <- [{first, long <> "b"}, {second, long <> "a"}] do
      Repo.update_all(from(option in Backend.Tables.FieldOption, where: option.id == ^id),
        set: [rank: rank]
      )
    end

    sort = order(ctx, priority: "asc")
    paths = capture_paths()
    without = walk(ctx, %{}, sort)
    assert Enum.uniq(paths.()) == [:sql]

    declare!(ctx, [:priority])
    paths = capture_paths()
    assert walk(ctx, %{}, sort) == without
    assert Enum.uniq(paths.()) == [:index]

    # Rows of the second option come before those of the first.
    values = RowValues.values_by_row(ctx.fields.priority, without)
    shown = without |> Enum.map(&Map.get(values, &1)) |> Enum.filter(&(&1 in [first, second]))
    assert Enum.dedup(shown) == [second, first]
  end

  test "read backwards one row a page, across ties, empty values and rows a condition drops",
       ctx do
    queries = [
      {%{"limit" => 1}, order(ctx, score: "desc")},
      {%{"limit" => 1, "filter" => cond(ctx, :done, "equals", true)}, order(ctx, score: "desc")},
      {%{"limit" => 2, "filter" => cond(ctx, :notes, "contains", "e")}, order(ctx, score: "desc")}
    ]

    expected = for {params, sort} <- queries, do: walk(ctx, params, sort)
    declare!(ctx, [:score])

    for {{params, sort}, rows} <- Enum.zip(queries, expected) do
      paths = capture_paths()
      assert {params, walk(ctx, params, sort)} == {params, rows}
      assert Enum.uniq(paths.()) == [:index]
    end
  end

  test "queries no index serves read every row", ctx do
    [high | _] = ctx.priorities

    queries = [
      # Its first field isn't matched.
      {:sql, %{"filter" => cond(ctx, :priority, "not_equals", high)}, order(ctx, score: "asc")},
      {:sql, %{}, order(ctx, score: "asc")},
      {:sql, %{}, order(ctx, priority: "desc", score: "asc")},
      # An OR of matched values.
      {:sql,
       %{
         "filter" => any([cond(ctx, :priority, "equals", high), cond(ctx, :done, "equals", true)])
       }, []},
      # Its first field matched, then another sort, empty values first, a sort after the
      # index's: every row, sorted.
      {:sql, %{"filter" => cond(ctx, :priority, "equals", high)}, order(ctx, due: "asc")},
      {:sql, %{"filter" => cond(ctx, :priority, "equals", high)},
       order(ctx, [{:score, "asc", "first"}])},
      {:sql, %{"filter" => cond(ctx, :priority, "equals", high)},
       order(ctx, score: "asc", due: "asc")},
      {:sql,
       %{
         "filter" => all([cond(ctx, :priority, "equals", high), cond(ctx, :done, "equals", true)])
       }, order(ctx, due: "desc")}
    ]

    expected = for {_path, params, sort} <- queries, do: walk(ctx, params, sort)
    declare!(ctx, [:priority, :score])

    for {{path, params, sort}, rows} <- Enum.zip(queries, expected) do
      paths = capture_paths()
      assert {params, sort, walk(ctx, params, sort)} == {params, sort, rows}
      assert Enum.uniq(paths.()) == [path]
    end
  end

  test "entries follow every write to the values and to the rows", ctx do
    declare!(ctx, [:priority, :score])
    declare!(ctx, [:owner, :due])
    declare!(ctx, [:tags, {:meeting, :desc}])
    declare!(ctx, [:done])
    declare!(ctx, [{:last_edited_time, :desc}, :created_by])
    declare!(ctx, [:priority, :title])
    declare!(ctx, [:done, :priority])
    assert_entries_match(ctx)

    [row, second, third, fourth | _] = ctx.rows
    set!(ctx, row.id, :score, "42")
    set!(ctx, row.id, :priority, List.last(ctx.priorities))
    set!(ctx, second.id, :score, nil)
    set!(ctx, second.id, :owner, [ctx.other.id])
    set!(ctx, third.id, :tags, ctx.tags)
    set!(ctx, third.id, :meeting, nil)
    set!(ctx, third.id, :notes, "unrelated")
    assert_entries_match(ctx)

    new_row =
      Tables.create_row!(ctx.workspace.id, ctx.user.id, Ecto.UUID.generate(), %{
        "tableId" => ctx.table.id
      })

    Tables.duplicate_row!(ctx.workspace.id, ctx.user.id, Ecto.UUID.generate(), %{
      "tableId" => ctx.table.id,
      "sourceRowId" => row.id,
      "beforeRowId" => second.id
    })

    Tables.delete_row!(ctx.workspace.id, ctx.user.id, fourth.id, %{"tableId" => ctx.table.id})
    assert_entries_match(ctx)

    Tables.restore_row!(ctx.workspace.id, ctx.user.id, fourth.id, %{
      "tableId" => ctx.table.id,
      "beforeRowId" => row.id
    })

    Repo.update_all(from(row in Backend.Tables.Row, where: row.id == ^new_row.id),
      set: [rank: -5]
    )

    RowValues.replace_option!(
      ctx.user.id,
      ctx.fields.priority,
      hd(ctx.priorities),
      List.last(ctx.priorities)
    )

    RowValues.remove_option!(ctx.fields.tags, hd(ctx.tags))
    RowValues.clear_row!(ctx.table.id, second.id)
    assert_entries_match(ctx)

    # A live row removed outright.
    Repo.query!("DELETE FROM blocks WHERE id = $1", [Ecto.UUID.dump!(fourth.id)])
    assert_entries_match(ctx)

    # Titles and the order of options.
    Repo.update_all(from(block in Block, where: block.id == ^third.id), set: [text: "Renamed"])

    Repo.update_all(
      from(option in Backend.Tables.FieldOption,
        where: option.id == ^Enum.at(ctx.priorities, 1)
      ),
      set: [rank: "a0"]
    )

    assert_entries_match(ctx)
  end

  test "deleting a field or changing its type drops the indexes over it", ctx do
    declare!(ctx, [:priority, :score])
    declare!(ctx, [:done, :due])
    declare!(ctx, [:owner, :due])

    Tables.delete_field!(ctx.workspace.id, ctx.user.id, ctx.fields.done.id, %{
      "tableId" => ctx.table.id
    })

    assert names(ctx) == ["owner_due", "priority_score"]

    Tables.convert_field!(ctx.workspace.id, ctx.user.id, ctx.fields.score.id, %{
      "tableId" => ctx.table.id,
      "type" => "text"
    })

    assert names(ctx) == ["owner_due"]
    assert_entries_match(ctx)
  end

  test "an index lists fields it can hold, each once, with one person or multi-select", ctx do
    for spec <- [
          [],
          [{:notes, :desc}],
          [:priority, :priority],
          [{:priority, :desc}],
          [:owner, :tags],
          [:a, :b, :c, :d, :e, :f, :g]
        ] do
      assert_raise ArgumentError, fn -> declare!(ctx, spec) end
    end

    assert %{kinds: [:person, :datetime], descending: [false, true]} =
             declare!(ctx, [:owner, {:due, :desc}])
  end

  test "a cursor from an index continues on the generic query once the index is gone", ctx do
    [high | _] = ctx.priorities
    params = %{"filter" => cond(ctx, :priority, "equals", high)}
    sort = order(ctx, score: "desc")
    expected = walk(ctx, params, sort)
    declare!(ctx, [:priority, {:score, :desc}])

    first = page(ctx, params, sort, nil)
    fields = Repo.all(from f in Backend.Tables.Field, where: f.table_id == ^ctx.table.id)
    normalized = RowQuery.normalize(Map.put(params, "orderBy", sort), fields, nil)
    {:ok, plan} = RowIndexes.plan(ctx.table.id, normalized)

    RowIndexes.drop!(ctx.table.id, "priority_score_desc")
    assert RowIndexes.candidates(ctx.workspace.id, ctx.table.id, plan, nil, 5) == :dropped

    rest = walk(ctx, params, sort, first.page.nextCursor)
    assert Enum.map(first.rows, & &1.id) ++ rest == expected
  end

  test "bounds a key would round are checked row by row", ctx do
    [high | _] = ctx.priorities
    declare!(ctx, [:priority, :score])
    fields = Repo.all(from f in Backend.Tables.Field, where: f.table_id == ^ctx.table.id)

    plan = fn bound ->
      %{
        "filter" =>
          all([
            cond(ctx, :priority, "equals", high),
            cond(ctx, :score, "greater_than_or_equal", bound)
          ]),
        "orderBy" => order(ctx, score: "asc")
      }
      |> RowQuery.normalize(fields, nil)
      |> then(&RowIndexes.plan(ctx.table.id, &1))
    end

    assert {:ok, %{residual_count: 0}} = plan.("1.000000000000000001")
    assert {:ok, %{residual_count: 0}} = plan.("99999999999999999999")
    assert {:ok, %{residual_count: 1}} = plan.("1.0000000000000000001")
    assert {:ok, %{residual_count: 1}} = plan.("1000000000000000000000")
  end

  test "suggests the index a query needs", ctx do
    [high | _] = ctx.priorities
    fields = Repo.all(from f in Backend.Tables.Field, where: f.table_id == ^ctx.table.id)
    suggest = &RowIndexes.suggest(RowQuery.normalize(&1, fields, nil))
    id = &ctx.fields[&1].id

    assert suggest.(%{
             "filter" =>
               all([
                 cond(ctx, :priority, "equals", high),
                 cond(ctx, :owner, "contains", ctx.user.id),
                 cond(ctx, :notes, "contains", "x")
               ]),
             "orderBy" => order(ctx, due: "desc", score: "asc")
           }) == {:ok, [id.(:priority), id.(:owner), {id.(:due), :desc}, id.(:score)]}

    assert suggest.(%{"filter" => cond(ctx, :priority, "equals", high)}) ==
             {:ok, [id.(:priority)]}

    assert {:error, _} = suggest.(%{"orderBy" => order(ctx, [{:score, "asc", "first"}])})

    assert suggest.(%{"orderBy" => order(ctx, title: "desc")}) == {:ok, [id.(:title)]}
  end

  test "tells whether a query is read through all of an index, with conditions left, or none",
       ctx do
    [high | _] = ctx.priorities
    serving = declare!(ctx, [:priority, :due])
    other_sort = declare!(ctx, [:priority, :score])
    unmatched = declare!(ctx, [:score])
    fields = Repo.all(from f in Backend.Tables.Field, where: f.table_id == ^ctx.table.id)
    status = &RowIndexes.status(ctx.table.id, RowQuery.normalize(&1, fields, nil))
    priority = cond(ctx, :priority, "equals", high)

    used = fn status ->
      Map.new(status.indexes, &{&1.id, Enum.map(&1.fields, fn field -> field.used end)})
    end

    # Every condition and the order.
    full = status.(%{"filter" => priority, "orderBy" => order(ctx, due: "asc")})
    assert %{level: "full", suggestion: nil} = full
    assert full.indexId == serving.id

    assert used.(full) == %{
             serving.id => [true, true],
             other_sort.id => [false, false],
             unmatched.id => [false]
           }

    assert full.unindexed == %{conditions: [], orderBy: []}

    # A condition left to check on each row, and the index that would cover it.
    done = cond(ctx, :done, "equals", true)

    assert %{level: "partial", suggestion: %{fields: [_, _, _]}, unindexed: unindexed} =
             status.(%{"filter" => all([priority, done]), "orderBy" => order(ctx, due: "desc")})

    assert unindexed == %{conditions: [done], orderBy: []}

    # The rows with that value, then sorted: no faster than without an index.
    assert %{level: "none"} =
             status.(%{"filter" => priority, "orderBy" => order(ctx, score: "asc", due: "asc")})

    # Text inside a text: no index covers it.
    assert %{level: "partial", suggestion: nil} =
             status.(%{
               "filter" => all([priority, cond(ctx, :notes, "contains", "x")]),
               "orderBy" => order(ctx, due: "asc")
             })

    # No index: every condition, and the order.
    notes = cond(ctx, :notes, "contains", "x")

    assert %{level: "none", indexId: nil, unindexed: unindexed} =
             status.(%{"filter" => notes, "orderBy" => order(ctx, due: "asc")})

    assert unindexed == %{conditions: [notes], orderBy: order(ctx, due: "asc")}
  end

  test "queries use an index once it is built; a table has each index once, at most 32", ctx do
    fields = Repo.all(from f in Backend.Tables.Field, where: f.table_id == ^ctx.table.id)
    [high | _] = ctx.priorities

    normalized =
      RowQuery.normalize(
        %{
          "filter" => cond(ctx, :priority, "equals", high),
          "orderBy" => order(ctx, score: "asc")
        },
        fields,
        nil
      )

    spec = [ctx.fields.priority.id, ctx.fields.score.id]
    index = RowIndexes.create!(ctx.workspace.id, ctx.table.id, "building", spec)
    assert %{built: false} = index
    assert RowIndexes.plan(ctx.table.id, normalized) == :none

    # Not suggested again while it is built.
    assert %{level: "none", suggestion: nil, indexes: [%{building: true}]} =
             RowIndexes.status(ctx.table.id, normalized)

    assert RowIndexes.build!(index.id) == :ok
    assert {:ok, %{index_id: id}} = RowIndexes.plan(ctx.table.id, normalized)
    assert id == index.id

    assert %{level: "full", indexes: [%{building: false}]} =
             RowIndexes.status(ctx.table.id, normalized)

    assert_entries_match(ctx)

    assert_raise ArgumentError, ~r/has this index/, fn ->
      RowIndexes.create!(ctx.workspace.id, ctx.table.id, "again", spec)
    end

    keys = Map.keys(ctx.fields) -- [:title, :notes]

    pairs =
      for first <- keys, second <- keys, first != second, do: [first, second]

    pairs
    |> Enum.reject(&(&1 == [:priority, :score] or &1 == [:owner, :tags] or &1 == [:tags, :owner]))
    |> Enum.take(31)
    |> Enum.each(fn pair ->
      RowIndexes.create!(
        ctx.workspace.id,
        ctx.table.id,
        Enum.join(pair, "_"),
        Enum.map(pair, &ctx.fields[&1].id)
      )
    end)

    assert length(RowIndexes.list(ctx.table.id)) == 32

    assert_raise ArgumentError, ~r/at most 32/, fn ->
      RowIndexes.create!(ctx.workspace.id, ctx.table.id, "one more", [ctx.fields.notes.id])
    end
  end

  test "a view's default filter adds to its locked one, and its locked order holds", ctx do
    fields = Repo.all(from f in Backend.Tables.Field, where: f.table_id == ^ctx.table.id)
    [high | _] = ctx.priorities
    locked = cond(ctx, :priority, "equals", high)
    default = cond(ctx, :done, "equals", true)
    view = &%{properties: Map.merge(%{"filter" => locked, "sort" => order(ctx, due: "asc")}, &1)}
    normalize = &RowQuery.normalize(&1, fields, &2)
    public = &RowQuery.public_filter(&1.filter)

    # Before the reader changes anything: both.
    assert public.(normalize.(%{}, view.(%{"defaultFilter" => default}))) ==
             all([locked, default])

    assert public.(normalize.(%{}, view.(%{"defaultFilter" => %{}}))) == locked
    # The reader's filter replaces them (its locked part is checked where rows are read).
    assert public.(normalize.(%{"filter" => locked}, view.(%{"defaultFilter" => default}))) ==
             locked

    # A reader's order, unless the view's is locked.
    reader = %{"orderBy" => order(ctx, score: "desc")}
    ordered = &Enum.map(normalize.(reader, view.(&1)).order_by, fn order -> order.field.id end)
    assert ordered.(%{}) == [ctx.fields[:score].id]
    assert ordered.(%{"sortLocked" => true}) == [ctx.fields[:due].id]
  end

  test "unique_id, relation and datetime equality/empty indexes match SQL", ctx do
    unique_id =
      Repo.one!(
        from field in Backend.Tables.Field,
          where: field.table_id == ^ctx.table.id and field.type == :unique_id
      )

    relation =
      Tables.create_field!(ctx.workspace.id, ctx.user.id, Ecto.UUID.generate(), %{
        "tableId" => ctx.table.id,
        "name" => "Parent",
        "type" => "relation",
        "rank" => "bParent",
        "config" => %{"targetTableId" => ctx.table.id}
      })

    ctx = %{ctx | fields: Map.merge(ctx.fields, %{unique_id: unique_id, parent: relation})}
    [parent_a, parent_b | children] = Enum.take(ctx.rows, 10)

    Enum.with_index(children)
    |> Enum.each(fn {row, idx} ->
      case rem(idx, 3) do
        0 -> set!(ctx, row.id, :parent, [parent_a.id])
        1 -> set!(ctx, row.id, :parent, [parent_a.id, parent_b.id])
        2 -> :ok
      end
    end)

    # SQL baselines before indexes exist.
    uid_eq_params = %{"filter" => cond(ctx, :unique_id, "equals", "5")}
    uid_range_params = %{"filter" => cond(ctx, :unique_id, "between", ["10", "20"])}
    rel_contains_params = %{"filter" => cond(ctx, :parent, "contains", parent_a.id)}
    rel_empty_params = %{"filter" => cond(ctx, :parent, "is_empty", nil)}
    due_val = DateTime.to_unix(~U[2026-01-01 00:00:00Z], :millisecond)
    due_eq_params = %{"filter" => cond(ctx, :due, "equals", due_val)}
    due_empty_params = %{"filter" => cond(ctx, :due, "is_empty", nil)}

    expected_uid_eq = walk(ctx, uid_eq_params, [])
    expected_uid_asc = walk(ctx, uid_range_params, order(ctx, unique_id: "asc"))
    expected_uid_desc = walk(ctx, uid_range_params, order(ctx, unique_id: "desc"))
    expected_rel_contains = walk(ctx, rel_contains_params, order(ctx, score: "asc"))
    expected_rel_empty = walk(ctx, rel_empty_params, order(ctx, score: "asc"))
    expected_due_eq = walk(ctx, due_eq_params, order(ctx, score: "asc"))
    expected_due_empty = walk(ctx, due_empty_params, order(ctx, score: "asc"))

    assert length(expected_uid_eq) == 1
    assert length(expected_uid_asc) == 11
    assert length(expected_rel_contains) > 0
    assert length(expected_due_eq) > 0
    assert length(expected_due_empty) > 0

    declare!(ctx, [:unique_id])
    declare!(ctx, [{:unique_id, :desc}])
    declare!(ctx, [:parent, :score])
    declare!(ctx, [:due, :score])
    assert_entries_match(ctx)

    # Reject combining two multi-value fields (relation + tags).
    assert_raise ArgumentError, ~r/one person, multi-select or relation/, fn ->
      RowIndexes.create!(ctx.workspace.id, ctx.table.id, "two_multi", [
        relation.id,
        ctx.fields.tags.id
      ])
    end

    # All queries now run through their indexes and match SQL page-by-page.
    stop = capture_paths()
    assert walk(ctx, uid_eq_params, []) == expected_uid_eq
    assert walk(ctx, uid_range_params, order(ctx, unique_id: "asc")) == expected_uid_asc
    assert walk(ctx, uid_range_params, order(ctx, unique_id: "desc")) == expected_uid_desc
    assert walk(ctx, rel_contains_params, order(ctx, score: "asc")) == expected_rel_contains
    assert walk(ctx, rel_empty_params, order(ctx, score: "asc")) == expected_rel_empty
    assert walk(ctx, due_eq_params, order(ctx, score: "asc")) == expected_due_eq
    assert walk(ctx, due_empty_params, order(ctx, score: "asc")) == expected_due_empty
    paths = stop.()
    assert paths != [] and Enum.all?(paths, &(&1 == :index))

    # Live inserts and relation edits keep entries synchronized via triggers.
    new_row =
      Tables.create_row!(ctx.workspace.id, ctx.user.id, Ecto.UUID.generate(), %{
        "tableId" => ctx.table.id
      })

    set!(ctx, new_row.id, :parent, [parent_b.id])
    assert_entries_match(ctx)
  end

  ## Helpers

  # Named after its fields (`priority_score`).
  defp declare!(ctx, spec) do
    name =
      spec
      |> Enum.map_join("_", fn
        {key, direction} -> "#{key}_#{direction}"
        key -> Atom.to_string(key)
      end)

    RowIndexes.declare!(
      ctx.workspace.id,
      ctx.table.id,
      name,
      Enum.map(spec, fn
        {key, direction} -> {field_id!(ctx, key), direction}
        key -> field_id!(ctx, key)
      end)
    )
  end

  defp field_id!(ctx, key) do
    case ctx.fields do
      %{^key => field} -> field.id
      _ -> Ecto.UUID.generate()
    end
  end

  defp names(ctx), do: ctx.table.id |> RowIndexes.list() |> Enum.map(& &1.name)

  defp set!(ctx, row_id, key, value) do
    Tables.set_cell!(ctx.workspace.id, ctx.user.id, %{
      "tableId" => ctx.table.id,
      "rowId" => row_id,
      "fieldId" => ctx.fields[key].id,
      "value" => value
    })
  end

  # Every page of a query from `cursor` on, five rows at a time, as the owner reads them.
  defp walk(ctx, params, sort, cursor \\ nil, acc \\ []) do
    result = page(ctx, params, sort, cursor)
    acc = acc ++ Enum.map(result.rows, & &1.id)

    case result.page.nextCursor do
      nil -> acc
      next -> walk(ctx, params, sort, next, acc)
    end
  end

  defp page(ctx, params, sort, cursor) do
    RowQuery.query(
      ctx.workspace.id,
      Repo.get!(Block, ctx.table.id),
      nil,
      ctx.user,
      Map.merge(%{"limit" => 5}, params) |> Map.merge(%{"orderBy" => sort, "cursor" => cursor})
    )
  end

  # The paths (`:index`, `:sql`) of the queries run after this call.
  defp capture_paths do
    test = self()
    handler = "row-indexes-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:backend, :row_query, :page],
      fn _event, _measurements, metadata, _config -> send(test, {:path, metadata.path}) end,
      nil
    )

    fn ->
      :telemetry.detach(handler)
      collect_paths([])
    end
  end

  defp collect_paths(acc) do
    receive do
      {:path, path} -> collect_paths([path | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # The stored entries are exactly the keys computed from the current values.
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

  defp cond(ctx, key, operator, value),
    do: %{"fieldId" => ctx.fields[key].id, "operator" => operator, "value" => value}

  defp all(conditions), do: %{"operator" => "and", "conditions" => conditions}
  defp any(conditions), do: %{"operator" => "or", "conditions" => conditions}

  defp order(ctx, sorts) do
    Enum.map(sorts, fn
      {key, direction, nulls} ->
        %{"fieldId" => ctx.fields[key].id, "direction" => direction, "nulls" => nulls}

      {key, direction} ->
        %{"fieldId" => ctx.fields[key].id, "direction" => direction, "nulls" => "last"}
    end)
  end
end
