defmodule Backend.AppsLoadTest do
  @moduledoc """
  Apps (`Backend.Apps`, `Backend.Functions`) as they're expected to be used: many small apps,
  each used by a few people now and then, and a few big ones, used by many people at once.
  People without programming experience build them with an LLM, so half of the apps are
  written carelessly: the same functions, written the way such code often is.

      test/load/apps_load.sh

  runs it on a Postgres of its own with `pg_stat_statements` and `auto_explain`. The apps are
  seeded once into a template database (`LOAD_MODE=seed`); each run starts from a copy of it
  (`LOAD_MODE=run`). Sizes:

    * `LOAD_SMALL_APPS` (500), `LOAD_SMALL_ROWS` ("100,2000": the range), `LOAD_SMALL_PEOPLE`
      ("1,5"), `LOAD_SMALL_THINK_MS` (5000: the mean time between a person's calls at full
      load);
    * `LOAD_BIG_APPS` (3), `LOAD_BIG_ROWS` (200000), `LOAD_BIG_PEOPLE` (200), `LOAD_BIG_WRITERS`
      (50), `LOAD_BIG_THINK_MS` (1000 for writers; the others call 30 times as rarely);
    * `LOAD_STEPS` ("0.03125,0.0625,0.125,0.25,0.5,1": the shares of full load, in turn),
      `LOAD_STEP_SECONDS` (30), `LOAD_WARMUP_SECONDS` (15: everyone subscribes, nobody calls).

  Every person keeps their app's live queries open and calls its functions, more often step
  by step, so the report shows where latency breaks. A carefully written app reads through
  indexes with limits; a careless one:

    1. reads the whole table and filters it in JS (`list`, `mine`, `setStatus`, `archive`);
    2. reads rows one at a time in a loop (`details`);
    3. writes in a loop, one awaited write after another (`importItems`, `archive`);
    4. keeps a counter in one row that every `add` writes;
    5. returns whole tables to live queries (`list`, `mine`);
    6. shows the last edited rows (`recent`), a result every write changes;
    7. calls `recent` every 2 s at full load instead of subscribing to it;
    8. renames on every keystroke.

  Phases: the small apps alone, the big ones alone, then both. For each, the report
  (`tmp/apps_load.md`) has per step the calls' rate and latencies and the waits for a
  connection and a JS runner; per function the queries and retries; live query results; the
  top statements of `pg_stat_statements` and the slowest plans `auto_explain` logged.
  """

  use ExUnit.Case
  import Ecto.Query

  alias Backend.{Accounts, Apps, Blocks, Functions, LiveQueries, LoadFixture, Permissions}
  alias Backend.{Repo, Tables}
  alias Backend.Blocks.Block
  alias Backend.Permissions.Role
  alias Backend.Tables.RowIndexes

  @moduletag :load
  @moduletag timeout: :infinity

  @statuses ~w(Todo Doing Done Archived)
  @call_timeout 60_000
  @poll_ms 2_000
  @known_ids 200
  @small_per_workspace 5

  @clean """
  export const list = appQuery(async (ctx) =>
    ctx.db.query("Items").withIndex("by_status", (q) => q.eq("Status", "Todo")).take(20),
  );

  export const mine = appQuery(async (ctx) => ctx.db.query("My items").take(20));

  export const recent = appQuery(async (ctx) => ctx.db.query("Items").order("desc").take(20));

  export const details = appQuery(async (ctx, { ids }) => Promise.all(ids.map((id) => ctx.db.get(id))));

  export const add = appMutation(async (ctx, { name }) =>
    ctx.db.insert("Items", { Name: name, Status: "Todo", Owner: [ctx.auth.id], Score: 0 }),
  );

  export const setStatus = appMutation(async (ctx, { id, status }) => {
    if (!(await ctx.db.get(id))) throw new Error("No such item");
    await ctx.db.patch(id, { Status: status });
  });

  export const rename = appMutation(async (ctx, { id, name }) => {
    await ctx.db.patch(id, { Name: name });
  });

  export const archive = appMutation(async (ctx) => {
    const done = await ctx.db.query("Items").withIndex("by_status", (q) => q.eq("Status", "Done")).take(50);
    await Promise.all(done.map((row) => ctx.db.patch(row._id, { Status: "Archived" })));
    return done.length;
  });

  export const importItems = appMutation(async (ctx, { names }) =>
    Promise.all(names.map((name) => ctx.db.insert("Items", { Name: name, Status: "Todo", Owner: [ctx.auth.id] }))),
  );
  """

  @sloppy """
  async function everything(ctx) {
    return await ctx.db.query("Items").collect();
  }

  export const list = appQuery(async (ctx) => (await everything(ctx)).filter((row) => row.Status === "Todo"));

  export const mine = appQuery(async (ctx) =>
    (await everything(ctx)).filter((row) => (row.Owner ?? []).includes(ctx.auth.id)),
  );

  export const recent = appQuery(async (ctx) => ctx.db.query("Items").withIndex("by_edited").order("desc").take(20));

  export const details = appQuery(async (ctx, { ids }) => {
    const rows = [];
    for (const id of ids) rows.push(await ctx.db.get(id));
    return rows;
  });

  export const add = appMutation(async (ctx, { name }) => {
    const id = await ctx.db.insert("Items", {
      Name: name, Status: "Todo", Owner: [ctx.auth.id], Score: 0, Edited: Date.now(),
    });
    const [stats] = await ctx.db.query("Stats").collect();
    await ctx.db.patch(stats._id, { Score: (stats.Score ?? 0) + 1 });
    return id;
  });

  export const setStatus = appMutation(async (ctx, { id, status }) => {
    const row = (await everything(ctx)).find((row) => row._id === id);
    if (!row) throw new Error("No such item");
    await ctx.db.patch(id, { Status: status, Edited: Date.now() });
  });

  export const rename = appMutation(async (ctx, { id, name }) => {
    const row = await ctx.db.get(id);
    if (!row) throw new Error("No such item");
    await ctx.db.patch(id, { Name: name, Edited: Date.now() });
  });

  export const archive = appMutation(async (ctx) => {
    let count = 0;
    for (const row of await everything(ctx)) {
      if (row.Status === "Done") {
        await ctx.db.patch(row._id, { Status: "Archived", Edited: Date.now() });
        count++;
      }
    }
    return count;
  });

  export const importItems = appMutation(async (ctx, { names }) => {
    const ids = [];
    for (const name of names) {
      ids.push(await ctx.db.insert("Items", { Name: name, Status: "Todo", Owner: [ctx.auth.id], Edited: Date.now() }));
    }
    return ids;
  });
  """

  test "many small apps and a few big ones, half of them written carelessly" do
    config = config()
    Repo.query!("CREATE EXTENSION IF NOT EXISTS pg_stat_statements")

    case System.get_env("LOAD_MODE", "run") do
      "seed" ->
        {micros, _} = :timer.tc(fn -> store!(seed_small!(config), seed_big!(config)) end)
        Repo.query!("ANALYZE", [], timeout: :infinity)
        IO.puts("seeded in #{div(micros, 1_000_000)} s")

      "single" ->
        single!()

      "trace" ->
        trace!()

      "client" ->
        client!()

      "run" ->
        {small, big} = load!()
        {:ok, _} = Task.Supervisor.start_link(name: __MODULE__.Calls)
        attach_telemetry!()

        only = System.get_env("LOAD_PHASES", "small,big,both") |> String.split(",")

        phases =
          for {key, name, apps} <- [
                {"small", "Small apps", small},
                {"big", "Big apps", big},
                {"both", "Both", small ++ big}
              ],
              key in only,
              apps != [] do
            run_phase!(name, apps, config)
          end

        report = report(config, small, big, phases)
        File.mkdir_p!("tmp")
        File.write!("tmp/apps_load.md", report)
        IO.puts("\n" <> report)
    end
  end

  # --- configuration ----------------------------------------------------------------------

  defp config do
    %{
      small_apps: env_int("LOAD_SMALL_APPS", 500),
      small_rows: env_range("LOAD_SMALL_ROWS", "100,2000"),
      small_people: env_range("LOAD_SMALL_PEOPLE", "1,5"),
      small_think: env_int("LOAD_SMALL_THINK_MS", 5_000),
      big_apps: env_int("LOAD_BIG_APPS", 3),
      big_rows: env_int("LOAD_BIG_ROWS", 200_000),
      big_people: env_int("LOAD_BIG_PEOPLE", 200),
      big_writers: env_int("LOAD_BIG_WRITERS", 50),
      big_think: env_int("LOAD_BIG_THINK_MS", 1_000),
      steps:
        "LOAD_STEPS"
        |> System.get_env("0.03125,0.0625,0.125,0.25,0.5,1")
        |> String.split(",")
        |> Enum.map(&(&1 |> Float.parse() |> elem(0))),
      step_ms: env_int("LOAD_STEP_SECONDS", 30) * 1_000,
      warmup_ms: env_int("LOAD_WARMUP_SECONDS", 15) * 1_000,
      container: System.get_env("LOAD_PG_CONTAINER"),
      pool_size: Repo.config()[:pool_size],
      runners: Backend.Functions.Runners.count()
    }
  end

  defp env_int(name, default),
    do: name |> System.get_env("#{default}") |> String.to_integer()

  defp env_range(name, default) do
    [low, high] =
      name |> System.get_env(default) |> String.split(",") |> Enum.map(&String.to_integer/1)

    low..high
  end

  # Each function alone on an idle backend: 20 calls in a row, their latency and the Postgres
  # statements they make (`pg_stat_statements`, top level), for a small app of about 1000 rows
  # and a big one, clean and careless. Written to `tmp/apps_single.md`.
  defp single! do
    {small, big} = seeded()

    near = fn style ->
      small |> Enum.filter(&(&1.style == style)) |> Enum.min_by(&abs(&1.rows - 1000))
    end

    apps = [near.(:clean), near.(:sloppy)] ++ Enum.sort_by(big, &(&1.style != :clean))
    # Only these: code written to every app would wake every workspace's delivery.
    refresh!(apps)
    runs = 20

    count = fn ->
      [[calls]] =
        Repo.query!("""
        SELECT coalesce(sum(calls), 0)::bigint FROM pg_stat_statements
        WHERE toplevel AND dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
          AND query NOT LIKE '%pg_stat_statements%'
        """).rows

      calls
    end

    rows =
      for app <- apps,
          person = hd(app.people),
          {name, kind, args} <- [
            {"list", :query, fn _ -> %{} end},
            {"mine", :query, fn _ -> %{} end},
            {"recent", :query, fn _ -> %{} end},
            {"details", :query, fn _ -> %{"ids" => Enum.take(app.ids, 20)} end},
            {"add", :mutation, fn _ -> %{"name" => "Item"} end},
            {"setStatus", :mutation,
             fn i ->
               %{"id" => Enum.at(app.ids, i), "status" => Enum.at(~w(Todo Doing Done), rem(i, 3))}
             end},
            {"rename", :mutation,
             fn i -> %{"id" => Enum.at(app.ids, i), "name" => "Renamed #{i}"} end},
            {"importItems", :mutation,
             fn _ -> %{"names" => for(i <- 1..100, do: "Imported #{i}")} end},
            {"archive", :mutation, fn _ -> %{} end}
          ] do
        Repo.query!("SELECT pg_stat_statements_reset()")
        before = count.()

        outcomes =
          for i <- 0..(runs - 1) do
            {micros, result} =
              :timer.tc(fn ->
                case kind do
                  :query -> Functions.query(person, app.id, name, args.(i))
                  :mutation -> Functions.mutate(person, app.id, name, args.(i))
                end
              end)

            {micros, result}
          end

        # Less the count's own statement.
        made = count.() - before - 1

        if System.get_env("LOAD_SINGLE_TOP") && made / runs > 100 do
          Repo.query!("""
          SELECT calls, left(regexp_replace(query, '\\s+', ' ', 'g'), 140) FROM pg_stat_statements
          WHERE toplevel AND dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
          ORDER BY calls DESC LIMIT 6
          """).rows
          |> Enum.each(fn [calls, query] -> IO.puts("    #{calls} #{query}") end)
        end

        times = outcomes |> Enum.map(&elem(&1, 0)) |> Enum.sort()
        errors = for {_, {:error, message}} <- outcomes, do: message

        error =
          if errors == [],
            do: "0",
            else: "#{length(errors)} (#{String.slice(hd(errors), 0, 100)})"

        row =
          "| #{app.size} (#{app.rows} rows) | #{app.style} | #{name} | #{ms(Enum.at(times, div(runs, 2)))} | #{ms(List.last(times))} | #{round1(made / runs)} | #{error} |"

        IO.puts(row)
        row
      end

    File.mkdir_p!("tmp")

    File.write!(
      "tmp/apps_single.md",
      "| app | style | function | p50 ms | max ms | Postgres statements per call | errors |\n|---|---|---|---|---|---|---|\n" <>
        Enum.join(rows, "\n") <> "\n"
    )
  end

  # The editor's reads and writes of an app's table, without its functions, one at a time on
  # an idle backend, by the workspace's owner: keeping the table on the device
  # (`Backend.TableSync`: every part, then the changes after a write), a page of a view as the
  # server reads it, and the editor's row commands as it submits them
  # (`Backend.Operations.submit!/2`, authorized first). For a small table of about 1000 rows
  # and a big one. Written to `tmp/apps_client.md`.
  defp client! do
    {small, big} = seeded()
    small_app = small |> Enum.filter(&(&1.style == :clean)) |> Enum.min_by(&abs(&1.rows - 1000))
    runs = 20

    rows =
      for app <- [small_app, Enum.find(big, &(&1.style == :clean))],
          {name, call} <- client_calls(app),
          do: client_row(app, name, call, runs)

    File.mkdir_p!("tmp")

    File.write!(
      "tmp/apps_client.md",
      "| table | call | p50 ms | max ms | Postgres statements per call |\n|---|---|---|---|---|\n" <>
        Enum.join(rows, "\n") <> "\n"
    )
  end

  defp client_row(app, name, call, runs) do
    Repo.query!("SELECT pg_stat_statements_reset()")
    before = statements_made()
    times = for i <- 0..(runs - 1), do: i |> call.() |> elem(0)
    # Less the count's own statement.
    made = statements_made() - before - 1
    times = Enum.sort(times)

    if System.get_env("LOAD_CLIENT_TOP") do
      Repo.query!("""
      SELECT calls, left(regexp_replace(query, '\\s+', ' ', 'g'), 160) FROM pg_stat_statements
      WHERE toplevel AND dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
      ORDER BY calls DESC LIMIT 8
      """).rows
      |> Enum.each(fn [calls, query] -> IO.puts("    #{calls} #{query}") end)
    end

    row =
      "| #{app.size} (#{app.rows} rows) | #{name} | #{ms(Enum.at(times, div(runs, 2)))} | #{ms(List.last(times))} | #{round1(made / runs)} |"

    IO.puts(row)
    row
  end

  defp statements_made do
    [[calls]] =
      Repo.query!("""
      SELECT coalesce(sum(calls), 0)::bigint FROM pg_stat_statements
      WHERE toplevel AND dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
        AND query NOT LIKE '%pg_stat_statements%'
      """).rows

    calls
  end

  # Each call: `fn i -> {microseconds, result} end`, set up outside the timing.
  defp client_calls(app) do
    workspace = Backend.Workspaces.get_workspace!(app.workspace_id)

    owner =
      Repo.one!(
        from member in Accounts.WorkspaceUser,
          where: member.workspace_id == ^app.workspace_id and member.account_type == "owner",
          limit: 1
      )

    table_id = Repo.get!(Backend.Tables.Row, hd(app.ids)).table_id
    fields = Tables.table_fields(app.workspace_id, table_id)
    title = Enum.find(fields, &(&1.type == :title))
    status = Enum.find(fields, &(&1.name == "Status"))

    doing =
      Repo.one!(
        from option in Backend.Tables.FieldOption,
          where: option.field_id == ^status.id and option.name == "Doing" and option.alive
      )

    view =
      Repo.one!(
        from view in Block,
          where:
            view.type == :table_view and view.text == "Items" and
              fragment("?->>'tableBlockId' = ?", view.properties, ^table_id),
          limit: 1
      )

    submit = fn operations ->
      payload = %{
        "workspaceId" => app.workspace_id,
        "requestId" => Ecto.UUID.generate(),
        "deviceId" => "load-client",
        "transactions" => [
          %{
            "clientTransactionId" => Ecto.UUID.generate(),
            "clientCreatedAt" => DateTime.to_iso8601(DateTime.utc_now()),
            "operations" => operations
          }
        ]
      }

      :ok = Backend.Authz.authorize_transactions(owner, workspace, payload)
      Backend.Operations.submit!(payload, owner)
    end

    cell = fn row_id, field_id, value ->
      %{
        "command" => "setTableCell",
        "pointer" => %{
          "table" => "table_cell",
          "id" => "#{row_id}:#{field_id}",
          "workspaceId" => app.workspace_id
        },
        "path" => [],
        "args" => %{
          "tableId" => table_id,
          "rowId" => row_id,
          "fieldId" => field_id,
          "value" => value
        }
      }
    end

    row_command = fn command, row_id ->
      %{
        "command" => command,
        "pointer" => %{"table" => "block", "id" => row_id, "workspaceId" => app.workspace_id},
        "path" => [],
        "args" => %{"tableId" => table_id}
      }
    end

    sync_all = fn ->
      Stream.unfold({nil, true}, fn
        {_after, false} ->
          nil

        {after_id, true} ->
          {:ok, part} = Backend.TableSync.load(owner, table_id, after_id, 2_000)
          {part, {part.after, part.hasMore}}
      end)
      |> Enum.to_list()
    end

    {:ok, %{cursor: cursor}} = Backend.TableSync.load(owner, table_id, nil, 1)
    created = for _ <- 1..20, do: Ecto.UUID.generate()

    [
      {"sync the whole table", fn _ -> :timer.tc(sync_all) end},
      {"changes after one cell write",
       fn i ->
         submit.([cell.(Enum.at(app.ids, i), status.id, doing.id)])
         :timer.tc(fn -> {:ok, _} = Backend.TableSync.changes(owner, table_id, cursor) end)
       end},
      {"view page (50 rows)",
       fn _ ->
         :timer.tc(fn ->
           {:ok, _} =
             Tables.query_rows_for_user(
               Repo.get!(Block, table_id),
               %{"viewId" => view.id, "limit" => 50},
               owner
             )
         end)
       end},
      {"create row",
       fn i ->
         :timer.tc(fn -> submit.([row_command.("createTableRow", Enum.at(created, i))]) end)
       end},
      {"set status",
       fn i -> :timer.tc(fn -> submit.([cell.(Enum.at(app.ids, i), status.id, doing.id)]) end) end},
      {"rename",
       fn i ->
         :timer.tc(fn -> submit.([cell.(Enum.at(app.ids, i), title.id, "Renamed #{i}")]) end)
       end},
      {"delete row",
       fn i ->
         :timer.tc(fn -> submit.([row_command.("deleteTableRow", Enum.at(created, i))]) end)
       end}
    ]
  end

  # One call of each careful function, after one to warm up, on the small app nearest 1000 rows
  # and a big one: each statement it makes with the code that made it. Written to
  # `tmp/apps_trace.md`.
  defp trace! do
    {small, big} = seeded()

    apps = [
      small |> Enum.filter(&(&1.style == :clean)) |> Enum.min_by(&abs(&1.rows - 1000)),
      Enum.find(big, &(&1.style == :clean))
    ]

    refresh!(apps)
    table = :ets.new(:apps_trace, [:public, :ordered_set])

    :telemetry.attach(
      "apps-trace",
      [:backend, :repo, :query],
      fn _event, measurements, metadata, _config ->
        if :ets.lookup(table, :on) != [] do
          {_, stack} = Process.info(self(), :current_stacktrace)

          frames =
            for {module, fun, arity, location} <- stack,
                name = inspect(module),
                String.starts_with?(name, "Backend."),
                name not in ["Backend.Repo", "Backend.AppsLoadTest"],
                do:
                  "#{String.replace_prefix(name, "Backend.", "")}.#{fun}/#{arity}:#{location[:line]}"

          frames =
            if self() == :ets.lookup_element(table, :on, 2),
              do: frames,
              else: ["(other)" | frames]

          micros = System.convert_time_unit(measurements[:total_time] || 0, :native, :microsecond)
          sql = metadata.query |> String.replace(~r/\s+/, " ") |> String.slice(0, 160)
          :ets.insert(table, {System.unique_integer([:monotonic]), micros, frames, sql})
        end
      end,
      nil
    )

    sections =
      for app <- apps,
          person = hd(app.people),
          {name, kind, args} <- trace_calls(app),
          System.get_env("LOAD_TRACE_ONLY") in [nil, name] do
        call = fn ->
          case kind do
            :query -> Functions.query(person, app.id, name, args)
            :mutation -> Functions.mutate(person, app.id, name, args)
          end
        end

        call.()
        Process.sleep(1_500)
        :ets.delete_all_objects(table)
        :ets.insert(table, {:on, self()})
        repeat = String.to_integer(System.get_env("LOAD_TRACE_REPEAT", "1"))

        {micros, result} =
          :timer.tc(fn -> Enum.map(1..repeat, fn _ -> call.() end) |> List.last() end)

        # What follows a commit, in other processes.
        Process.sleep(String.to_integer(System.get_env("LOAD_TRACE_TAIL_MS", "1500")))
        :ets.delete(table, :on)
        rows = for {key, _, _, _} = row <- :ets.tab2list(table), is_integer(key), do: row
        others = Enum.count(rows, fn {_, _, frames, _} -> List.first(frames) == "(other)" end)

        groups =
          rows
          |> Enum.group_by(fn {_, _, frames, _} -> frames |> Enum.take(3) |> Enum.join(" < ") end)
          |> Enum.sort_by(fn {_, rows} -> -length(rows) end)
          |> Enum.map(fn {frames, [{_, _, _, sql} | _] = rows} ->
            ms = rows |> Enum.map(&elem(&1, 1)) |> Enum.sum()
            "| #{length(rows)} | #{ms(ms)} | #{frames} | `#{String.replace(sql, "|", "\\|")}` |"
          end)

        outcome =
          if match?({:ok, _}, result), do: "ok", else: inspect(result) |> String.slice(0, 200)

        IO.puts(
          "#{app.size} #{name}: #{length(rows)} statements (#{others} in other processes), #{ms(micros)} ms"
        )

        """
        ## #{app.size} (#{app.rows} rows): #{name}

        #{length(rows)} statements (#{others} in other processes), #{ms(micros)} ms, #{outcome}

        | statements | ms | code | first statement |
        |---|---|---|---|
        #{Enum.join(groups, "\n")}
        """
      end

    File.mkdir_p!("tmp")
    File.write!("tmp/apps_trace.md", Enum.join(sections, "\n"))
  end

  defp trace_calls(app) do
    [
      {"list", :query, %{}},
      {"mine", :query, %{}},
      {"recent", :query, %{}},
      {"details", :query, %{"ids" => Enum.take(app.ids, 20)}},
      {"add", :mutation, %{"name" => "Item"}},
      {"setStatus", :mutation, %{"id" => Enum.at(app.ids, 3), "status" => "Doing"}},
      {"rename", :mutation, %{"id" => Enum.at(app.ids, 4), "name" => "Renamed"}},
      {"importItems", :mutation, %{"names" => for(i <- 1..100, do: "Imported #{i}")}},
      {"archive", :mutation, %{}}
    ]
  end

  # The seeded apps, kept in the database the template is made of.
  defp store!(small, big) do
    Repo.query!("CREATE TABLE apps_load (apps bytea NOT NULL)")
    Repo.query!("INSERT INTO apps_load VALUES ($1)", [:erlang.term_to_binary({small, big})])
  end

  # The apps run their functions as written here now, not as they were seeded.
  defp seeded do
    [[apps]] = Repo.query!("SELECT apps FROM apps_load").rows
    :erlang.binary_to_term(apps)
  end

  defp load! do
    {small, big} = seeded()
    refresh!(small ++ big)
    {small, big}
  end

  defp refresh!(apps) do
    for {style, source} <- [clean: @clean, sloppy: @sloppy] do
      ids = for app <- apps, app.style == style, do: Ecto.UUID.dump!(app.id)

      Repo.query!(
        "UPDATE blocks SET properties = jsonb_set(properties, '{functions}', to_jsonb($2::text)) WHERE id = ANY($1)",
        [ids, source],
        timeout: :infinity
      )
    end
  end

  # --- seeding ------------------------------------------------------------------------------

  # Every other app careless, starting with a careless one.
  defp style(index), do: if(rem(index, 2) == 0, do: :sloppy, else: :clean)

  defp seed_small!(%{small_apps: 0}), do: []

  defp seed_small!(config) do
    IO.puts("seeding #{config.small_apps} small apps")
    :rand.seed(:exsss, {1, 2, 3})

    plans =
      for index <- 0..(config.small_apps - 1) do
        %{
          index: index,
          style: style(index),
          rows: Enum.random(config.small_rows),
          people: Enum.random(config.small_people)
        }
      end

    plans
    |> Enum.chunk_every(@small_per_workspace)
    |> Task.async_stream(
      fn chunk ->
        space = workspace!("Small apps #{hd(chunk).index}")

        for plan <- chunk do
          people = people!(space.workspace, plan.people, "small-#{plan.index}")
          create_app!(space, people, plan.style, plan.rows, :small, plan.index)
        end
      end,
      max_concurrency: 4,
      timeout: :infinity
    )
    |> Enum.flat_map(fn {:ok, apps} -> apps end)
  end

  defp seed_big!(%{big_apps: 0}), do: []

  defp seed_big!(config) do
    for index <- 0..(config.big_apps - 1) do
      IO.puts("seeding big app #{index + 1} of #{config.big_apps}")
      space = workspace!("Big app #{index}")

      people =
        1..config.big_people
        |> Enum.chunk_every(50)
        |> Task.async_stream(
          fn chunk -> people!(space.workspace, length(chunk), "big-#{index}-#{hd(chunk)}") end,
          timeout: :infinity
        )
        |> Enum.flat_map(fn {:ok, people} -> people end)

      create_app!(space, people, style(index), config.big_rows, :big, index)
    end
  end

  defp workspace!(name) do
    {:ok, {owner, workspace, _identity, root}} =
      Accounts.register_workspace(%{
        name: name,
        email: "owner-#{System.unique_integer([:positive])}@example.local",
        password: "very-secure-password",
        workspace_name: name
      })

    %{owner: owner, workspace: workspace, root: root}
  end

  defp people!(workspace, count, prefix) do
    for index <- 1..count do
      {:ok, {person, _identity}} =
        Accounts.register_workspace_user(workspace, %{
          name: "Person #{index}",
          email: "#{prefix}-#{index}-#{System.unique_integer([:positive])}@example.local",
          password: "very-secure-password",
          account_type: "member"
        })

      person
    end
  end

  defp create_app!(space, people, style, rows, size, index) do
    %{owner: owner, workspace: workspace, root: root} = space
    workspace_id = workspace.id

    table = fn name ->
      Blocks.create_child!(Repo.get!(Block, root.id), owner, %{type: :table, text: name})
    end

    field = fn table, name, type ->
      Tables.create_field!(workspace_id, owner.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => name,
        "type" => type,
        "rank" => "b#{name}",
        "config" => %{}
      })
    end

    items = table.("Items")
    Tables.ensure_required_fields!(workspace_id, owner.id, items.id)
    status = field.(items, "Status", "select")

    options =
      for {name, rank} <- Enum.with_index(@statuses) do
        Tables.create_field_option!(workspace_id, owner.id, Ecto.UUID.generate(), %{
          "tableId" => items.id,
          "fieldId" => status.id,
          "name" => name,
          "rank" => "a#{rank}"
        }).id
      end

    person = field.(items, "Owner", "person")
    score = field.(items, "Score", "number")
    edited = field.(items, "Edited", "number")

    stats = table.("Stats")
    Tables.ensure_required_fields!(workspace_id, owner.id, stats.id)
    total = field.(stats, "Score", "number")

    row =
      Tables.create_row!(workspace_id, owner.id, Ecto.UUID.generate(), %{"tableId" => stats.id})

    Tables.set_cell!(workspace_id, owner.id, %{
      "tableId" => stats.id,
      "rowId" => row.id,
      "fieldId" => total.id,
      "value" => "0"
    })

    seed_rows!(
      Repo.get!(Block, items.id),
      owner,
      people,
      %{options: options, status: status, person: person, score: score, edited: edited},
      rows
    )

    RowIndexes.declare!(workspace_id, items.id, "by_status", [status.id])
    RowIndexes.declare!(workspace_id, items.id, "by_edited", [edited.id])

    view = fn table, name, properties ->
      Blocks.create_child!(Repo.get!(Block, table.id), owner, %{
        type: :table_view,
        text: name,
        properties: Map.merge(%{"viewType" => "grid", "tableBlockId" => table.id}, properties)
      })
    end

    views = [
      view.(items, "Items", %{}),
      view.(items, "My items", %{
        "filter" => %{
          "fieldId" => person.id,
          "operator" => "contains",
          "value" => %{"dynamic" => "current_user"}
        }
      }),
      view.(stats, "Stats", %{})
    ]

    {fn_hash, _} =
      Backend.Apps.Blobs.put_blob!(workspace_id, if(style == :clean, do: @clean, else: @sloppy))

    app =
      Blocks.create_child!(Repo.get!(Block, root.id), owner, %{
        type: :app,
        text: "Items app #{index}",
        properties: %{
          "uiHashes" => %{},
          "tables" => [
            %{"alias" => "Items", "tableId" => items.id},
            %{"alias" => "Stats", "tableId" => stats.id}
          ],
          "functionsHash" => fn_hash
        }
      })

    # The app reads and writes the database; its people may use it.
    {:ok, %{user: app_user}} = Apps.open(owner, app.id)
    role = fn key -> Repo.get_by!(Role, workspace_id: workspace_id, seed_key: key).id end

    bind = fn principal, role, scope ->
      {:ok, _} =
        Permissions.create_binding(owner, workspace, %{
          principalType: "user",
          principalId: principal,
          roleId: role,
          scopeType: "resource",
          scopeId: scope
        })
    end

    bind.(app_user.id, role.("editor"), items.id)
    bind.(app_user.id, role.("editor"), stats.id)
    for person <- people, do: bind.(person.id, role.("viewer"), app.id)

    ids =
      Repo.query!(
        "SELECT id::text FROM blocks WHERE parent_id = $1 AND type = 'page' ORDER BY random() LIMIT $2",
        [Ecto.UUID.dump!(items.id), @known_ids]
      ).rows
      |> List.flatten()

    %{
      id: app.id,
      index: index,
      size: size,
      style: style,
      rows: rows,
      workspace_id: workspace_id,
      people: people,
      ids: ids
    }
  end

  # The rows in bulk, as `Backend.LoadFixture` seeds them: what the writes would store, without
  # their triggers.
  defp seed_rows!(table, owner, people, fields, rows) do
    id = &Ecto.UUID.dump!/1
    base = [id.(table.workspace_id), id.(table.id)]

    statements = [
      {"""
       INSERT INTO blocks (id, workspace_id, type, alive, parent_id, children, properties, text, text_spans,
                           created_by, updated_by, inserted_at, updated_at, table_row, space_id, permission_mode)
       SELECT gen_random_uuid(), $1, 'page', TRUE, $2, '{}', '{}',
              title, jsonb_build_array(jsonb_build_object('insert', title)),
              $5, $5, ts, ts, TRUE, $3, 'inherit'
       FROM generate_series(1, $4) AS n,
            LATERAL (SELECT 'Item ' || n AS title,
                            timestamp '2026-01-01' + n * interval '1 second' AS ts) AS l
       """, base ++ [id.(table.space_id), rows, id.(owner.id)]},
      {"""
       INSERT INTO table_rows (id, workspace_id, table_id, rank, number, title, cell_values,
                               created_at, created_by, updated_at, updated_by)
       SELECT b.id, $1, $2, 1024 * n, n, b.text, jsonb_build_object(
         $3::text, to_jsonb(($7::uuid[])[1 + abs(hashtext(b.id::text || 's')) % 4]::text),
         $4::text, jsonb_build_array(($8::uuid[])[1 + abs(hashtext(b.id::text || 'o')) % $9]::text),
         $5::text, to_jsonb(abs(hashtext(b.id::text || 'n')) % 100),
         $6::text, to_jsonb(n)),
         b.inserted_at, b.created_by, b.updated_at, b.updated_by
       FROM (SELECT p.*, row_number() OVER (ORDER BY p.inserted_at, p.id) AS n
             FROM blocks AS p WHERE p.workspace_id = $1 AND p.parent_id = $2 AND p.table_row) AS b
       """,
       base ++
         [
           fields.status.id,
           fields.person.id,
           fields.score.id,
           fields.edited.id,
           Enum.map(fields.options, id),
           Enum.map(people, &id.(&1.id)),
           length(people)
         ]},
      {"""
       INSERT INTO table_row_counts (table_id, row_count, next_number) VALUES ($1, $2::bigint, $2::bigint + 1)
       ON CONFLICT (table_id) DO UPDATE
         SET row_count = EXCLUDED.row_count, next_number = EXCLUDED.next_number
       """, [id.(table.id), rows]}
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

          for {sql, params} <- statements,
              do: Postgrex.query!(conn, sql, params, timeout: :infinity)

          LoadFixture.put_text_states!(conn, base)
        end,
        timeout: :infinity
      )

    GenServer.stop(conn)
  end

  # --- measuring ----------------------------------------------------------------------------

  @events [
    [:backend, :repo, :query],
    [:backend, :functions, :retry],
    [:backend, :functions, :runner_wait],
    [:backend, :live_queries, :run],
    [:backend, :live_queries, :transition]
  ]

  defp attach_telemetry! do
    :ets.new(:apps_load, [:public, :set, :named_table, write_concurrency: true])
    :ets.new(:apps_load_calls, [:public, :bag, :named_table, write_concurrency: true])
    :ets.new(:apps_load_live, [:public, :duplicate_bag, :named_table, write_concurrency: true])
    :ets.insert(:apps_load, {:step, {nil, 0.0}})
    :telemetry.attach_many("apps-load", @events, &__MODULE__.handle_event/4, nil)
  end

  # The step running now and its share of full load.
  defp step, do: :ets.lookup_element(:apps_load, :step, 2)

  @doc false
  # A call's process knows which call it is; the rest (live queries re-running, delivery) is
  # `:elsewhere`.
  def handle_event([:backend, :repo, :query], measurements, _metadata, _config) do
    label = Process.get(:apps_load_call, :elsewhere)
    count({:queries, label})

    if queue = measurements[:queue_time],
      do: histogram(:connection_wait, kind(label), queue)
  end

  def handle_event([:backend, :functions, :retry], _measurements, _metadata, _config),
    do: count({:retries, Process.get(:apps_load_call, :elsewhere)})

  def handle_event([:backend, :functions, :runner_wait], %{duration: duration}, _, _),
    do: histogram(:runner_wait, kind(Process.get(:apps_load_call, :elsewhere)), duration)

  # Live query runs by function and outcome, and transitions: how many, and how long they took.
  def handle_event([:backend, :live_queries, :run], %{duration: duration}, metadata, _) do
    name =
      case metadata.query do
        %{app: %{function: name}} -> name
        %{app: %{view: _}} -> "(view)"
        _table -> "(table)"
      end

    :ets.insert(:apps_load_live, {{:run, name, metadata.ok?}, elem(step(), 0), ms(duration)})
  end

  def handle_event(
        [:backend, :live_queries, :transition],
        %{duration: duration, runs: runs},
        _,
        _
      ),
      do: :ets.insert(:apps_load_live, {{:transition, runs}, elem(step(), 0), ms(duration)})

  defp ms(native), do: System.convert_time_unit(native, :native, :microsecond) / 1000

  defp kind(:elsewhere), do: :live
  defp kind(_label), do: :calls

  defp count(key), do: :ets.update_counter(:apps_load, key, 1, {key, 0})

  # Per step, in quarter octaves of microseconds.
  defp histogram(name, kind, native) do
    {step, _share} = step()
    micros = max(System.convert_time_unit(native, :native, :microsecond), 1)
    count({:histogram, name, kind, step, trunc(:math.log2(micros) * 4)})
  end

  defp percentiles(counters, name, kind, step) do
    buckets =
      for {{:histogram, ^name, ^kind, ^step, bucket}, count} <- counters, do: {bucket, count}

    total = buckets |> Enum.map(&elem(&1, 1)) |> Enum.sum()

    if total == 0 do
      %{count: 0}
    else
      sorted = Enum.sort(buckets)

      at = fn share ->
        target = share * total

        {bucket, _} =
          Enum.reduce_while(sorted, {nil, 0}, fn {bucket, count}, {_, seen} ->
            if seen + count >= target,
              do: {:halt, {bucket, seen + count}},
              else: {:cont, {bucket, seen + count}}
          end)

        # The bucket's upper end, in ms.
        :math.pow(2, (bucket + 1) / 4) / 1_000
      end

      %{count: total, p50: at.(0.5), p95: at.(0.95), p99: at.(0.99), max: at.(1.0)}
    end
  end

  # --- a phase ------------------------------------------------------------------------------

  defp run_phase!(name, apps, config) do
    IO.puts("phase #{name}: #{length(apps)} apps")
    :ets.delete_all_objects(:apps_load)
    :ets.delete_all_objects(:apps_load_calls)
    :ets.delete_all_objects(:apps_load_live)
    :ets.insert(:apps_load, {:step, {nil, 0.0}})
    Repo.query!("SELECT pg_stat_statements_reset()")
    since = DateTime.utc_now() |> DateTime.add(-1) |> DateTime.to_iso8601()

    deadline =
      System.monotonic_time(:millisecond) + config.warmup_ms +
        length(config.steps) * config.step_ms

    parent = self()

    roles =
      for app <- apps, {person, index} <- Enum.with_index(app.people) do
        role =
          cond do
            app.size == :small -> {:writer, config.small_think}
            index < config.big_writers -> {:writer, config.big_think}
            true -> {:reader, config.big_think * 30}
          end

        {app, person, role, :erlang.phash2({app.id, index})}
      end

    # Calls a second at full load.
    full = roles |> Enum.map(fn {_, _, {_, think}, _} -> 1_000 / think end) |> Enum.sum()

    sessions =
      for {app, person, role, seed} <- roles do
        spawn(fn ->
          outcome =
            try do
              session(app, person, role, seed, deadline)
            catch
              kind, reason ->
                %{
                  results: 0,
                  errors: 1,
                  error_samples: ["session #{kind}: #{String.slice(inspect(reason), 0, 300)}"]
                }
            end

          send(parent, {:session, self(), outcome})
        end)
      end

    Process.sleep(config.warmup_ms)

    for {share, step} <- Enum.with_index(config.steps, 1) do
      IO.puts("  step #{step}: #{share} of full load")
      :ets.insert(:apps_load, {:step, {step, share}})
      Process.sleep(config.step_ms)
    end

    # Calls still running finish in the last step.
    outcomes = for pid <- sessions, do: receive(do: ({:session, ^pid, outcome} -> outcome))
    :ets.insert(:apps_load, {:step, {nil, 0.0}})
    # Queries of the ended sessions stop re-running.
    Process.sleep(2_000)
    counters = :ets.tab2list(:apps_load)

    %{
      name: name,
      apps: length(apps),
      sessions: length(sessions),
      full: full,
      seconds: (config.warmup_ms + length(config.steps) * config.step_ms) / 1_000,
      steps:
        for {share, step} <- Enum.with_index(config.steps, 1) do
          %{
            step: step,
            share: share,
            connection_wait: percentiles(counters, :connection_wait, :calls, step),
            runner_wait: percentiles(counters, :runner_wait, :calls, step),
            live_runner_wait: percentiles(counters, :runner_wait, :live, step)
          }
        end,
      step_seconds: config.step_ms / 1_000,
      calls: :ets.tab2list(:apps_load_calls),
      live_runs: :ets.tab2list(:apps_load_live),
      counters: counters,
      live: summarize_live(outcomes),
      statements: statements(),
      plans: plans(config.container, since)
    }
  end

  defp summarize_live(outcomes) do
    %{
      results: outcomes |> Enum.map(& &1.results) |> Enum.sum(),
      errors: outcomes |> Enum.map(& &1.errors) |> Enum.sum(),
      error_samples: outcomes |> Enum.flat_map(& &1.error_samples) |> Enum.uniq() |> Enum.take(5)
    }
  end

  # --- a person -----------------------------------------------------------------------------

  @tick 250

  defp session(app, person, {role, think}, seed, deadline) do
    :rand.seed(:exsss, {seed, 7, 11})
    subscribed = if app.style == :clean, do: ~w(list mine recent), else: ~w(list mine)

    :ok =
      LiveQueries.subscribe_all(
        app.workspace_id,
        person,
        for(name <- subscribed, do: {name, %{"function" => %{"appId" => app.id, "name" => name}}})
      )

    state = %{
      app: app,
      person: person,
      role: role,
      think: think,
      deadline: deadline,
      ids: app.ids,
      results: 0,
      errors: 0,
      error_samples: [],
      polled: now()
    }

    state |> loop() |> Map.take([:results, :errors, :error_samples])
  end

  # Every tick, a call with the chance the step's rate gives, so a new step's rate holds at once.
  defp loop(state) do
    state = wait(state, now() + @tick)
    {_step, share} = step()

    cond do
      now() >= state.deadline -> drain(state, 0)
      :rand.uniform() < 1 - :math.exp(-@tick * share / state.think) -> state |> act() |> loop()
      true -> loop(state)
    end
  end

  # Live results until `until`; a careless app's client polls `recent` meanwhile, as often as
  # the step's share of full load has it.
  defp wait(state, until) do
    {step, share} = step()

    next_poll =
      if state.app.style == :sloppy and share > 0,
        do: state.polled + round(@poll_ms / share),
        else: until

    receive do
      {:live_transition, %{queries: queries}} -> state |> live(queries) |> wait(until)
    after
      max(min(until, next_poll) - now(), 0) ->
        if now() >= until or step == nil do
          state
        else
          call(state, "recent", :query, %{})
          wait(%{state | polled: now()}, until)
        end
    end
  end

  defp drain(state, timeout) do
    receive do
      {:live_transition, %{queries: queries}} -> state |> live(queries) |> drain(timeout)
    after
      timeout -> state
    end
  end

  defp live(state, queries) do
    Enum.reduce(queries, state, fn
      {_id, {:ok, result}}, state ->
        %{state | results: state.results + 1, ids: known(state.ids, result)}

      {_id, {:error, reason}}, state ->
        %{
          state
          | errors: state.errors + 1,
            error_samples: Enum.take(Enum.uniq([inspect(reason) | state.error_samples]), 3)
        }
    end)
  end

  defp known(ids, rows) when is_list(rows) do
    found = for %{"_id" => id} <- rows, do: id
    Enum.take(Enum.uniq(found ++ ids), @known_ids)
  end

  defp known(ids, _result), do: ids

  @writer [add: 30, setStatus: 30, rename: 15, details: 20, importItems: 3, archive: 2]
  @reader [details: 80, setStatus: 20]

  defp act(state) do
    case pick(if state.role == :writer, do: @writer, else: @reader) do
      :add ->
        case call(state, "add", :mutation, %{
               "name" => "Item #{System.unique_integer([:positive])}"
             }) do
          {:ok, id} when is_binary(id) -> %{state | ids: Enum.take([id | state.ids], @known_ids)}
          _ -> state
        end

      :setStatus ->
        call(state, "setStatus", :mutation, %{
          "id" => some_id(state),
          "status" => Enum.random(@statuses)
        })

        state

      :rename ->
        id = some_id(state)
        name = "Renamed #{System.unique_integer([:positive])}"

        # The careless client saves on every keystroke, the careful one once.
        prefixes =
          if state.app.style == :sloppy,
            do: for(length <- 1..String.length(name), do: String.slice(name, 0, length)),
            else: [name]

        for prefix <- prefixes,
            now() < state.deadline,
            do: call(state, "rename", :mutation, %{"id" => id, "name" => prefix})

        state

      :details ->
        call(state, "details", :query, %{"ids" => Enum.take_random(state.ids, 20)})
        state

      :importItems ->
        names = for index <- 1..100, do: "Imported #{index}"
        call(state, "importItems", :mutation, %{"names" => names})
        state

      :archive ->
        call(state, "archive", :mutation, %{})
        state
    end
  end

  defp some_id(%{ids: []}), do: Ecto.UUID.generate()
  defp some_id(%{ids: ids}), do: Enum.random(ids)

  defp pick(weights) do
    roll = :rand.uniform() * (weights |> Keyword.values() |> Enum.sum())

    Enum.reduce_while(weights, roll, fn {action, weight}, left ->
      if left <= weight, do: {:halt, action}, else: {:cont, left - weight}
    end)
  end

  # A call in a process of its own, as a channel makes it, given up after `@call_timeout`;
  # counted in the step it started in.
  defp call(state, name, kind, args) do
    label = {state.app.size, state.app.style, name}
    {step, _share} = step()

    task =
      Task.Supervisor.async_nolink(__MODULE__.Calls, fn ->
        Process.put(:apps_load_call, label)

        case kind do
          :query -> Functions.query(state.person, state.app.id, name, args)
          :mutation -> Functions.mutate(state.person, state.app.id, name, args)
        end
      end)

    {micros, result} =
      :timer.tc(fn -> Task.yield(task, @call_timeout) || Task.shutdown(task, :brutal_kill) end)

    {outcome, answer} =
      case result do
        {:ok, {:ok, answer, _read}} -> {:ok, {:ok, answer}}
        {:ok, {:ok, answer}} -> {:ok, {:ok, answer}}
        {:ok, other} -> {:error, other}
        {:exit, reason} -> {:crash, {:crash, reason}}
        nil -> {:timeout, :timeout}
      end

    :ets.insert(:apps_load_calls, {label, kind, step, micros, outcome})

    if outcome != :ok,
      do: :ets.insert_new(:apps_load, {{:sample, label, outcome}, sample(answer)})

    answer
  end

  defp sample({:error, message}) when is_binary(message), do: message

  defp sample({:crash, {exception, _stack}}) when is_exception(exception),
    do: Exception.message(exception)

  defp sample(other), do: other |> inspect() |> String.slice(0, 300)

  defp now, do: System.monotonic_time(:millisecond)

  # --- Postgres -----------------------------------------------------------------------------

  defp statements do
    totals =
      Repo.query!("""
      SELECT coalesce(sum(calls), 0)::bigint, coalesce(sum(total_exec_time), 0)::float8
      FROM pg_stat_statements
      WHERE toplevel AND dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
      """).rows
      |> hd()

    top =
      Repo.query!("""
      SELECT toplevel, calls, total_exec_time::float8, mean_exec_time::float8, rows,
             shared_blks_hit, shared_blks_read, temp_blks_written,
             left(regexp_replace(query, '\\s+', ' ', 'g'), 400)
      FROM pg_stat_statements
      WHERE dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
        AND query NOT LIKE '%pg_stat_statements%'
      ORDER BY total_exec_time DESC
      LIMIT 25
      """).rows

    %{totals: totals, top: top}
  end

  # The plans `auto_explain` logged since the phase started: per statement, how often, the
  # total time, and the plan of its slowest run.
  defp plans(nil, _since), do: []

  defp plans(container, since) do
    {log, 0} = System.cmd("docker", ["logs", "--since", since, container], stderr_to_stdout: true)

    log
    |> String.split(~r/\n(?=\d{4}-\d\d-\d\d \d)/)
    |> Enum.flat_map(fn entry ->
      case Regex.run(~r/LOG:  duration: ([\d.]+) ms  plan:\n(.*)/s, entry) do
        [_, ms, plan] ->
          text =
            case Regex.run(~r/Query Text: (.*?)\n\s*(?:[A-Z][a-zA-Z ]+ \(|->)/s, plan) do
              [_, text] -> text
              nil -> plan
            end

          text =
            text
            |> String.replace(~r/\s*Query Parameters:.*/s, "")
            |> String.replace(~r/\s+/, " ")

          [{String.to_float(ms), String.slice(text, 0, 200), plan}]

        nil ->
          []
      end
    end)
    |> Enum.group_by(&elem(&1, 1))
    |> Enum.map(fn {text, runs} ->
      {slowest, _, plan} = Enum.max_by(runs, &elem(&1, 0))
      total = runs |> Enum.map(&elem(&1, 0)) |> Enum.sum()
      %{text: text, count: length(runs), total: total, slowest: slowest, plan: plan}
    end)
    |> Enum.sort_by(& &1.total, :desc)
    |> Enum.take(6)
  end

  # --- the report ---------------------------------------------------------------------------

  defp report(config, small, big, phases) do
    """
    # Apps load

    #{length(small)} small apps (#{range(config.small_rows)} rows, #{range(config.small_people)} people each, at full load a call every #{config.small_think} ms on average), #{length(big)} big apps (#{config.big_rows} rows, #{config.big_people} people, #{config.big_writers} of them writing every #{config.big_think} ms on average at full load, the others every #{config.big_think * 30} ms). Every other app is careless (`sloppy`). #{System.schedulers_online()} schedulers, #{config.runners} JS runners, a pool of #{config.pool_size} connections. Each step #{div(config.step_ms, 1000)} s, after #{div(config.warmup_ms, 1000)} s of subscribing.

    #{Enum.map_join(phases, "\n", &phase_report/1)}
    """
  end

  defp range(first..last//_), do: "#{first}–#{last}"

  defp phase_report(phase) do
    counters = Map.new(phase.counters)
    calls = Enum.group_by(phase.calls, &elem(&1, 0))

    mutations_ok =
      Enum.count(phase.calls, fn {_, kind, _, _, outcome} ->
        kind == :mutation and outcome == :ok
      end)

    [statements, exec_ms] = phase.statements.totals

    functions =
      calls
      |> Enum.sort()
      |> Enum.map_join("\n", fn {{size, style, name} = label, samples} ->
        micros = samples |> Enum.map(&elem(&1, 3)) |> Enum.sort()
        outcomes = Enum.frequencies_by(samples, &elem(&1, 4))
        queries = Map.get(counters, {:queries, label}, 0)

        "| #{size} | #{style} | #{name} | #{length(samples)} | #{outcomes[:error] || 0} | #{(outcomes[:timeout] || 0) + (outcomes[:crash] || 0)} | #{ms(quantile(micros, 0.5))} | #{ms(quantile(micros, 0.95))} | #{ms(quantile(micros, 0.99))} | #{Float.round(queries / length(samples), 1)} | #{Map.get(counters, {:retries, label}, 0)} |"
      end)

    failures =
      for {{:sample, {size, style, name}, outcome}, text} <- phase.counters,
          do: "- #{size} #{style} #{name} (#{outcome}): #{String.slice(text, 0, 300)}"

    """
    ## #{phase.name}

    #{phase.apps} apps, #{phase.sessions} people: #{round(phase.full)} calls/s at full load. #{length(phase.calls)} calls, #{mutations_ok} mutations committed. Live query results: #{phase.live.results} (#{per(phase.live.results, mutations_ok)} per committed mutation), #{phase.live.errors} failed. Queries outside calls (live queries re-running): #{Map.get(counters, {:queries, :elsewhere}, 0)}.

    Postgres: #{statements} statements, #{Float.round(exec_ms / 1000, 1)} s executing (#{Float.round(exec_ms / 1000 / phase.seconds, 2)} s per s).

    | step | share | calls/s wanted | calls/s made | queries p50 / p95 / p99 ms | mutations p50 / p95 / p99 ms | failed | waiting for a connection p95 ms | for a runner p95 ms (live queries) |
    |---|---|---|---|---|---|---|---|---|
    #{Enum.map_join(phase.steps, "\n", &step_row(phase, &1))}

    | app | style | function | calls | errors | timeouts | p50 ms | p95 ms | p99 ms | queries/call | retries |
    |---|---|---|---|---|---|---|---|---|---|---|
    #{functions}

    #{if failures == [], do: "", else: "Failures:\n\n" <> Enum.join(failures, "\n") <> "\n"}
    #{if phase.live.error_samples == [], do: "", else: "Live query failures:\n\n" <> Enum.map_join(phase.live.error_samples, "\n", &"- #{&1}") <> "\n"}
    ### Live query runs

    Transitions per step: how many, the runs in them, and how long each held its connection.

    | step | transitions | runs | p50 ms | p95 ms | max ms | total s |
    |---|---|---|---|---|---|---|
    #{transition_rows(phase.live_runs)}

    Runs by function: how many, and how long they took.

    | function | ok | runs | p50 ms | p95 ms | max ms | total s |
    |---|---|---|---|---|---|---|
    #{run_rows(phase.live_runs)}

    ### Top statements (`pg_stat_statements`)

    | top | calls | total ms | mean ms | rows | blocks hit | blocks read | temp written | statement |
    |---|---|---|---|---|---|---|---|---|
    #{Enum.map_join(phase.statements.top, "\n", &statement_row/1)}

    ### Slowest plans (`auto_explain`, over 50 ms)

    #{Enum.map_join(phase.plans, "\n", &plan_section/1)}
    """
  end

  defp step_row(phase, step) do
    samples =
      for {_, kind, s, micros, outcome} <- phase.calls,
          s == step.step,
          do: {kind, micros, outcome}

    latencies = fn kind ->
      samples |> Enum.filter(&(elem(&1, 0) == kind)) |> Enum.map(&elem(&1, 1)) |> Enum.sort()
    end

    failed = Enum.count(samples, &(elem(&1, 2) != :ok))

    spread = fn sorted ->
      Enum.map_join([0.5, 0.95, 0.99], " / ", &ms(quantile(sorted, &1)))
    end

    "| #{step.step} | #{step.share} | #{round(phase.full * step.share)} | #{round(length(samples) / phase.step_seconds)} | #{spread.(latencies.(:query))} | #{spread.(latencies.(:mutation))} | #{failed} (#{percent(failed, length(samples))}) | #{p95(step.connection_wait)} | #{p95(step.runner_wait)} (#{p95(step.live_runner_wait)}) |"
  end

  defp transition_rows(live) do
    live
    |> Enum.filter(&match?({{:transition, _}, step, _} when step != nil, &1))
    |> Enum.group_by(fn {_, step, _} -> step end)
    |> Enum.sort()
    |> Enum.map_join("\n", fn {step, rows} ->
      runs = rows |> Enum.map(fn {{:transition, runs}, _, _} -> runs end) |> Enum.sum()
      "| #{step} | #{length(rows)} | #{runs} | #{timings(Enum.map(rows, &elem(&1, 2)))} |"
    end)
  end

  defp run_rows(live) do
    live
    |> Enum.filter(&match?({{:run, _, _}, _, _}, &1))
    |> Enum.group_by(fn {{:run, name, ok?}, _, _} -> {name, ok?} end, &elem(&1, 2))
    |> Enum.sort_by(fn {_key, times} -> -Enum.sum(times) end)
    |> Enum.map_join("\n", fn {{name, ok?}, times} ->
      "| #{name} | #{ok?} | #{length(times)} | #{timings(times)} |"
    end)
  end

  defp timings(times) do
    sorted = Enum.sort(times)
    at = fn share -> Enum.at(sorted, min(length(sorted) - 1, floor(share * length(sorted)))) end

    "#{round1(at.(0.5))} | #{round1(at.(0.95))} | #{round1(List.last(sorted))} | #{round1(Enum.sum(sorted) / 1000)}"
  end

  defp p95(%{count: 0}), do: "–"
  defp p95(stats), do: round1(stats.p95)

  defp percent(_count, 0), do: "–"
  defp percent(count, of), do: "#{round1(100 * count / of)} %"

  defp statement_row([toplevel, calls, total, mean, rows, hit, read, temp, query]) do
    query = query |> String.replace("|", "\\|") |> String.slice(0, 300)

    "| #{if toplevel, do: "yes", else: ""} | #{calls} | #{round(total)} | #{round1(mean)} | #{rows} | #{hit} | #{read} | #{temp} | `#{query}` |"
  end

  defp plan_section(plan) do
    lines =
      plan.plan
      |> String.split("\n")
      |> Enum.reject(&(&1 =~ ~r/^\s*Query Parameters:/))
      |> Enum.take(50)
      |> Enum.map_join("\n", &String.slice(&1, 0, 200))

    """
    #{plan.count} runs, #{round(plan.total)} ms in all, slowest #{round(plan.slowest)} ms: `#{String.replace(plan.text, "`", "'")}`

    ```
    #{lines}
    ```
    """
  end

  defp quantile([], _share), do: nil

  defp quantile(sorted, share),
    do: Enum.at(sorted, min(trunc(share * length(sorted)), length(sorted) - 1))

  defp ms(nil), do: "–"
  defp ms(micros), do: round1(micros / 1_000)

  defp round1(value), do: :erlang.float_to_binary(value / 1, decimals: 1)

  defp per(_count, 0), do: "–"
  defp per(count, of), do: round1(count / of)
end
