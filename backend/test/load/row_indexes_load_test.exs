defmodule Backend.RowIndexesLoadTest do
  @moduledoc """
  Indexes (`Backend.Tables.RowIndexes`: fields in order, ties in the manual order) against
  the generic query, on the seeded load table (`Backend.LoadFixture`), the table
  engine off.

      MIX_TEST_PARTITION=_engine_load LOAD_ROWS=1000000 mix test test/load/row_indexes_load_test.exs --only load

  For each app query, without and then with its index: the first page of row ids, and ten
  pages as a client reads them (`RowQuery.query`, with authorization, then every value of
  the page). Also how long filling each index takes, cell writes without and with the
  indexes, row creation without and with them, and their size. Writes put back the values
  they replaced; created rows are removed. The report is printed
  and written to `tmp/row_indexes_load_<rows>.md`.
  """

  use ExUnit.Case
  import Ecto.Query

  alias Backend.{LoadFixture, Repo, Tables}
  alias Backend.Blocks.Block
  alias Backend.Tables.{Field, RowIndexes, RowQuery, RowValues}

  @moduletag :load
  @moduletag timeout: :infinity

  @runs 15
  @page_walks 5
  @cell_writes 300

  setup_all do
    Ecto.Adapters.SQL.Sandbox.mode(Repo, :auto)
    :ok
  end

  test "declared indexes against the generic query" do
    rows = "LOAD_ROWS" |> System.get_env("100000") |> String.to_integer()
    fixture = LoadFixture.fixture!("Table engine load", rows)

    for index <- RowIndexes.list(fixture.table.id),
        do: RowIndexes.drop!(fixture.table.id, index.name)

    fields = fields(fixture)
    queries = queries(fixture)

    generic =
      Enum.map(queries, fn {label, _index, params} ->
        IO.puts("generic: #{label}")
        measure_query(fixture, params, fields)
      end)

    writes = cell_writes(fixture)
    IO.puts("writes without indexes")
    without = time_writes(fixture, writes)
    created_without = time_creates(fixture)

    builds =
      for {name, spec} <- indexes(), into: %{} do
        IO.puts("filling #{name}")

        spec =
          Enum.map(spec, fn
            {key, :desc} -> {fixture.fields[key].id, :desc}
            key -> fixture.fields[key].id
          end)

        {micros, _} =
          :timer.tc(fn ->
            RowIndexes.declare!(fixture.workspace.id, fixture.table.id, name, spec)
          end)

        {name, micros / 1000}
      end

    Repo.query!("VACUUM ANALYZE table_row_index_entries", [], timeout: :infinity)

    indexed =
      Enum.map(queries, fn {label, index, params} ->
        IO.puts("index: #{label}")
        normalized = RowQuery.normalize(Map.put(params, "limit", 50), fields, nil)

        {:ok, plan} = RowIndexes.plan(fixture.table.id, normalized)
        ^index = Enum.find(RowIndexes.list(fixture.table.id), &(&1.id == plan.index_id)).name

        measure_query(fixture, params, fields)
      end)

    IO.puts("writes with indexes")
    with_indexes = time_writes(fixture, writes)
    created_with = time_creates(fixture)

    report =
      report(%{
        rows: rows,
        queries: queries,
        generic: generic,
        indexed: indexed,
        builds: builds,
        writes: {without, with_indexes},
        creates: {created_without, created_with},
        sizes: sizes(fixture)
      })

    File.mkdir_p!("tmp")
    File.write!("tmp/row_indexes_load_#{rows}.md", report)
    IO.puts("\n" <> report)
  end

  ## Queries

  defp indexes do
    [
      {"stage_due", [:stage, :due]},
      {"priority_score_desc", [:priority, {:score, :desc}]},
      {"done_meeting", [:done, :meeting]},
      {"owner_due", [:owner, :due]},
      {"tags_score_desc", [:tags, {:score, :desc}]},
      {"stage", [:stage]},
      {"stage_score_desc_due", [:stage, {:score, :desc}, :due]},
      {"due_score", [:due, :score]},
      {"stage_title", [:stage, :title]},
      {"done_priority", [:done, :priority]}
    ]
  end

  defp queries(fixture) do
    stage = option(fixture, :stage, 0)
    priority = option(fixture, :priority, 1)
    tag = option(fixture, :tags, 0)

    [
      {"Stage = first, by due", "stage_due",
       %{
         "filter" => cond(fixture, :stage, "equals", stage),
         "orderBy" => order(fixture, :due, "asc")
       }},
      {"Stage = first and due from March, by due", "stage_due",
       %{
         "filter" =>
           all([
             cond(fixture, :stage, "equals", stage),
             cond(fixture, :due, "greater_than_or_equal", "2026-03-01")
           ]),
         "orderBy" => order(fixture, :due, "asc")
       }},
      {"Priority = second and score > 500, by score desc", "priority_score_desc",
       %{
         "filter" =>
           all([
             cond(fixture, :priority, "equals", priority),
             cond(fixture, :score, "greater_than", "500")
           ]),
         "orderBy" => order(fixture, :score, "desc")
       }},
      {"Not done and meeting in March, by meeting", "done_meeting",
       %{
         "filter" =>
           all([
             cond(fixture, :done, "equals", false),
             cond(fixture, :meeting, "between", ["2026-03-01T00:00:00Z", "2026-03-31T23:59:59Z"])
           ]),
         "orderBy" => order(fixture, :meeting, "asc")
       }},
      {"Owner is one person, by due", "owner_due",
       %{
         "filter" => cond(fixture, :owner, "contains", hd(fixture.users).id),
         "orderBy" => order(fixture, :due, "asc")
       }},
      {"Tags contain one, by score desc", "tags_score_desc",
       %{
         "filter" => cond(fixture, :tags, "contains", tag),
         "orderBy" => order(fixture, :score, "desc")
       }},
      {"Stage = first, manual order", "stage",
       %{"filter" => cond(fixture, :stage, "equals", stage)}},
      {"Stage = first, by score desc then due", "stage_score_desc_due",
       %{
         "filter" => cond(fixture, :stage, "equals", stage),
         "orderBy" => order(fixture, :score, "desc") ++ order(fixture, :due, "asc")
       }},
      {"Stage = first, by name", "stage_title",
       %{
         "filter" => cond(fixture, :stage, "equals", stage),
         "orderBy" => order(fixture, :title, "asc")
       }},
      {"Stage = first, by name desc (backwards)", "stage_title",
       %{
         "filter" => cond(fixture, :stage, "equals", stage),
         "orderBy" => order(fixture, :title, "desc")
       }},
      {"Not done, by priority", "done_priority",
       %{
         "filter" => cond(fixture, :done, "equals", false),
         "orderBy" => order(fixture, :priority, "asc")
       }},
      {"Not done, by priority desc (backwards)", "done_priority",
       %{
         "filter" => cond(fixture, :done, "equals", false),
         "orderBy" => order(fixture, :priority, "desc")
       }},
      {"Owner is one person, by due desc (backwards)", "owner_due",
       %{
         "filter" => cond(fixture, :owner, "contains", hd(fixture.users).id),
         "orderBy" => order(fixture, :due, "desc")
       }},
      {"All rows, by due then score", "due_score",
       %{"orderBy" => order(fixture, :due, "asc") ++ order(fixture, :score, "asc")}},
      # Conditions the index doesn't cover, checked row by row.
      {"Owner is one person and stage is not first, by due", "owner_due",
       %{
         "filter" =>
           all([
             cond(fixture, :owner, "contains", hd(fixture.users).id),
             cond(fixture, :stage, "not_equals", stage)
           ]),
         "orderBy" => order(fixture, :due, "asc")
       }},
      {"Stage = first and (done or score > 900), by due", "stage_due",
       %{
         "filter" =>
           all([
             cond(fixture, :stage, "equals", stage),
             %{
               "operator" => "or",
               "conditions" => [
                 cond(fixture, :done, "equals", true),
                 cond(fixture, :score, "greater_than", "900")
               ]
             }
           ]),
         "orderBy" => order(fixture, :due, "asc")
       }},
      # Worst case: few rows of the matched part pass the condition checked row by row.
      {"Stage = first and 7 <= score <= 8, by due", "stage_due",
       %{
         "filter" =>
           all([
             cond(fixture, :stage, "equals", stage),
             cond(fixture, :score, "between", ["7", "8"])
           ]),
         "orderBy" => order(fixture, :due, "asc")
       }}
    ]
  end

  # The first page of row ids, then ten pages as a client reads them.
  defp measure_query(fixture, params, fields) do
    normalized = RowQuery.normalize(Map.put(params, "limit", 50), fields, nil)

    first =
      safe(fn ->
        timings(fn -> first_ids(fixture, normalized) end, @runs)
      end)

    ids = safe(fn -> first_ids(fixture, normalized) end)
    pages = safe(fn -> walks(fn -> pages(fixture, params, fields) end) end)
    %{first: first, first_ids: ids, pages: pages}
  end

  # The generic SQL's candidates, or the index's when one serves the query.
  defp first_ids(fixture, normalized) do
    case RowIndexes.plan(fixture.table.id, normalized) do
      {:ok, plan} ->
        {:ok, candidates} =
          RowIndexes.candidates(
            fixture.workspace.id,
            fixture.table.id,
            plan,
            nil,
            normalized.limit
          )

        Enum.map(candidates, & &1.id)

      :none ->
        RowQuery.sql_candidates(
          fixture.workspace.id,
          fixture.table,
          nil,
          Map.put(normalized, :use_view_positions, false),
          normalized.limit
        )
    end
  end

  defp pages(fixture, params, fields) do
    params = Map.put(params, "limit", 50)

    Enum.reduce_while(1..10, {[], [], nil}, fn _page, {ids, ms, cursor} ->
      {micros, {page_ids, next}} = :timer.tc(fn -> page(fixture, params, cursor, fields) end)
      acc = {ids ++ page_ids, ms ++ [micros / 1000], next}
      if next, do: {:cont, acc}, else: {:halt, acc}
    end)
    |> then(fn {ids, ms, _} -> %{ids: ids, ms: ms} end)
  end

  defp page(fixture, params, cursor, fields) do
    result =
      RowQuery.query(
        fixture.workspace.id,
        fixture.table,
        nil,
        fixture.user,
        Map.put(params, "cursor", cursor)
      )

    ids = Enum.map(result.rows, & &1.id)
    table = Ecto.UUID.dump!(fixture.table.id)
    binary_ids = Enum.map(ids, &Ecto.UUID.dump!/1)
    RowValues.cells(fixture.table.id, ids, fields)

    Repo.query!(
      "SELECT id, number, title FROM table_rows WHERE table_id = $1 AND id = ANY($2)",
      [table, binary_ids]
    )

    {ids, result.page.nextCursor}
  end

  ## Writes

  # `{row id, field, new value, old value}` of cells on indexed fields (and one that is not).
  defp cell_writes(fixture) do
    table_id = fixture.table.id

    row_ids =
      Repo.all(
        from block in Block,
          where: block.parent_id == ^table_id and block.type == :page,
          select: block.id,
          order_by: fragment("random()"),
          limit: ^@cell_writes
      )

    keys = [:stage, :due, :score, :priority, :notes]

    olds =
      for key <- keys, into: %{} do
        {key, RowValues.values_by_row(fixture.fields[key], row_ids)}
      end

    row_ids
    |> Enum.with_index()
    |> Enum.map(fn {row_id, i} ->
      key = Enum.at(keys, rem(i, length(keys)))
      field = fixture.fields[key]

      new =
        case key do
          :stage -> Enum.at(fixture.options[:stage], rem(i, 3))
          :priority -> Enum.at(fixture.options[:priority], rem(i, 5))
          :due ->
            Date.add(~D[2026-01-01], rem(i * 7, 365))
            |> DateTime.new!(~T[00:00:00], "Etc/UTC")
            |> DateTime.to_unix(:millisecond)
          :score -> Integer.to_string(rem(i * 37, 1000))
          :notes -> "edited note #{i}"
        end

      {row_id, field, new, wire(field, Map.get(olds[key], row_id))}
    end)
  end

  defp wire(_field, nil), do: nil
  defp wire(%Field{type: :number}, value), do: Decimal.to_string(value)

  defp wire(%Field{type: :datetime}, value),
    do: Tables.CellValue.to_wire(:datetime, value) |> Jason.encode!() |> Jason.decode!()

  defp wire(_field, value), do: value

  # Each write sets a new value (timed), then puts the old one back.
  defp time_writes(fixture, writes) do
    samples =
      Enum.map(writes, fn {row_id, field, new, old} ->
        {micros, _} = :timer.tc(fn -> set!(fixture, row_id, field, new) end)
        set!(fixture, row_id, field, old)
        {field.type, micros / 1000}
      end)

    indexed = for {type, ms} <- samples, type != :text, do: ms
    other = for {:text, ms} <- samples, do: ms
    %{indexed: summarize(indexed), other: summarize(other)}
  end

  # Creating rows (`Tables.create_row!`, timed), each removed after. A full table has room
  # for them while one of its rows is deleted.
  defp time_creates(fixture) do
    table_id = fixture.table.id

    spare =
      Repo.one!(
        from block in Block,
          where: block.parent_id == ^table_id and block.type == :page and block.alive,
          select: block.id,
          limit: 1
      )

    attrs = %{"tableId" => table_id}
    Tables.delete_row!(fixture.workspace.id, fixture.user.id, spare, attrs)

    samples =
      for _ <- 1..100 do
        id = Ecto.UUID.generate()

        {micros, _} =
          :timer.tc(fn ->
            Tables.create_row!(fixture.workspace.id, fixture.user.id, id, %{
              "tableId" => fixture.table.id
            })
          end)

        Tables.delete_row!(fixture.workspace.id, fixture.user.id, id, %{
          "tableId" => fixture.table.id
        })

        Tables.permanently_delete_row!(fixture.workspace.id, fixture.user.id, id, %{
          "tableId" => fixture.table.id
        })

        micros / 1000
      end

    Tables.restore_row!(fixture.workspace.id, fixture.user.id, spare, attrs)
    summarize(samples)
  end

  defp set!(fixture, row_id, field, value) do
    Tables.set_cell!(fixture.workspace.id, fixture.user.id, %{
      "tableId" => fixture.table.id,
      "rowId" => row_id,
      "fieldId" => field.id,
      "value" => value
    })
  end

  defp sizes(fixture) do
    [[bytes]] =
      Repo.query!("SELECT pg_total_relation_size('table_row_index_entries')", []).rows

    counts =
      Repo.query!(
        """
        SELECT row_index.name, count(*)
        FROM table_row_indexes AS row_index
        JOIN table_row_index_entries AS entry ON entry.index_id = row_index.id
        WHERE row_index.table_id = $1
        GROUP BY row_index.name
        """,
        [Ecto.UUID.dump!(fixture.table.id)],
        timeout: :infinity
      ).rows
      |> Map.new(fn [name, count] -> {name, count} end)

    sizes =
      for table <- ~w(table_rows), into: %{} do
        [[bytes]] = Repo.query!("SELECT pg_total_relation_size($1::text::regclass)", [table]).rows
        {table, bytes}
      end

    %{entries: bytes, counts: counts, tables: sizes}
  end

  ## Timing

  defp safe(fun) do
    fun.()
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      IO.puts("timeout: #{Exception.message(error) |> String.slice(0, 120)}")
      :timeout
  end

  defp timings(fun, runs) do
    fun.()
    for(_ <- 1..runs, do: elem(:timer.tc(fun), 0) / 1000) |> summarize()
  end

  defp walks(walk) do
    walk.()
    runs = for _ <- 1..@page_walks, do: walk.()
    pages = runs |> Enum.map(& &1.ms) |> Enum.zip() |> Enum.map(&median(Tuple.to_list(&1)))
    %{ids: hd(runs).ids, ms: pages}
  end

  defp summarize(samples) do
    sorted = Enum.sort(samples)
    %{p50: percentile(sorted, 0.5), p95: percentile(sorted, 0.95)}
  end

  defp median(samples), do: percentile(Enum.sort(samples), 0.5)

  defp percentile([], _p), do: nil

  defp percentile(sorted, p),
    do: Enum.at(sorted, min(length(sorted) - 1, trunc(p * length(sorted))))

  ## Report

  defp report(data) do
    f = fn
      :timeout -> "timeout"
      nil -> "-"
      ms when ms >= 100 -> :erlang.float_to_binary(ms * 1.0, decimals: 0)
      ms -> :erlang.float_to_binary(ms * 1.0, decimals: 1)
    end

    p50 = fn
      :timeout -> "timeout"
      %{p50: ms} -> f.(ms)
    end

    page_ms = fn
      :timeout, _n -> "timeout"
      %{ms: ms}, n -> f.(Enum.at(ms, n))
    end

    mb = fn bytes -> "#{div(bytes, 1024 * 1024)} MB" end

    rows =
      Enum.zip([data.queries, data.generic, data.indexed])
      |> Enum.map_join("\n", fn {{label, index, _params}, generic, indexed} ->
        same =
          cond do
            generic.pages == :timeout or indexed.pages == :timeout ->
              "-"

            generic.pages.ids == indexed.pages.ids and generic.first_ids == indexed.first_ids ->
              "same"

            true ->
              "**differ**"
          end

        "| #{label} | `#{index}` | #{same} | #{p50.(generic.first)} / **#{p50.(indexed.first)}** | " <>
          Enum.map_join([0, 1, 9], " | ", fn n ->
            "#{page_ms.(generic.pages, n)} / **#{page_ms.(indexed.pages, n)}**"
          end) <> " |"
      end)

    builds =
      Enum.map_join(indexes(), "\n", fn {name, _keys} ->
        "| `#{name}` | #{Map.get(data.sizes.counts, name, 0)} | #{f.(data.builds[name] / 1000)} s |"
      end)

    {without, with_indexes} = data.writes
    {created_without, created_with} = data.creates

    """
    # Declared indexes against the generic query, #{data.rows} rows

    Milliseconds, p50. Each cell: without the index / **with it**. "First ids" is the first 50
    row ids the query finds; pages are `RowQuery.query` (authorization included) plus every
    value of the page, as a client reads them. Table engine off.

    | Query | Index | Rows | First ids | Page 1 | Page 2 | Page 10 |
    |---|---|---|---|---|---|---|
    #{rows}

    ## Filling the indexes

    | Index | Entries | Time |
    |---|---|---|
    #{builds}

    Entries of all indexes: #{mb.(data.sizes.entries)} (table_rows #{mb.(data.sizes.tables["table_rows"])}).

    ## Cell writes (`Tables.set_cell!`)

    | Field | Without indexes p50 / p95 | With #{length(indexes())} indexes p50 / p95 |
    |---|---|---|
    | Indexed (stage, due, score, priority) | #{f.(without.indexed.p50)} / #{f.(without.indexed.p95)} | #{f.(with_indexes.indexed.p50)} / #{f.(with_indexes.indexed.p95)} |
    | Not indexed (notes) | #{f.(without.other.p50)} / #{f.(without.other.p95)} | #{f.(with_indexes.other.p50)} / #{f.(with_indexes.other.p95)} |
    | Row created (`Tables.create_row!`) | #{f.(created_without.p50)} / #{f.(created_without.p95)} | #{f.(created_with.p50)} / #{f.(created_with.p95)} |
    """
  end

  ## Helpers

  defp cond(fixture, field, operator, value),
    do: %{"fieldId" => fixture.fields[field].id, "operator" => operator, "value" => value}

  defp all(conditions), do: %{"operator" => "and", "conditions" => conditions}

  defp order(fixture, field, direction),
    do: [%{"fieldId" => fixture.fields[field].id, "direction" => direction, "nulls" => "last"}]

  defp option(fixture, field, index), do: Enum.at(fixture.options[field], index)

  defp fields(fixture),
    do:
      Repo.all(
        from field in Field, where: field.table_id == ^fixture.table.id and field.alive == true
      )
end
