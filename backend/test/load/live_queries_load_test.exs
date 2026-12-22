defmodule Backend.LiveQueriesLoadTest do
  @moduledoc """
  Live queries (`Backend.LiveQueries`) on one hot table: `LOAD_ROWS` messages in 100 channels,
  `LOAD_QUERIES` views each showing one channel's newest messages, and 10 views showing the
  whole table newest first.

      MIX_TEST_PARTITION=_engine_load LOAD_ROWS=1000000 LOAD_QUERIES=10000 mix test test/load/live_queries_load_test.exs --only load

  For a new message: how many queries re-run (the channel's and the whole-table views, not the
  others), how long until the last re-run result arrives, and how long the change log drain
  takes. The report is printed and written to `tmp/live_queries_load_<rows>.md`.
  """

  use ExUnit.Case

  alias Backend.{Blocks, LiveQueries, Repo, Tables}
  alias Backend.Blocks.Block

  @moduletag :load
  @moduletag timeout: :infinity

  @channels 100
  @whole_table 10
  @writes 20

  setup_all do
    Ecto.Adapters.SQL.Sandbox.mode(Repo, :auto)
    :ok
  end

  test "a write re-runs the queries it can change" do
    rows = "LOAD_ROWS" |> System.get_env("100000") |> String.to_integer()
    queries = "LOAD_QUERIES" |> System.get_env("1000") |> String.to_integer()
    fixture = seed!(rows)

    order = [%{"fieldId" => fixture.posted.id, "direction" => "desc"}]

    {subscribe_ms, _} =
      :timer.tc(fn ->
        for index <- 1..queries do
          channel = Enum.at(fixture.channels, rem(index, @channels))

          :ok =
            LiveQueries.subscribe(fixture.workspace.id, fixture.user, "channel-#{index}", %{
              "tableId" => fixture.table.id,
              "filter" => %{
                "fieldId" => fixture.channel.id,
                "operator" => "equals",
                "value" => channel
              },
              "orderBy" => order,
              "limit" => 50
            })
        end

        for index <- 1..@whole_table do
          :ok =
            LiveQueries.subscribe(fixture.workspace.id, fixture.user, "all-#{index}", %{
              "tableId" => fixture.table.id,
              "orderBy" => order,
              "limit" => 50
            })
        end

        drain_results(queries + @whole_table, 600_000)
      end)

    per_channel = div(queries, @channels)

    samples =
      for i <- 1..@writes do
        channel = Enum.at(fixture.channels, rem(i, @channels))
        {micros, _} = :timer.tc(fn -> post!(fixture, channel, i) end)
        started = System.monotonic_time(:microsecond)
        LiveQueries.changed(fixture.workspace.id)
        received = drain_results(per_channel + @whole_table, 60_000)
        last = System.monotonic_time(:microsecond)
        received = received ++ collect(500)

        # Views of other channels: queries the message can't change.
        extra =
          Enum.count(received, fn
            "channel-" <> index -> rem(String.to_integer(index), @channels) != rem(i, @channels)
            "all-" <> _ -> false
          end)

        %{
          write_ms: micros / 1000,
          reran: length(received),
          extra: extra,
          ms: (last - started) / 1000
        }
      end

    report = """
    # Live queries, #{rows} messages in #{@channels} channels

    #{queries} views of one channel each (#{per_channel} per channel), #{@whole_table} of the whole table; each shows 50 messages, newest first.

    Subscribing all and their first results: #{round(subscribe_ms / 1000)} ms

    | | median | max |
    |---|---|---|
    | Posting a message (ms) | #{stat(samples, :write_ms, :median)} | #{stat(samples, :write_ms, :max)} |
    | Queries re-run per message | #{stat(samples, :reran, :median)} | #{stat(samples, :reran, :max)} |
    | Of those, ones it can't change | #{stat(samples, :extra, :median)} | #{stat(samples, :extra, :max)} |
    | Until the last result arrived (ms) | #{stat(samples, :ms, :median)} | #{stat(samples, :ms, :max)} |
    """

    File.mkdir_p!("tmp")
    File.write!("tmp/live_queries_load_#{rows}.md", report)
    IO.puts("\n" <> report)

    for sample <- samples, do: assert(sample.extra == 0)
  end

  defp drain_results(count, _timeout) when count <= 0, do: []

  defp drain_results(count, timeout) do
    receive do
      {:live_transition, %{queries: queries}} ->
        ids =
          for {id, outcome} <- queries do
            with {:error, reason} <- outcome, do: flunk("query #{id} failed: #{reason}")
            id
          end

        ids ++ drain_results(count - length(ids), timeout)
    after
      timeout -> flunk("#{count} results missing")
    end
  end

  defp collect(timeout) do
    receive do
      {:live_transition, %{queries: queries}} ->
        Enum.map(queries, &elem(&1, 0)) ++ collect(timeout)
    after
      timeout -> []
    end
  end

  defp stat(samples, key, which) do
    sorted = samples |> Enum.map(&Map.fetch!(&1, key)) |> Enum.sort()
    value = if which == :max, do: List.last(sorted), else: Enum.at(sorted, div(length(sorted), 2))
    if is_float(value), do: :erlang.float_to_binary(value, decimals: 1), else: value
  end

  defp post!(fixture, channel, i) do
    row =
      Tables.create_row!(fixture.workspace.id, fixture.user.id, Ecto.UUID.generate(), %{
        "tableId" => fixture.table.id
      })

    for {field, value} <- [
          {fixture.channel, channel},
          {fixture.posted, Integer.to_string(10_000_000 + i)}
        ] do
      Tables.set_cell!(fixture.workspace.id, fixture.user.id, %{
        "tableId" => fixture.table.id,
        "rowId" => row.id,
        "fieldId" => field.id,
        "value" => value
      })
    end
  end

  defp seed!(rows) do
    IO.puts("seeding #{rows} messages")

    workspace =
      Backend.Workspaces.create_workspace!(%{
        name: "Live queries load #{System.unique_integer([:positive])}"
      })

    user =
      Backend.DataCase.workspace_user_fixture!(workspace, %{
        email: "live-queries-load-#{System.unique_integer([:positive])}@example.local",
        name: "Load",
        account_type: "owner"
      })

    root = Blocks.create_root_page!(workspace, user, "Root")
    table = Blocks.create_child!(root, user, %{type: :table, text: "Messages"})

    Tables.ensure_required_fields!(workspace.id, user.id, table.id)

    create = fn name, type ->
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => name,
        "type" => type,
        "rank" => "b#{name}",
        "config" => %{}
      })
    end

    channel = create.("Channel", "select")
    posted = create.("Posted", "number")

    channels =
      for index <- 1..@channels do
        Tables.create_field_option!(workspace.id, user.id, Ecto.UUID.generate(), %{
          "tableId" => table.id,
          "fieldId" => channel.id,
          "name" => "Channel #{index}",
          "rank" => "a#{String.pad_leading("#{index}", 3, "0")}"
        }).id
      end

    channel_ids = "ARRAY[" <> Enum.map_join(channels, ",", &"'#{&1}'") <> "]"
    space = Repo.get!(Block, table.id).space_id

    statements = [
      """
      INSERT INTO blocks (id, workspace_id, type, alive, parent_id, children, properties, text, text_spans,
                          created_by, updated_by, inserted_at, updated_at, table_row, space_id, permission_mode)
      SELECT gen_random_uuid(), $1, 'page', TRUE, '#{table.id}', '{}', '{}', '', '[]',
             '#{user.id}', '#{user.id}', now(), now(), TRUE, '#{space}', 'inherit'
      FROM generate_series(1, #{rows}) AS n
      """,
      """
      INSERT INTO table_rows (id, workspace_id, table_id, rank, number, cell_values,
                              created_at, created_by, updated_at, updated_by)
      SELECT b.id, $1, b.parent_id, 1024 * b.n, b.n, jsonb_build_object(
        '#{channel.id}', (#{channel_ids})[1 + b.n % #{@channels}], '#{posted.id}', b.n),
        b.inserted_at, b.created_by, b.updated_at, b.updated_by
      FROM (SELECT p.*, row_number() OVER (ORDER BY p.id) AS n
            FROM blocks AS p WHERE p.workspace_id = $1 AND p.parent_id = '#{table.id}' AND p.table_row) AS b
      """,
      """
      INSERT INTO table_row_counts (table_id, row_count, next_number)
      SELECT '#{table.id}', #{rows}, #{rows} + 1 WHERE $1::uuid IS NOT NULL
      ON CONFLICT (table_id) DO UPDATE
        SET row_count = EXCLUDED.row_count, next_number = EXCLUDED.next_number
      """
    ]

    {:ok, conn} =
      Repo.config()
      |> Keyword.take([:hostname, :port, :username, :password, :database])
      |> Keyword.put(:timeout, :infinity)
      |> Postgrex.start_link()

    {:ok, _} =
      Postgrex.transaction(
        conn,
        fn conn ->
          Postgrex.query!(conn, "SET LOCAL session_replication_role = replica", [])

          for sql <- statements do
            Postgrex.query!(conn, sql, [Ecto.UUID.dump!(workspace.id)], timeout: :infinity)
            Postgrex.query!(conn, "ANALYZE blocks", [], timeout: :infinity)
          end
        end,
        timeout: :infinity
      )

    Postgrex.query!(conn, "ANALYZE", [], timeout: :infinity)
    GenServer.stop(conn)

    # Channel, then newest first: what each view reads (`Backend.Tables.RowIndexes`).
    Backend.Tables.RowIndexes.declare!(workspace.id, table.id, "channel_posted", [
      channel.id,
      posted.id
    ])

    %{
      workspace: workspace,
      user: user,
      table: Repo.get!(Block, table.id),
      channel: channel,
      posted: posted,
      channels: channels
    }
  end
end
