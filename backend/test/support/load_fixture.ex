defmodule Backend.LoadFixture do
  @moduledoc """
  Large seeded tables for the table engine load tests. A table is seeded once with bulk SQL
  (bypassing triggers, so the change log stays empty) and reused by later runs while its row
  count matches.
  """

  import Ecto.Query

  alias Backend.{Blocks, Repo, Tables}
  alias Backend.Blocks.Block
  alias Backend.Tables.{Field, FieldOption}
  alias Backend.Workspaces.Workspace

  @words ~w(alpha bravo charlie delta echo foxtrot golf hotel india juliet)
  @users 20

  @doc """
  The workspace named `"<prefix> <rows>"` with its seeded table, seeding it on first use
  (or when its row count changed).
  """
  def fixture!(prefix, rows) do
    name = "#{prefix} #{rows}"

    case Repo.one(from workspace in Workspace, where: workspace.name == ^name, limit: 1) do
      nil ->
        seed!(name, rows)

      workspace ->
        existing(workspace, rows) || seed!("#{name} #{System.unique_integer([:positive])}", rows)
    end
  end

  defp existing(workspace, rows) do
    table =
      Repo.one(
        from block in Block,
          where: block.workspace_id == ^workspace.id and block.type == :table,
          limit: 1
      )

    count =
      table &&
        Repo.aggregate(
          from(row in Backend.Tables.Row, where: row.table_id == ^table.id),
          :count
        )

    if count == rows do
      IO.puts("reusing seeded table with #{rows} rows")
      # Seeding writes rows directly, without triggers: the row count and the next unique ID
      # follow the rows.
      Repo.query!(
        """
        INSERT INTO table_row_counts (table_id, row_count, next_number)
        SELECT $1, count(*) FILTER (WHERE alive), coalesce(max(number), 0) + 1
        FROM table_rows WHERE table_id = $1
        ON CONFLICT (table_id) DO UPDATE
          SET row_count = EXCLUDED.row_count, next_number = EXCLUDED.next_number
        """,
        [Ecto.UUID.dump!(table.id)]
      )

      fields =
        Repo.all(from field in Field, where: field.table_id == ^table.id and field.alive == true)

      by_name = for field <- fields, key = field_key(field), into: %{}, do: {key, field}

      options =
        for {key, field} <- by_name, field.type in [:select, :status, :multi_select], into: %{} do
          {key,
           Repo.all(
             from option in FieldOption,
               where: option.field_id == ^field.id,
               order_by: option.rank,
               select: option.id
           )}
        end

      users =
        Repo.all(
          from user in Backend.Accounts.WorkspaceUser,
            where: user.workspace_id == ^workspace.id,
            order_by: user.email
        )

      %{
        workspace: workspace,
        table: table,
        user: hd(users),
        users: users,
        fields: by_name,
        options: options
      }
    end
  end

  @field_keys %{
    "Name" => :title,
    "Notes" => :notes,
    "Description" => :description,
    "Score" => :score,
    "Estimate" => :estimate,
    "Done" => :done,
    "Due" => :due,
    "Meeting" => :meeting,
    "Priority" => :priority,
    "Stage" => :stage,
    "Tags" => :tags,
    "Owner" => :owner,
    "Links" => :links
  }

  defp field_key(%Field{type: type})
       when type in [:unique_id, :created_time, :created_by, :last_edited_time], do: type

  defp field_key(%Field{name: name}), do: Map.get(@field_keys, name)

  defp seed!(name, rows) do
    IO.puts("seeding #{rows} rows")
    started = System.monotonic_time(:millisecond)
    workspace = Backend.Workspaces.create_workspace!(%{name: name})

    users =
      for index <- 1..@users do
        Backend.DataCase.workspace_user_fixture!(workspace, %{
          email:
            "load-#{rows}-#{System.unique_integer([:positive])}-#{String.pad_leading("#{index}", 2, "0")}@example.local",
          name: "Load #{index}",
          account_type: "owner"
        })
      end
      |> Enum.sort_by(& &1.email)

    user = hd(users)
    root = Blocks.create_root_page!(workspace, user, "Root")
    table = Blocks.create_child!(root, user, %{type: :table, text: "Table"})

    Tables.ensure_required_fields!(workspace.id, user.id, table.id)

    create = fn label, type, config ->
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => label,
        "type" => type,
        "rank" => "b#{label}",
        "config" => config
      })
    end

    create.("Notes", "text", %{})
    create.("Description", "text", %{})
    create.("Score", "number", %{})
    create.("Estimate", "number", %{})
    create.("Done", "boolean", %{})
    create.("Due", "datetime", %{})
    create.("Meeting", "datetime", %{"includeTime" => true})
    priority = create.("Priority", "select", %{})
    create.("Stage", "status", %{})
    tags = create.("Tags", "multi_select", %{})
    create.("Owner", "person", %{})
    create.("Links", "relation", %{"targetTableId" => table.id, "cardinality" => "many"})

    add_options = fn field, count ->
      for index <- 1..count do
        Tables.create_field_option!(workspace.id, user.id, Ecto.UUID.generate(), %{
          "tableId" => table.id,
          "fieldId" => field.id,
          "name" => "Option #{index}",
          "rank" => "a#{String.pad_leading("#{index}", 2, "0")}"
        })
      end
    end

    add_options.(priority, 5)
    add_options.(tags, 10)

    fields =
      Repo.all(from field in Field, where: field.table_id == ^table.id and field.alive == true)

    by_name = for field <- fields, key = field_key(field), into: %{}, do: {key, field}
    bulk_insert!(workspace, table, users, by_name, rows)

    IO.puts("seeded in #{div(System.monotonic_time(:millisecond) - started, 1000)} s")
    existing(workspace, rows)
  end

  defp bulk_insert!(workspace, table, users, fields, rows) do
    id = &Ecto.UUID.dump!/1
    base = [id.(workspace.id), id.(table.id)]
    field = fn key -> id.(fields[key].id) end
    words = "ARRAY['#{Enum.join(@words, "','")}']"
    rows_of_table = "b.workspace_id = $1 AND b.table_id = $2"

    options = fn key ->
      Repo.all(
        from option in FieldOption,
          where: option.field_id == ^fields[key].id,
          order_by: option.rank,
          select: option.id
      )
      |> Enum.map(id)
    end

    # Every cell of a row (`Backend.Tables.RowValues`) in one document, so each row is
    # written once: `value` is a field's JSON value for row `b`, `where` which rows have one.
    uuids = fn ids ->
      "(ARRAY[" <> Enum.map_join(ids, ",", &"'#{Ecto.UUID.load!(&1)}'") <> "]::uuid[])"
    end

    priorities = uuids.(options.(:priority))
    stages = uuids.(options.(:stage))
    tag_options = uuids.(options.(:tags))
    people = uuids.(Enum.map(users, &id.(&1.id)))

    cells = [
      {:notes,
       "to_jsonb((#{words})[1 + abs(hashtext(b.id::text)) % 10] || ' notes ' || (b.rank / 1024))",
       "TRUE", :text},
      {:description,
       "to_jsonb((SELECT string_agg((#{words})[1 + abs(hashtext(b.id::text || g::text)) % 10], ' ') FROM generate_series(1, 30) AS g))",
       "abs(hashtext(b.id::text || 'd')) % 2 = 0", :text},
      {:score, "to_jsonb(abs(hashtext(b.id::text || 's')) % 1000)",
       "abs(hashtext(b.id::text || 'sp')) % 10 <> 0", :number},
      {:estimate, "to_jsonb((abs(hashtext(b.id::text || 'e')) % 1000) / 10.0)",
       "abs(hashtext(b.id::text || 'ep')) % 10 < 6", :number},
      {:done, "to_jsonb(abs(hashtext(b.id::text || 'b')) % 2 = 0)",
       "abs(hashtext(b.id::text || 'bp')) % 10 < 8", nil},
      {:due,
       "jsonb_build_object('start', to_char(date '2026-01-01' + abs(hashtext(b.id::text || 'd')) % 365, 'YYYY-MM-DD'))",
       "abs(hashtext(b.id::text || 'dp')) % 100 < 85", :datetime},
      {:meeting,
       "jsonb_build_object('start', to_char(timestamp '2026-01-01' + (abs(hashtext(b.id::text || 'm')) % 525600) * interval '1 minute', 'YYYY-MM-DD\"T\"HH24:MI:SS.US\"Z\"'))",
       "abs(hashtext(b.id::text || 'mp')) % 10 < 3", :datetime},
      {:priority, "to_jsonb((#{priorities}[1 + abs(hashtext(b.id::text || 'p')) % 5])::text)",
       "abs(hashtext(b.id::text || 'pp')) % 10 <> 0", nil},
      {:stage, "to_jsonb((#{stages}[1 + abs(hashtext(b.id::text || 'st')) % 3])::text)", "TRUE",
       nil},
      {:tags,
       """
       (SELECT jsonb_agg(picked.o ORDER BY picked.k)
        FROM (SELECT DISTINCT ON (o) o, k
              FROM generate_series(1, abs(hashtext(b.id::text || 't')) % 4) AS k,
                LATERAL (SELECT (#{tag_options}[1 + abs(hashtext(b.id::text || k::text)) % 10])::text AS o) AS option
              ORDER BY o, k) AS picked)
       """, "abs(hashtext(b.id::text || 't')) % 4 > 0", nil},
      {:owner,
       "jsonb_build_array((#{people}[1 + abs(hashtext(b.id::text || 'o')) % #{@users}])::text)",
       "abs(hashtext(b.id::text || 'op')) % 10 <> 0", nil}
    ]

    field_text = fn key -> "'#{fields[key].id}'" end

    document =
      Enum.map_join(cells, ",\n", fn {key, value, where, _sort} ->
        "#{field_text.(key)}, CASE WHEN #{where} THEN #{value} END"
      end)

    statements = [
      {"pages",
       """
       INSERT INTO blocks (id, workspace_id, type, alive, parent_id, children, properties, text, text_spans,
                           created_by, updated_by, inserted_at, updated_at, table_row, space_id, permission_mode)
       SELECT gen_random_uuid(), $1, 'page', TRUE, $2, '{}', '{}',
              title, jsonb_build_array(jsonb_build_object('insert', title)),
              u, u, ts, ts + (n % 97) * interval '1 hour', TRUE, $3, 'inherit'
       FROM generate_series(1, $4) AS n,
            LATERAL (SELECT ($5::uuid[])[1 + n % #{@users}] AS u,
                            'Task ' || n || ' ' || (#{words})[1 + n % 10] AS title,
                            timestamp '2025-01-01' + (n % 525600) * interval '1 minute' AS ts) AS l
       """, base ++ [id.(table.space_id), rows, Enum.map(users, &id.(&1.id))]},
      {"rows",
       """
       INSERT INTO table_rows (id, workspace_id, table_id, rank, number, title, created_at,
                               created_by, updated_at, updated_by)
       SELECT p.id, $1, $2, 1024 * row_number() OVER (ORDER BY p.inserted_at, p.id),
              row_number() OVER (ORDER BY p.inserted_at, p.id), p.text, p.inserted_at,
              p.created_by, p.updated_at, p.updated_by
       FROM blocks AS p WHERE p.workspace_id = $1 AND p.parent_id = $2 AND p.table_row
       """, base},
      {"cells",
       """
       UPDATE table_rows AS b SET cell_values = jsonb_strip_nulls(jsonb_build_object(#{document}))
       WHERE #{rows_of_table}
       """, base},
      {"links",
       """
       UPDATE table_rows AS b SET cell_values = b.cell_values || jsonb_build_object($3::text, jsonb_build_array(t.id))
       FROM table_rows AS t
       WHERE #{rows_of_table} AND abs(hashtext(b.id::text || 'lp')) % 10 < 3
         AND t.table_id = $2 AND t.rank = 1024 * (1 + abs(hashtext(b.id::text || 'l')) % $4)
       """, base ++ [Ecto.UUID.load!(field.(:links)), rows]},
      {"counts",
       """
       INSERT INTO table_row_counts (table_id, row_count, next_number)
       SELECT $2, count(*), max(number) + 1 FROM table_rows WHERE workspace_id = $1 AND table_id = $2
       ON CONFLICT (table_id) DO UPDATE
         SET row_count = EXCLUDED.row_count, next_number = EXCLUDED.next_number
       """, base}
    ]

    # A direct connection: the sandbox pool drops connections held longer than two minutes.
    {:ok, conn} =
      Repo.config()
      |> Keyword.take([:hostname, :port, :username, :password, :database])
      |> Keyword.put(:timeout, :infinity)
      |> Postgrex.start_link()

    {:ok, _} =
      Postgrex.transaction(
        conn,
        fn conn ->
          # Skips triggers such as ownership validation; the generated data is consistent.
          Postgrex.query!(conn, "SET LOCAL session_replication_role = replica", [])

          for {label, sql, params} <- statements do
            {micros, result} =
              :timer.tc(fn -> Postgrex.query!(conn, sql, params, timeout: :infinity) end)

            IO.puts("  #{label}: #{result.num_rows} rows in #{div(micros, 1000)} ms")
            # Later statements join the new rows; give the planner their statistics.
            if label in ["pages", "rows"],
              do: Postgrex.query!(conn, "ANALYZE blocks, table_rows", [], timeout: :infinity)
          end

          {micros, count} = :timer.tc(fn -> put_text_states!(conn, base) end)
          IO.puts("  text states: #{count} rows in #{div(micros, 1000)} ms")
        end,
        timeout: :infinity
      )

    Postgrex.query!(conn, "ANALYZE", [], timeout: :infinity)
    GenServer.stop(conn)
  end

  @doc """
  Loro states can't be built in SQL: renders them from the titles of the table's rows inserted
  with `conn`, in chunks. The number of rows.
  """
  def put_text_states!(conn, [workspace_id, table_id]) do
    Postgrex.query!(
      conn,
      "SELECT id, text FROM blocks WHERE workspace_id = $1 AND parent_id = $2 AND type = 'page'",
      [workspace_id, table_id],
      timeout: :infinity
    ).rows
    |> Enum.chunk_every(20_000)
    # Rendered on every scheduler, written one chunk at a time.
    |> Task.async_stream(
      fn chunk ->
        chunk
        |> Enum.map(fn [id, text] -> {id, Backend.TextCrdt.put_plain_text(text).text_state} end)
        |> Enum.unzip()
      end,
      timeout: :infinity
    )
    |> Enum.reduce(0, fn {:ok, {ids, states}}, count ->
      Postgrex.query!(
        conn,
        "UPDATE blocks SET text_state = s.state FROM unnest($1::uuid[], $2::bytea[]) AS s(id, state) WHERE blocks.id = s.id",
        [ids, states],
        timeout: :infinity
      )

      count + length(ids)
    end)
  end
end
