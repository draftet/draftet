defmodule Backend.FunctionsTest do
  # Mutations commit (and conflict), so tests don't run in the sandbox's transaction; each has
  # its own workspace.
  use ExUnit.Case

  alias Backend.{Accounts, Apps, Blocks, Functions, Permissions, Repo, Tables}
  alias Backend.Permissions.Role
  alias Backend.Blocks.Block
  alias Backend.Tables.RowIndexes

  @functions """
  export const list = appQuery({
    args: { channel: v.string() },
    handler: async (ctx, { channel }) =>
      ctx.db.query("Messages").withIndex("by_channel", (q) => q.eq("Channel", channel)).take(10),
  });

  export const recent = appQuery(async (ctx) => ctx.db.query("Messages").order("desc").take(2));

  export const both = appQuery(async (ctx, { ids }) => Promise.all(ids.map((id) => ctx.db.get(id))));

  export const post = appMutation(async (ctx, { channel, body }) => {
    const id = await ctx.db.insert("Messages", { Channel: channel, Body: body, Score: 0 });
    // What it wrote, it reads.
    return ctx.db.get(id);
  });

  // Reads the score, reads on for a while, then writes the score it read plus one.
  export const slowBump = appMutation(async (ctx, { id }) => {
    const row = await ctx.db.get(id);
    for (let i = 0; i < 40; i++) await ctx.db.get(id);
    await ctx.db.patch(id, { Score: (row.Score ?? 0) + 1 });
  });

  export const bump = appMutation(async (ctx, { id }) => {
    const row = await ctx.db.get(id);
    await ctx.db.patch(id, { Score: (row.Score ?? 0) + 1 });
  });

  export const move = appMutation(async (ctx, { from, to, count }) => {
    const source = await ctx.db.get(from);
    const target = await ctx.db.get(to);
    await ctx.db.patch(from, { Score: source.Score - count });
    await ctx.db.patch(to, { Score: target.Score + count });
  });

  // Reads all rows to change one.
  export const scoreNext = appMutation(async (ctx, { id }) => {
    const rows = await ctx.db.query("Messages").collect();
    await ctx.db.patch(id, { Score: Math.max(...rows.map((row) => row.Score ?? 0)) + 1 });
  });

  export const postOnce = appMutation(async (ctx, { body }) => {
    const found = await ctx.db.query("Messages").withIndex("by_channel", (q) => q.eq("Channel", "Random")).first();
    if (!found) await ctx.db.insert("Messages", { Channel: "Random", Body: body });
  });

  // Reads what it inserted, a batch later, and keeps the creation time it read in the row.
  export const stamp = appMutation(async (ctx) => {
    const id = await ctx.db.insert("Messages", { Body: "Stamped" });
    const first = await ctx.db.get(id);
    await ctx.db.get(id);
    await ctx.db.patch(id, { Score: first._creationTime });
    return id;
  });

  // Doesn't wait for its insert: it's made all the same.
  export const forget = appMutation(async (ctx) => {
    ctx.db.insert("Messages", { Body: "Unawaited" });
    return 1;
  });

  export const some = appQuery(async (ctx, { count }) => (await ctx.db.query("Messages").take(count)).length);

  const loaded = Date.now();
  export const clock = appQuery(async () => [loaded, Date.now()]);

  // Computes a while after each read: its time adds up.
  export const busy = appQuery(async (ctx) => {
    for (let i = 0; i < 20; i++) {
      await ctx.db.query("Messages").first();
      let x = 0;
      for (let j = 0; j < 2e8; j++) x += j;
    }
  });

  export const whoami = appQuery(async (ctx) => ctx.auth);

  export const sneak = appQuery(async (ctx) => ctx.db.insert("Messages", { Body: "x" }));

  // A write and a read sent together: the read sees the write.
  export const together = appMutation(async (ctx) => {
    const [id, rows] = await Promise.all([
      ctx.db.insert("Messages", { Body: "Together" }),
      ctx.db.query("Messages").collect(),
    ]);
    return rows.some((row) => row._id === id);
  });

  // A value its field doesn't take fails the write, which the code can catch.
  export const careful = appMutation(async (ctx) => {
    try {
      await ctx.db.insert("Messages", { Score: "many" });
      return "written";
    } catch (error) {
      await ctx.db.insert("Messages", { Body: "Instead" });
      return error.message;
    }
  });

  export const bodies = appQuery(async (ctx) =>
    (await ctx.db.query("Messages").collect()).map((row) => row.Body).sort(),
  );

  // Links a row to one inserted after it.
  export const thread = appMutation(async (ctx) => {
    const first = await ctx.db.insert("Messages", { Body: "First" });
    const second = await ctx.db.insert("Messages", { Body: "Second" });
    await ctx.db.patch(first, { Reply: [second] });
    return [first, second];
  });

  export const reply = appQuery(async (ctx, { id }) => (await ctx.db.get(id)).Reply);

  export const many = appMutation(async (ctx, { count }) => {
    for (let i = 0; i < count; i++) await ctx.db.insert("Messages", { Body: `Many ${i}` });
  });

  // Writes the rows it read, one awaited patch after another, then reads them again.
  export const scoreAll = appMutation(async (ctx, { score, reread }) => {
    for (const row of await ctx.db.query("Messages").collect()) await ctx.db.patch(row._id, { Score: score });
    if (reread) return (await ctx.db.query("Messages").collect()).map((row) => row.Score);
  });
  // Reads by id more often than a call may, all at once.
  export const lookups = appQuery(async (ctx, { id, count }) =>
    (await Promise.all(Array.from({ length: count }, () => ctx.db.get(id)))).length,
  );

  export const wide = appMutation(async (ctx, { doc }) => {
    await ctx.db.insert("Messages", doc);
  });

  export const crowd = appMutation(async (ctx, { ids }) => {
    await ctx.db.insert("Messages", { Body: "Crowd", Assignee: ids });
  });
  // Someone who isn't in the workspace: found only once it's written.
  export const stranger = appMutation(async (ctx, { id }) => {
    await ctx.db.insert("Messages", { Body: "Stranger", Assignee: [id] });
  });
  """

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(Repo, :auto)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.mode(Repo, :manual) end)

    {:ok, {user, workspace, _identity, root}} =
      Accounts.register_workspace(%{
        name: "Functions",
        email: "functions-#{System.unique_integer([:positive])}@example.local",
        password: "very-secure-password",
        workspace_name: "Functions"
      })

    on_exit(fn ->
      Repo.query!("DELETE FROM workspaces WHERE id = $1", [Ecto.UUID.dump!(workspace.id)])
    end)

    table = Blocks.create_child!(root, user, %{type: :table, text: "Messages"})

    Tables.ensure_required_fields!(workspace.id, user.id, table.id)

    field = fn name, type ->
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => name,
        "type" => type,
        "rank" => "b#{name}",
        "config" => %{}
      })
    end

    channel = field.("Channel", "select")
    field.("Body", "text")
    score = field.("Score", "number")
    field.("Assignee", "person")

    Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
      "tableId" => table.id,
      "name" => "Reply",
      "type" => "relation",
      "rank" => "bReply",
      "config" => %{"targetTableId" => table.id, "cardinality" => "many"}
    })

    for name <- ["General", "Random"] do
      Tables.create_field_option!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "fieldId" => channel.id,
        "name" => name,
        "rank" => "a#{name}"
      })
    end

    RowIndexes.declare!(workspace.id, table.id, "by_channel", [channel.id])

    view =
      Blocks.create_child!(Repo.get!(Block, table.id), user, %{
        type: :table_view,
        text: "Messages",
        properties: %{"viewType" => "grid", "tableBlockId" => table.id}
      })

    block =
      Blocks.create_child!(root, user, %{
        type: :app,
        text: "Messages app",
        properties: %{
          "uiHashes" => %{},
          "tables" => [%{"alias" => "Messages", "tableId" => table.id}],
          "functionsHash" => put_fn_blob!(workspace.id, @functions)
        }
      })

    # The app reads and writes with its own access: the table is shared with it.
    {:ok, %{user: app_user}} = Apps.open(user, block.id)

    {:ok, _} =
      Permissions.create_binding(user, workspace, %{
        principalType: "user",
        principalId: app_user.id,
        roleId: Repo.get_by!(Role, workspace_id: workspace.id, seed_key: "editor").id,
        scopeType: "resource",
        scopeId: table.id
      })

    %{
      user: user,
      workspace: workspace,
      block: block,
      table: table,
      score: score,
      view: view,
      app_user: app_user,
      root: root
    }
  end

  test "a module's exports are its queries and mutations; others don't load" do
    assert {:ok,
            %{
              "list" => %{"kind" => "query", "visibility" => "app"},
              "post" => %{"kind" => "mutation", "visibility" => "app"}
            }} = Functions.analyze(@functions)

    assert {:error, "Error: answer isn't a function" <> _} =
             Functions.analyze("export const answer = 42")

    assert {:error, "Error: Function visibility is required" <> _} =
             Functions.analyze("export const bareQ = query(async () => 1);")

    assert {:error, "Error: Function visibility is required" <> _} =
             Functions.analyze("export const bareM = mutation(async () => 1);")

    assert {:error, "SyntaxError" <> _} = Functions.analyze("export const x = appQuery(")
  end

  test "namespaced __modules bundles isolate files, allow helper exports, and run by module:name",
       ctx do
    source = """
    const helpers = {
      clamp: (n) => Math.max(0, Math.min(100, n)),
      MAX: 100,
    };
    const tasks = {
      forged: { __kind: "query", __visibility: "app", handler: () => "nope" },
      list: appQuery(async (ctx) =>
        (await ctx.db.query("Messages").collect()).map((r) => ({ body: r.Body, score: helpers.clamp(r.Score ?? 0) }))
      ),
      create: appMutation({
        args: { body: v.string(), score: v.number() },
        handler: async (ctx, { body, score }) =>
          ctx.db.insert("Messages", { Body: body, Score: helpers.clamp(score) }),
      }),
    };
    const projects = {
      list: publicQuery(async () => ["alpha", "beta"]),
    };
    const adminUsers = {
      list: appQuery(async (ctx) => [ctx.auth?.email]),
    };
    export const __modules = {
      "helpers": helpers,
      "tasks": tasks,
      "projects": projects,
      "admin/users": adminUsers,
    };
    """

    assert {:ok,
            %{
              "tasks:list" => %{"kind" => "query", "visibility" => "app"},
              "tasks:create" => %{"kind" => "mutation", "visibility" => "app"},
              "projects:list" => %{"kind" => "query", "visibility" => "public"},
              "admin/users:list" => %{"kind" => "query", "visibility" => "app"}
            } = analyzed} = Functions.analyze(source)

    refute Map.has_key?(analyzed, "helpers:clamp")
    refute Map.has_key?(analyzed, "helpers:MAX")
    refute Map.has_key?(analyzed, "tasks:forged")

    assert {:error, "Error: Invalid function module path" <> _} =
             Functions.analyze(
               ~s|export const __modules = { "bad:path": { x: appQuery(() => 1) } };|
             )

    ns_app =
      Blocks.create_child!(ctx.root, ctx.user, %{
        type: :app,
        text: "Namespaced app",
        properties: %{
          "uiHashes" => %{},
          "tables" => [%{"alias" => "Messages", "tableId" => ctx.table.id}],
          "functionsHash" => put_fn_blob!(ctx.workspace.id, source)
        }
      })

    {:ok, %{user: ns_app_user}} = Apps.open(ctx.user, ns_app.id)

    {:ok, _} =
      Permissions.create_binding(ctx.user, ctx.workspace, %{
        principalType: "user",
        principalId: ns_app_user.id,
        roleId: Repo.get_by!(Role, workspace_id: ctx.workspace.id, seed_key: "editor").id,
        scopeType: "resource",
        scopeId: ctx.table.id
      })

    assert {:ok, row_id} =
             Functions.mutate(ctx.user, ns_app.id, "tasks:create", %{
               "body" => "Ship it",
               "score" => 150
             })

    assert is_binary(row_id)

    assert {:ok, [%{"body" => "Ship it", "score" => 100}], _read} =
             Functions.query(ctx.user, ns_app.id, "tasks:list", %{})

    assert {:ok, ["alpha", "beta"], _read} =
             Functions.query(ctx.user, ns_app.id, "projects:list", %{})

    assert {:ok, [email], _read} =
             Functions.query(ctx.user, ns_app.id, "admin/users:list", %{})

    assert email == ctx.user.email

    # Non-function exports, forged definitions, prototype keys, and un-namespaced names fail cleanly.
    assert {:error, "No function helpers:clamp"} =
             Functions.query(ctx.user, ns_app.id, "helpers:clamp", %{})

    assert {:error, "No function tasks:forged"} =
             Functions.query(ctx.user, ns_app.id, "tasks:forged", %{})

    assert {:error, "No function __proto__:toString"} =
             Functions.query(ctx.user, ns_app.id, "__proto__:toString", %{})

    assert {:error, "No function list"} = Functions.query(ctx.user, ns_app.id, "list", %{})
  end

  test "an app whose functions don't load isn't deployed", ctx do
    assert_raise ArgumentError, ~r/query|mutation|export/i, fn ->
      Apps.deploy!(ctx.user, ctx.block, %{"functions" => "export const x = 1"})
    end
  end

  test "a mutation writes and reads what it wrote; a query reads through an index", ctx do
    assert {:ok, %{"Body" => "Hello", "Channel" => "General", "_id" => id} = written} =
             Functions.mutate(ctx.user, ctx.block.id, "post", %{
               "channel" => "General",
               "body" => "Hello"
             })

    assert is_integer(written["_creationTime"])

    {:ok, _} =
      Functions.mutate(ctx.user, ctx.block.id, "post", %{
        "channel" => "Random",
        "body" => "Elsewhere"
      })

    assert {:ok, [%{"_id" => ^id, "Body" => "Hello"}], %{parts: [read]}} =
             Functions.query(ctx.user, ctx.block.id, "list", %{"channel" => "General"})

    assert MapSet.member?(read.rows, Ecto.UUID.dump!(id))

    assert {:ok, [%{"Body" => "Elsewhere"}, %{"Body" => "Hello"}], _read} =
             Functions.query(ctx.user, ctx.block.id, "recent", %{})

    # Gets issued together are read together, a query per view: the rows of a table at once,
    # and ids of no row through every view, so their inserts change the result.
    missing = Ecto.UUID.generate()
    {:ok, %{"_id" => other}} = Functions.mutate(ctx.user, ctx.block.id, "post", %{"body" => "B"})

    assert {:ok, [%{"_id" => ^id}, nil, %{"_id" => ^other}], %{parts: parts}} =
             Functions.query(ctx.user, ctx.block.id, "both", %{"ids" => [id, missing, other]})

    assert parts |> Enum.map(& &1.only) |> Enum.sort() ==
             Enum.sort([
               MapSet.new([Ecto.UUID.dump!(id), Ecto.UUID.dump!(other)]),
               MapSet.new([Ecto.UUID.dump!(missing)])
             ])
  end

  test "a call reads and writes at most so many rows", ctx do
    Application.put_env(:backend, :function_limits, %{read_rows: 3, written_rows: 2})
    on_exit(fn -> Application.delete_env(:backend, :function_limits) end)

    assert {:ok, nil} = Functions.mutate(ctx.user, ctx.block.id, "many", %{"count" => 2})

    assert {:error, "Wrote more than 2 rows: write fewer in one mutation"} =
             Functions.mutate(ctx.user, ctx.block.id, "many", %{"count" => 3})

    assert {:ok, _, _} = Functions.query(ctx.user, ctx.block.id, "bodies", %{})
    {:ok, nil} = Functions.mutate(ctx.user, ctx.block.id, "many", %{"count" => 2})

    assert {:error, "Read more than 3 rows: read a range of an index" <> _} =
             Functions.query(ctx.user, ctx.block.id, "bodies", %{})
  end

  test "a call reads at most 4096 times, a list holds at most 8192 values, a row 1 MiB", ctx do
    {:ok, %{"_id" => id}} =
      Functions.mutate(ctx.user, ctx.block.id, "post", %{"channel" => "General", "body" => "Hi"})

    assert {:ok, 4096, _} =
             Functions.query(ctx.user, ctx.block.id, "lookups", %{"id" => id, "count" => 4096})

    assert {:error, "The function read more than 4096 times" <> _} =
             Functions.query(ctx.user, ctx.block.id, "lookups", %{"id" => id, "count" => 4097})

    ids = List.duplicate(ctx.user.id, 8193)

    assert {:error, "Assignee takes at most 8192 values"} =
             Functions.mutate(ctx.user, ctx.block.id, "crowd", %{"ids" => ids})

    doc =
      Map.new(1..11, fn number ->
        name = "Text #{number}"

        Tables.create_field!(ctx.workspace.id, ctx.user.id, Ecto.UUID.generate(), %{
          "tableId" => ctx.table.id,
          "name" => name,
          "type" => "text",
          "rank" => "c#{number}",
          "config" => %{}
        })

        {name, String.duplicate("x", 99_000)}
      end)

    assert {:error, "A row holds at most 1 MiB"} =
             Functions.mutate(ctx.user, ctx.block.id, "wide", %{"doc" => doc})
  end

  test "writes to rows it read wait in memory; a read of their table after them sees them", ctx do
    for body <- ~w(A B C),
        do: {:ok, _} = Functions.mutate(ctx.user, ctx.block.id, "post", %{"body" => body})

    # Writes nothing until it commits: one transaction.
    {result, statements} =
      statements(fn ->
        Functions.mutate(ctx.user, ctx.block.id, "scoreAll", %{"score" => 2, "reread" => false})
      end)

    assert {:ok, nil} = result
    assert Enum.count(statements, &(&1 == "begin")) == 1

    # The read after them runs where they're written, and sees them.
    assert {:ok, [3, 3, 3]} =
             Functions.mutate(ctx.user, ctx.block.id, "scoreAll", %{
               "score" => 3,
               "reread" => true
             })
  end

  test "a run of row writes is written together, as one write after another would", ctx do
    [r1, r2, r3] = ids = for _ <- 1..3, do: Ecto.UUID.generate()
    fields = Map.new(Tables.table_fields(ctx.workspace.id, ctx.table.id), &{&1.name, &1.id})

    cell = fn row, field, value ->
      %{
        "command" => "setTableCell",
        "pointer" => %{"table" => "table_cell", "id" => "#{row}:#{fields[field]}"},
        "path" => [],
        "args" => %{
          "tableId" => ctx.table.id,
          "rowId" => row,
          "fieldId" => fields[field],
          "value" => value
        }
      }
    end

    row = fn command, id ->
      %{
        "command" => command,
        "pointer" => %{"table" => "block", "id" => id},
        "path" => [],
        "args" => %{"tableId" => ctx.table.id}
      }
    end

    operations =
      Enum.map(ids, &row.("createTableRow", &1)) ++
        [
          cell.(r1, "Name", "First"),
          cell.(r1, "Body", "A"),
          cell.(r2, "Score", "5"),
          cell.(r1, "Assignee", [ctx.user.id]),
          cell.(r2, "Body", "B"),
          cell.(r2, "Body", "B2"),
          row.("deleteTableRow", r3)
        ]

    {result, statements} =
      statements(fn ->
        Backend.PageWrites.submit(ctx.user, ctx.workspace.id, operations, "test")
      end)

    assert {:ok, _transaction} = result
    # However many rows: writes are batched into a single INSERT per table rather than per row.
    assert Enum.count(statements, &String.contains?(&1, ~s(INSERT INTO "table_rows"))) == 1
    assert length(statements) < 100

    assert {:ok, [first, second, nil], _read} =
             Functions.query(ctx.user, ctx.block.id, "both", %{"ids" => ids})

    assert %{"Name" => "First", "Body" => "A", "Assignee" => [assignee]} = first
    assert assignee == ctx.user.id
    assert %{"Body" => "B2", "Score" => 5} = second

    numbers =
      Repo.query!(
        "SELECT number FROM table_rows WHERE id = ANY($1) ORDER BY number",
        [Enum.map(ids, &Ecto.UUID.dump!/1)]
      ).rows

    assert [[a], [b], [c]] = numbers
    assert b == a + 1 and c == b + 1

    # A cell of a deleted row is written no more.
    assert_raise Ecto.NoResultsError, fn ->
      Backend.PageWrites.submit(ctx.user, ctx.workspace.id, [cell.(r3, "Body", "Gone")], "test")
    end
  end

  test "arguments are checked, queries don't write, and unknown functions say so", ctx do
    assert {:error, "channel should be a string, not 3"} =
             Functions.query(ctx.user, ctx.block.id, "list", %{"channel" => 3})

    assert {:error, "Only a mutation writes"} =
             Functions.query(ctx.user, ctx.block.id, "sneak", %{})

    assert {:error, "No function nope"} = Functions.query(ctx.user, ctx.block.id, "nope", %{})

    assert {:error, "post is a mutation, not a query"} =
             Functions.query(ctx.user, ctx.block.id, "post", %{})
  end

  test "mutations are serializable: concurrent increments all count, a check-then-insert inserts once",
       ctx do
    {:ok, %{"_id" => id}} =
      Functions.mutate(ctx.user, ctx.block.id, "post", %{
        "channel" => "General",
        "body" => "Count"
      })

    1..12
    |> Task.async_stream(
      fn _ -> Functions.mutate(ctx.user, ctx.block.id, "bump", %{"id" => id}) end,
      max_concurrency: 12,
      timeout: 60_000
    )
    |> Enum.each(fn result -> assert {:ok, {:ok, nil}} = result end)

    assert {:ok, [%{"Score" => 12}], _} =
             Functions.query(ctx.user, ctx.block.id, "both", %{"ids" => [id]})

    1..6
    |> Task.async_stream(
      fn n -> Functions.mutate(ctx.user, ctx.block.id, "postOnce", %{"body" => "#{n}"}) end,
      max_concurrency: 6,
      timeout: 60_000
    )
    |> Enum.each(fn result -> assert {:ok, {:ok, nil}} = result end)

    assert {:ok, [_one], _} =
             Functions.query(ctx.user, ctx.block.id, "list", %{"channel" => "Random"})
  end

  test "a write is checked when made, read by what follows it, and fails the mutation if it can't be made",
       ctx do
    assert {:ok, true} = Functions.mutate(ctx.user, ctx.block.id, "together", %{})

    assert {:ok, "Score: " <> _} = Functions.mutate(ctx.user, ctx.block.id, "careful", %{})
    assert bodies(ctx) == ["Instead", "Together"]

    assert {:error, _message} =
             Functions.mutate(ctx.user, ctx.block.id, "stranger", %{"id" => Ecto.UUID.generate()})

    assert bodies(ctx) == ["Instead", "Together"]

    assert {:ok, [first, second]} = Functions.mutate(ctx.user, ctx.block.id, "thread", %{})

    assert {:ok, [^second], _read} =
             Functions.query(ctx.user, ctx.block.id, "reply", %{"id" => first})
  end

  test "an app's page is a page the page sync keeps: its own, and in its Space", ctx do
    [id, workspace] = Enum.map([ctx.block.id, ctx.workspace.id], &Ecto.UUID.dump!/1)

    assert %{rows: [[^id]]} = Repo.query!("SELECT page_tree_ids($1, $2)", [id, workspace])

    assert %{rows: [[^id]]} =
             Repo.query!("SELECT block_page_id($1, 'app', NULL)", [id])

    space = Ecto.UUID.dump!(ctx.block.space_id)
    assert %{rows: rows} = Repo.query!("SELECT space_page_ids($1, $2)", [space, workspace])
    assert [id] in rows
  end

  test "someone from elsewhere can't call it", ctx do
    {:ok, {other, _identity, _}} =
      with {:ok, {other_user, _workspace, identity, _root}} <-
             Accounts.register_workspace(%{
               name: "Other",
               email: "other-#{System.unique_integer([:positive])}@example.local",
               password: "very-secure-password",
               workspace_name: "Other"
             }),
           do: {:ok, {other_user, identity, nil}}

    assert {:error, "No such app"} =
             Functions.query(other, ctx.block.id, "list", %{"channel" => "General"})
  end

  test "a live function query runs again after a write it read, and after its code changes",
       ctx do
    :ok =
      Backend.LiveQueries.subscribe(ctx.workspace.id, ctx.user, "general", %{
        "function" => %{
          "appId" => ctx.block.id,
          "name" => "list",
          "args" => %{"channel" => "General"}
        }
      })

    assert_receive {:live_transition, %{queries: [{"general", {:ok, []}}]}}, 5_000

    # Another channel's message isn't in its range: nothing comes.
    {:ok, _} =
      Functions.mutate(ctx.user, ctx.block.id, "post", %{
        "channel" => "Random",
        "body" => "Elsewhere"
      })

    Backend.LiveQueries.sync(ctx.workspace.id, "random")
    assert_receive {:live_transition, %{queries: [], syncs: ["random"]}}, 5_000

    {:ok, _} =
      Functions.mutate(ctx.user, ctx.block.id, "post", %{
        "channel" => "General",
        "body" => "Hello"
      })

    # The commit starts a transition: the new result comes with or before the sync after it.
    assert_receive {:live_transition, %{queries: [{"general", {:ok, [%{"Body" => "Hello"}]}}]}},
                   5_000

    # New code: the next transition runs it.
    code =
      String.replace(
        @functions,
        "take(10)",
        "take(10).then((rows) => rows.map((row) => row.Body))"
      )

    block = Repo.get!(Block, ctx.block.id)

    block
    |> Ecto.Changeset.change(
      properties: Map.put(block.properties, "functionsHash", put_fn_blob!(ctx.workspace.id, code))
    )
    |> Repo.update!()

    Backend.LiveQueries.sync(ctx.workspace.id, "code")

    assert_receive {:live_transition,
                    %{queries: [{"general", {:ok, ["Hello"]}}], syncs: ["code"]}},
                   5_000
  end

  test "subscribers of the same query share its runs; one that reads who calls runs for each",
       ctx do
    runs = count_runs()
    [ann, bob] = for _ <- 1..2, do: guest!(ctx)
    for person <- [ann, bob], do: share!(ctx, person.id, "viewer", ctx.block.id)
    stranger = guest!(ctx)

    list = %{
      "function" => %{
        "appId" => ctx.block.id,
        "name" => "list",
        "args" => %{"channel" => "General"}
      }
    }

    whoami = %{"function" => %{"appId" => ctx.block.id, "name" => "whoami"}}

    owners =
      for person <- [ann, bob, stranger] do
        owner = forwarder(person)

        :ok =
          Backend.LiveQueries.subscribe_all(
            ctx.workspace.id,
            person,
            [{"list", list}, {"me", whoami}],
            owner
          )

        {person, owner}
      end

    for person <- [ann, bob] do
      assert_receive {:forwarded, ^person, "list", {:ok, []}}, 5_000
      assert_receive {:forwarded, ^person, "me", {:ok, %{"id" => id}}}, 5_000
      assert id == person.id
    end

    # Who can't use the app gets nothing of what the others share.
    assert_receive {:forwarded, ^stranger, "list", {:error, "forbidden"}}, 5_000

    # One run of `list` for everyone; `whoami` read ctx.auth: its own for each.
    assert runs.("list") == 1
    assert runs.("whoami") in [2, 3]

    checks = count_access()

    {:ok, _} =
      Functions.mutate(ctx.user, ctx.block.id, "post", %{"channel" => "General", "body" => "Hi"})

    for person <- [ann, bob],
        do: assert_receive({:forwarded, ^person, "list", {:ok, [%{"Body" => "Hi"}]}}, 5_000)

    # A write re-runs what it changed; who may use the app is as it was.
    assert runs.("list") == 2
    assert checks.() == 0

    # Subscribed again after leaving, while nothing it read changed: the result kept, no run.
    {_ann, ann_owner} = hd(owners)
    Backend.LiveQueries.unsubscribe(ctx.workspace.id, "list", ann_owner)
    {_bob, bob_owner} = Enum.at(owners, 1)
    Backend.LiveQueries.unsubscribe(ctx.workspace.id, "list", bob_owner)
    :ok = Backend.LiveQueries.subscribe(ctx.workspace.id, ann, "again", list, ann_owner)
    assert_receive {:forwarded, ^ann, "again", {:ok, [%{"Body" => "Hi"}]}}, 5_000
    assert runs.("list") == 2
  end

  test "results past the workspace's limit are dropped; a server moved keeps its subscriptions",
       ctx do
    runs = count_runs()

    list = %{
      "function" => %{
        "appId" => ctx.block.id,
        "name" => "list",
        "args" => %{"channel" => "General"}
      }
    }

    owner = forwarder(ctx.user)
    :ok = Backend.LiveQueries.subscribe(ctx.workspace.id, ctx.user, "list", list, owner)
    assert_receive {:forwarded, _, "list", {:ok, []}}, 5_000
    server = Backend.LiveQueries.Server.whereis(ctx.workspace.id)
    assert_receive {:owner_is, ^server}, 1_000

    # Moved (here, to the same node): the new server has the subscription and tells the owner.
    send(server, {:hand_off, node()})
    assert_receive {:owner_is, moved}, 5_000
    assert moved != server and Backend.LiveQueries.Server.whereis(ctx.workspace.id) == moved

    {:ok, _} =
      Functions.mutate(ctx.user, ctx.block.id, "post", %{"channel" => "General", "body" => "Hi"})

    assert_receive {:forwarded, _, "list", {:ok, [%{"Body" => "Hi"}]}}, 5_000

    # Without room for it, a result isn't kept: subscribing again runs it.
    Application.put_env(:backend, :live_query_cache, workspace_bytes: 0)
    on_exit(fn -> Application.delete_env(:backend, :live_query_cache) end)
    send(moved, {:trim, 0})
    before = runs.("list")
    :ok = Backend.LiveQueries.subscribe(ctx.workspace.id, ctx.user, "again", list, owner)
    assert_receive {:forwarded, _, "again", {:ok, [%{"Body" => "Hi"}]}}, 5_000
    assert runs.("list") > before
    assert :sys.get_state(moved).bytes == 0
  end

  # How many times live queries ran each function, from now on.
  defp count_runs do
    table = :ets.new(:runs, [:public, :duplicate_bag])
    handler = "runs-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:backend, :live_queries, :run],
      fn _event, _measure, %{query: query}, table ->
        case query do
          %{app: %{function: name}} -> :ets.insert(table, {name})
          _ -> :ok
        end
      end,
      table
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    fn name -> length(:ets.lookup(table, name)) end
  end

  # How many times someone's access to an app was checked, from now on.
  defp count_access do
    counter = :counters.new(1, [])
    handler = "access-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:backend, :live_queries, :access],
      fn _event, _measure, _meta, counter -> :counters.add(counter, 1, 1) end,
      counter
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    fn -> :counters.get(counter, 1) end
  end

  # Owns live queries for the test: each result comes as `{:forwarded, user, id, outcome}`, and
  # which server has them as `{:owner_is, server}`.
  defp forwarder(user) do
    test = self()

    spawn_link(fn ->
      loop = fn loop, user ->
        receive do
          {:live_queries_owner, _workspace, server} ->
            send(test, {:owner_is, server})
            loop.(loop, user)

          {:live_transition, %{queries: queries}} ->
            for {id, outcome} <- queries, do: send(test, {:forwarded, user, id, outcome})
            loop.(loop, user)
        end
      end

      loop.(loop, user)
    end)
  end

  test "a mutation whose read was written meanwhile, by anyone, runs again", ctx do
    {:ok, %{"_id" => id}} =
      Functions.mutate(ctx.user, ctx.block.id, "post", %{
        "channel" => "General",
        "body" => "Count"
      })

    task =
      Task.async(fn -> Functions.mutate(ctx.user, ctx.block.id, "slowBump", %{"id" => id}) end)

    # An edit in the table, as the app makes it, while the mutation runs: it read 0, so it runs
    # again and adds to 10, instead of writing 1 over it.
    Process.sleep(50)

    Tables.set_cell!(ctx.workspace.id, ctx.user.id, %{
      "tableId" => ctx.table.id,
      "rowId" => id,
      "fieldId" => ctx.score.id,
      "value" => "10"
    })

    assert {:ok, nil} = Task.await(task, 30_000)

    assert {:ok, [%{"Score" => 11}], _} =
             Functions.query(ctx.user, ctx.block.id, "both", %{"ids" => [id]})
  end

  describe "many mutations at once" do
    setup do
      config = Application.get_env(:backend, Backend.Functions)
      on_exit(fn -> Application.put_env(:backend, Backend.Functions, config) end)

      # How many run again.
      retries = :counters.new(1, [])
      id = make_ref()

      :telemetry.attach(
        id,
        [:backend, :functions, :retry],
        fn _event, _attempt, _metadata, _config -> :counters.add(retries, 1, 1) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)

      wait = fn ms ->
        config = Keyword.put(config, :turn_wait_ms, ms)
        Application.put_env(:backend, Backend.Functions, config)
      end

      # However slow the machine is.
      wait.(60_000)
      %{retries: fn -> :counters.get(retries, 1) end, wait: wait}
    end

    # As many at once as there are connections for: each process keeps its own until it exits.
    defp all_at_once(ctx, calls) do
      calls
      |> Task.async_stream(
        fn {name, args} -> Functions.mutate(ctx.user, ctx.block.id, name, args) end,
        max_concurrency: 7,
        timeout: 60_000
      )
      |> Enum.map(fn {:ok, result} -> result end)
    end

    defp assert_no_turns_left do
      assert %{turns: turns, waiting: []} = :sys.get_state(Functions.Turns)
      assert turns == %{}
    end

    test "that change the same row are all made, and run again about once", ctx do
      id = post!(ctx)
      results = all_at_once(ctx, for(_ <- 1..40, do: {"bump", %{"id" => id}}))

      assert Enum.uniq(results) == [{:ok, nil}]
      assert score(ctx, id) == 40
      assert ctx.retries.() <= 80
      assert_no_turns_left()
    end

    test "that change different rows don't wait for each other", ctx do
      ids = for _ <- 1..10, do: post!(ctx)
      results = all_at_once(ctx, for(id <- ids, do: {"bump", %{"id" => id}}))

      assert Enum.uniq(results) == [{:ok, nil}]
      assert ctx.retries.() == 0
    end

    test "that change the same rows in different orders are all made", ctx do
      [a, b] = [post!(ctx), post!(ctx)]

      calls =
        for n <- 1..20 do
          {from, to} = if rem(n, 2) == 0, do: {a, b}, else: {b, a}
          {"move", %{"from" => from, "to" => to, "count" => n}}
        end

      assert ctx |> all_at_once(calls) |> Enum.uniq() == [{:ok, nil}]
      # Even calls move from a to b: 110, odd ones 100 back.
      assert {score(ctx, a), score(ctx, b)} == {-10, 10}
      assert_no_turns_left()
    end

    test "that read the whole table and change a row of their own are all made", ctx do
      ids = for _ <- 1..20, do: post!(ctx)
      results = all_at_once(ctx, for(id <- ids, do: {"scoreNext", %{"id" => id}}))

      assert Enum.uniq(results) == [{:ok, nil}]
      # Each saw those before it.
      assert ids |> Enum.map(&score(ctx, &1)) |> Enum.sort() == Enum.to_list(1..20)
      assert_no_turns_left()
    end

    test "are refused when their turn doesn't come in time, having written nothing", ctx do
      id = post!(ctx)
      row = {:row, Ecto.UUID.dump!(id)}
      :ok = Functions.Turns.take([row], 1_000)
      ctx.wait.(100)
      bump = fn -> Functions.mutate(ctx.user, ctx.block.id, "bump", %{"id" => id}) end

      assert {:error, "Too many changes to the same data at once" <> _} =
               Task.await(Task.async(bump))

      assert score(ctx, id) == 0

      # One whose caller goes away while it waits leaves nothing either.
      ctx.wait.(60_000)
      gone = Task.async(bump)
      waiting_turns(1)
      Task.shutdown(gone, :brutal_kill)
      waiting_turns(0)

      Functions.Turns.release()
      assert {:ok, nil} = bump.()
      assert score(ctx, id) == 1
      assert_no_turns_left()
    end

    defp waiting_turns(count) do
      if length(:sys.get_state(Functions.Turns).waiting) != count do
        Process.sleep(5)
        waiting_turns(count)
      end
    end
  end

  test "a mutation runs again as the workspace is when its definitions changed meanwhile", ctx do
    id = post!(ctx)
    task = bump_slowly(ctx, id)
    Process.sleep(50)
    Backend.Functions.Cache.bump!(ctx.workspace.id)

    assert {:ok, nil} = Task.await(task, 30_000)
    assert score(ctx, id) == 1
  end

  describe "a write's access" do
    test "is looked up once for calls of the same version", ctx do
      id = post!(ctx)
      bump = fn -> Functions.mutate(ctx.user, ctx.block.id, "bump", %{"id" => id}) end
      assert {:ok, nil} = bump.()

      {result, statements} = statements(bump)
      assert {:ok, nil} = result

      for table <- ~w(workspace_users permission_group_memberships permission_role_bindings
                      permission_spaces) do
        refute Enum.any?(statements, &(&1 =~ ~s(FROM "#{table}"))), "looks up #{table}"
      end
    end

    test "is what it is now once the app may only read", ctx do
      id = post!(ctx)
      assert {:ok, nil} = Functions.mutate(ctx.user, ctx.block.id, "bump", %{"id" => id})

      only_read!(ctx)

      assert {:error, "The app cannot write to" <> _} =
               Functions.mutate(ctx.user, ctx.block.id, "bump", %{"id" => id})

      assert score(ctx, id) == 1
    end

    test "is checked again if it's taken away while the mutation runs", ctx do
      id = post!(ctx)
      task = bump_slowly(ctx, id)
      Process.sleep(50)
      only_read!(ctx)

      assert {:error, "The app cannot write to" <> _} = Task.await(task, 30_000)
      assert score(ctx, id) == 0
    end

    test "to a row follows the row's page, which the workspace's version doesn't count", ctx do
      id = post!(ctx)
      # A row whose page wasn't opened yet has none.
      Repo.delete!(Repo.get!(Block, id))
      assert {:ok, nil} = Functions.mutate(ctx.user, ctx.block.id, "bump", %{"id" => id})
      version = Backend.Functions.Cache.version(ctx.workspace.id)

      now = DateTime.utc_now()

      Repo.insert_all(Block, [
        %{
          id: id,
          workspace_id: ctx.workspace.id,
          space_id: ctx.table.space_id,
          type: :page,
          alive: true,
          parent_id: ctx.table.id,
          table_row: true,
          children: [],
          properties: %{},
          permission_mode: "restricted",
          text: "",
          created_by: ctx.user.id,
          updated_by: ctx.user.id,
          inserted_at: now,
          updated_at: now
        }
      ])

      assert Backend.Functions.Cache.version(ctx.workspace.id) == version

      assert {:error, "The app cannot write to" <> _} =
               Functions.mutate(ctx.user, ctx.block.id, "bump", %{"id" => id})
    end

    defp only_read!(ctx) do
      viewer = Repo.get_by!(Role, workspace_id: ctx.workspace.id, seed_key: "viewer")

      Permissions.RoleBinding
      |> Repo.get_by!(principal_id: ctx.app_user.id, scope_id: ctx.table.id)
      |> Ecto.Changeset.change(role_id: viewer.id)
      |> Repo.update!()
    end
  end

  test "a mutation's rows keep the creation time it read; writes it didn't await are made", ctx do
    assert {:ok, id} = Functions.mutate(ctx.user, ctx.block.id, "stamp", %{})

    assert {:ok, [%{"Score" => score, "_creationTime" => score}], _} =
             Functions.query(ctx.user, ctx.block.id, "both", %{"ids" => [id]})

    assert {:ok, 1} = Functions.mutate(ctx.user, ctx.block.id, "forget", %{})

    assert {:ok, ["Unawaited"], _} =
             Functions.query(ctx.user, ctx.block.id, "recent", %{})
             |> then(fn {:ok, rows, read} ->
               {:ok, Enum.map(rows, & &1["Body"]) -- ["Stamped"], read}
             end)
  end

  test "take reads past a page; the clock is fixed before the module runs; compute adds up",
       ctx do
    # Past a page of 200.
    Repo.transaction(fn ->
      for _ <- 1..201 do
        Tables.create_row!(ctx.workspace.id, ctx.user.id, Ecto.UUID.generate(), %{
          "tableId" => ctx.table.id
        })
      end
    end)

    assert {:ok, 201, _} = Functions.query(ctx.user, ctx.block.id, "some", %{"count" => 230})
    assert {:ok, [same, same], _} = Functions.query(ctx.user, ctx.block.id, "clock", %{})

    assert {:error, "The function ran too long"} =
             Functions.query(ctx.user, ctx.block.id, "busy", %{})
  end

  test "a mutation sent again with its request id is made once", ctx do
    request = Ecto.UUID.generate()
    args = %{"channel" => "General", "body" => "Once"}

    assert {:ok, %{"_id" => id}} = Functions.mutate(ctx.user, ctx.block.id, "post", args, request)

    assert {:ok, %{"_id" => ^id}} =
             Functions.mutate(ctx.user, ctx.block.id, "post", args, request)

    assert {:ok, [_one], _} =
             Functions.query(ctx.user, ctx.block.id, "list", %{"channel" => "General"})
  end

  test "an app works with its own access, for whoever may use it, who is ctx.auth", ctx do
    guest = guest!(ctx)
    share!(ctx, guest.id, "viewer", ctx.block.id)

    # The guest can't read the table, the app can.
    refute Backend.Authz.can?(guest, :view, Repo.get!(Block, ctx.table.id))

    {:ok, _} =
      Functions.mutate(ctx.user, ctx.block.id, "post", %{"channel" => "General", "body" => "Hi"})

    assert {:ok, [%{"Body" => "Hi"}], _} =
             Functions.query(guest, ctx.block.id, "list", %{"channel" => "General"})

    assert {:ok,
            %{
              "id" => id,
              "name" => _,
              "email" => _,
              "canEdit" => false,
              "canManage" => false,
              "groups" => []
            }, _} =
             Functions.query(guest, ctx.block.id, "whoami", %{})

    assert id == guest.id

    assert {:ok, %{"id" => owner_id, "canEdit" => true, "canManage" => true, "groups" => []}, _} =
             Functions.query(ctx.user, ctx.block.id, "whoami", %{})

    assert owner_id == ctx.user.id

    # Group memberships appear in ctx.auth.groups sorted by name and update after membership/name changes.
    {:ok, support} = Permissions.create_group(ctx.user, ctx.workspace, %{name: "Support"})
    {:ok, admins} = Permissions.create_group(ctx.user, ctx.workspace, %{name: "Admins"})
    {:ok, _} = Permissions.add_group_member(ctx.user, support, guest.id)
    {:ok, _} = Permissions.add_group_member(ctx.user, admins, guest.id)

    assert {:ok,
            %{
              "groups" => [
                %{"id" => admins_id, "name" => "Admins"},
                %{"id" => support_id, "name" => "Support"}
              ]
            }, _} = Functions.query(guest, ctx.block.id, "whoami", %{})

    assert admins_id == admins.id
    assert support_id == support.id

    {:ok, renamed} = Permissions.update_group(ctx.user, support, %{name: "Customer Care"})
    {:ok, _} = Permissions.remove_group_member(ctx.user, admins, guest.id)

    assert {:ok, %{"groups" => [%{"id" => ^support_id, "name" => "Customer Care"}]}, _} =
             Functions.query(guest, ctx.block.id, "whoami", %{})

    {:ok, _} = Permissions.delete_group(ctx.user, renamed)

    assert {:ok, %{"groups" => []}, _} = Functions.query(guest, ctx.block.id, "whoami", %{})

    # Someone who can't use the app can't.
    other = guest!(ctx)
    assert :forbidden = Functions.query(other, ctx.block.id, "whoami", %{})
  end

  test "functions store, read, and index datetime fields as Unix epoch millisecond numbers",
       ctx do
    starts =
      Tables.create_field!(ctx.workspace.id, ctx.user.id, Ecto.UUID.generate(), %{
        "tableId" => ctx.table.id,
        "name" => "Start",
        "type" => "datetime",
        "rank" => "bStart",
        "config" => %{"dateFormat" => "iso", "includeTime" => false}
      })

    ends =
      Tables.create_field!(ctx.workspace.id, ctx.user.id, Ecto.UUID.generate(), %{
        "tableId" => ctx.table.id,
        "name" => "End",
        "type" => "datetime",
        "rank" => "bEnd",
        "config" => %{"dateFormat" => "iso", "includeTime" => true}
      })

    RowIndexes.declare!(ctx.workspace.id, ctx.table.id, "by_start", [starts.id])
    RowIndexes.declare!(ctx.workspace.id, ctx.table.id, "by_end", [ends.id])

    source = """
    export const seedDates = appMutation(async (ctx) => {
      const a = await ctx.db.insert("Messages", {
        Body: "First",
        Start: Date.UTC(2026, 10, 10),
        End: Date.UTC(2026, 10, 12, 17, 0)
      });
      const b = await ctx.db.insert("Messages", {
        Body: "Second",
        Start: Date.UTC(2026, 10, 13, 14, 0),
        End: Date.UTC(2026, 10, 13, 17, 0)
      });
      return { a, b };
    });

    export const byStart = appQuery(async (ctx, { since }) => {
      const rows = await ctx.db
        .query("Messages")
        .withIndex("by_start", (q) => q.gte("Start", since))
        .collect();
      return rows.map((r) => ({ body: r.Body, start: r.Start, end: r.End }));
    });

    export const byEnd = appQuery(async (ctx, { until }) => {
      const rows = await ctx.db
        .query("Messages")
        .withIndex("by_end", (q) => q.lte("End", until))
        .collect();
      return rows.map((r) => ({ body: r.Body, end: r.End }));
    });
    """

    date_app =
      Blocks.create_child!(ctx.root, ctx.user, %{
        type: :app,
        text: "Dates app",
        properties: %{
          "uiHashes" => %{},
          "tables" => [%{"alias" => "Messages", "tableId" => ctx.table.id}],
          "functionsHash" => put_fn_blob!(ctx.workspace.id, source)
        }
      })

    {:ok, %{user: date_app_user}} = Apps.open(ctx.user, date_app.id)

    {:ok, _} =
      Permissions.create_binding(ctx.user, ctx.workspace, %{
        principalType: "user",
        principalId: date_app_user.id,
        roleId: Repo.get_by!(Role, workspace_id: ctx.workspace.id, seed_key: "editor").id,
        scopeType: "resource",
        scopeId: ctx.table.id
      })

    assert {:ok, %{"a" => _, "b" => _}} =
             Functions.mutate(ctx.user, date_app.id, "seedDates", %{})

    nov10 = DateTime.to_unix(~U[2026-11-10 00:00:00Z], :millisecond)
    nov12_17 = DateTime.to_unix(~U[2026-11-12 17:00:00Z], :millisecond)
    nov13_14 = DateTime.to_unix(~U[2026-11-13 14:00:00Z], :millisecond)
    nov13_17 = DateTime.to_unix(~U[2026-11-13 17:00:00Z], :millisecond)

    assert {:ok, rows, _} =
             Functions.query(ctx.user, date_app.id, "byStart", %{"since" => nov10})

    assert [
             %{"body" => "First", "start" => ^nov10, "end" => ^nov12_17},
             %{"body" => "Second", "start" => ^nov13_14, "end" => ^nov13_17}
           ] = rows

    # Independent index on End works directly with epoch ms bounds.
    assert {:ok, ended, _} =
             Functions.query(ctx.user, date_app.id, "byEnd", %{"until" => nov12_17})

    assert [%{"body" => "First", "end" => ^nov12_17}] = ended
  end

  test "unique_id formatting & indexing, relation indexing, datetime eq, last_edited_time ms, and boolean defaults",
       ctx do
    unique_id =
      Repo.get_by!(Backend.Tables.Field, table_id: ctx.table.id, type: :unique_id)

    Tables.update_field!(ctx.workspace.id, ctx.user.id, unique_id.id, %{
      "tableId" => ctx.table.id,
      "config" => %{"prefix" => "MSG"}
    })

    reply =
      Repo.get_by!(Backend.Tables.Field, table_id: ctx.table.id, name: "Reply")

    starts =
      Tables.create_field!(ctx.workspace.id, ctx.user.id, Ecto.UUID.generate(), %{
        "tableId" => ctx.table.id,
        "name" => "Start",
        "type" => "datetime",
        "rank" => "bStart",
        "config" => %{"dateFormat" => "iso", "includeTime" => true}
      })

    done =
      Tables.create_field!(ctx.workspace.id, ctx.user.id, Ecto.UUID.generate(), %{
        "tableId" => ctx.table.id,
        "name" => "Done",
        "type" => "boolean",
        "rank" => "bDone",
        "config" => %{}
      })

    _ = done

    RowIndexes.declare!(ctx.workspace.id, ctx.table.id, "by_uid", [unique_id.id])
    RowIndexes.declare!(ctx.workspace.id, ctx.table.id, "by_reply", [reply.id])
    RowIndexes.declare!(ctx.workspace.id, ctx.table.id, "by_start", [starts.id])

    source = """
    export const seed = appMutation(async (ctx) => {
      const ts = Date.UTC(2026, 10, 13, 14, 0);
      const first = await ctx.db.insert("Messages", { Body: "Root", Start: ts });
      const second = await ctx.db.insert("Messages", { Body: "Child", Reply: [first], Done: true });
      return { first, second, ts };
    });

    export const inspect = appQuery(async (ctx, { id }) => {
      return await ctx.db.get(id);
    });

    export const byUid = appQuery(async (ctx, { uid }) => {
      return await ctx.db
        .query("Messages")
        .withIndex("by_uid", (q) => q.eq("Unique ID", uid))
        .first();
    });

    export const byReply = appQuery(async (ctx, { parentId }) => {
      return await ctx.db
        .query("Messages")
        .withIndex("by_reply", (q) => q.eq("Reply", parentId))
        .collect();
    });

    export const byStart = appQuery(async (ctx, { ts }) => {
      return await ctx.db
        .query("Messages")
        .withIndex("by_start", (q) => q.eq("Start", ts))
        .collect();
    });
    """

    types_app =
      Blocks.create_child!(ctx.root, ctx.user, %{
        type: :app,
        text: "Types app",
        properties: %{
          "uiHashes" => %{},
          "tables" => [%{"alias" => "Messages", "tableId" => ctx.table.id}],
          "functionsHash" => put_fn_blob!(ctx.workspace.id, source)
        }
      })

    {:ok, %{user: types_app_user}} = Apps.open(ctx.user, types_app.id)

    {:ok, _} =
      Permissions.create_binding(ctx.user, ctx.workspace, %{
        principalType: "user",
        principalId: types_app_user.id,
        roleId: Repo.get_by!(Role, workspace_id: ctx.workspace.id, seed_key: "editor").id,
        scopeType: "resource",
        scopeId: ctx.table.id
      })

    assert {:ok, %{"first" => first, "second" => second, "ts" => ts}} =
             Functions.mutate(ctx.user, types_app.id, "seed", %{})

    # Inspect first doc: formatted unique_id, epoch ms last_edited_time, boolean defaults to false.
    assert {:ok, first_doc, _} =
             Functions.query(ctx.user, types_app.id, "inspect", %{"id" => first})

    assert is_binary(first_doc["Unique ID"]) and
             String.starts_with?(first_doc["Unique ID"], "MSG-")

    assert is_integer(first_doc["Last edited time"])
    assert is_integer(first_doc["_creationTime"])
    assert first_doc["Done"] === false

    assert {:ok, second_doc, _} =
             Functions.query(ctx.user, types_app.id, "inspect", %{"id" => second})

    assert second_doc["Done"] === true

    # Lookup by formatted unique_id through index.
    assert {:ok, found_uid, _} =
             Functions.query(ctx.user, types_app.id, "byUid", %{"uid" => second_doc["Unique ID"]})

    assert found_uid["_id"] == second

    # Lookup by relation through index (and null for empty).
    assert {:ok, replies, _} =
             Functions.query(ctx.user, types_app.id, "byReply", %{"parentId" => first})

    assert Enum.map(replies, & &1["_id"]) == [second]

    assert {:ok, top_level, _} =
             Functions.query(ctx.user, types_app.id, "byReply", %{"parentId" => nil})

    assert first in Enum.map(top_level, & &1["_id"])
    refute second in Enum.map(top_level, & &1["_id"])

    # Lookup by datetime exact eq() and null (is_empty) through index.
    assert {:ok, at_ts, _} =
             Functions.query(ctx.user, types_app.id, "byStart", %{"ts" => ts})

    assert Enum.map(at_ts, & &1["_id"]) == [first]

    assert {:ok, no_start, _} =
             Functions.query(ctx.user, types_app.id, "byStart", %{"ts" => nil})

    assert second in Enum.map(no_start, & &1["_id"])
    refute first in Enum.map(no_start, & &1["_id"])
  end

  # The statements `fun` makes in this process.
  defp statements(fun) do
    test = self()
    handler = "statements-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:backend, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        if self() == test, do: send(test, {:statement, metadata.query})
      end,
      nil
    )

    result =
      try do
        fun.()
      after
        :telemetry.detach(handler)
      end

    {result, collect_statements([])}
  end

  defp collect_statements(statements) do
    receive do
      {:statement, query} -> collect_statements([query | statements])
    after
      0 -> Enum.reverse(statements)
    end
  end

  test "visibility tiers (public, app, internal) and ctx.runQuery / ctx.runMutation", ctx do
    source = """
    export const pubQ = publicQuery(async (ctx) => ({
      vis: "public",
      via: await ctx.runQuery("intQ", { label: "from-pub" }),
    }));
    export const appQ = appQuery(async (ctx) => ({
      vis: "app",
      via: await ctx.runQuery("intQ", { label: "from-app" }),
    }));
    export const intQ = internalQuery({
      args: { label: v.string() },
      handler: async (ctx, { label }) => ({
        label,
        count: (await ctx.db.query("Messages").collect()).length,
        caller: ctx.auth?.id ?? null,
      }),
    });

    export const pubM = publicMutation(async (ctx, { body }) => {
      const id = await ctx.runMutation("intM", { body });
      const snap = await ctx.runQuery("intQ", { label: "after-write" });
      return { id, count: snap.count };
    });
    export const appM = appMutation(async (ctx, { body }) => {
      return await ctx.runMutation("intM", { body });
    });
    export const intM = internalMutation({
      args: { body: v.string() },
      handler: async (ctx, { body }) => {
        return await ctx.db.insert("Messages", { Body: body });
      },
    });

    export const illegalMutFromQuery = publicQuery(async (ctx) => {
      return await ctx.runMutation("intM", { body: "nope" });
    });

    export const sneakWriteInSubQuery = internalQuery(async (ctx) => {
      return await ctx.db.insert("Messages", { Body: "sneak" });
    });

    export const callSneakSubQuery = publicMutation(async (ctx) => {
      return await ctx.runQuery("sneakWriteInSubQuery", {});
    });

    export const recurse = internalQuery(async (ctx, { n }) => {
      if (n <= 0) return "done";
      return await ctx.runQuery("recurse", { n: n - 1 });
    });
    """

    vis_app =
      Blocks.create_child!(ctx.root, ctx.user, %{
        type: :app,
        text: "Visibility app",
        properties: %{
          "uiHashes" => %{},
          "tables" => [%{"alias" => "Messages", "tableId" => ctx.table.id}],
          "functionsHash" => put_fn_blob!(ctx.workspace.id, source)
        }
      })

    {:ok, %{user: vis_app_user}} = Apps.open(ctx.user, vis_app.id)
    share!(ctx, vis_app_user.id, "editor", ctx.table.id)

    # :app_ui (default) can call public and app, NOT internal
    assert {:ok, %{"vis" => "public", "via" => %{"label" => "from-pub", "count" => 0}}, _} =
             Functions.query(ctx.user, vis_app.id, "pubQ", %{}, visibility_scope: :app_ui)

    assert {:ok, %{"vis" => "app", "via" => %{"label" => "from-app", "count" => 0}}, _} =
             Functions.query(ctx.user, vis_app.id, "appQ", %{}, visibility_scope: :app_ui)

    assert :forbidden =
             Functions.query(ctx.user, vis_app.id, "intQ", %{"label" => "direct"},
               visibility_scope: :app_ui
             )

    assert :forbidden =
             Functions.mutate(ctx.user, vis_app.id, "intM", %{"body" => "direct"}, nil,
               visibility_scope: :app_ui
             )

    # :external_client can call ONLY public, NOT app or internal
    assert {:ok, %{"vis" => "public"}, _} =
             Functions.query(ctx.user, vis_app.id, "pubQ", %{},
               visibility_scope: :external_client
             )

    assert :forbidden =
             Functions.query(ctx.user, vis_app.id, "appQ", %{},
               visibility_scope: :external_client
             )

    assert :forbidden =
             Functions.query(ctx.user, vis_app.id, "intQ", %{"label" => "ext"},
               visibility_scope: :external_client
             )

    assert :forbidden =
             Functions.mutate(ctx.user, vis_app.id, "appM", %{"body" => "ext"}, nil,
               visibility_scope: :external_client
             )

    assert :forbidden =
             Functions.mutate(ctx.user, vis_app.id, "intM", %{"body" => "ext"}, nil,
               visibility_scope: :external_client
             )

    # :server can call public, app, AND internal directly
    assert {:ok, %{"label" => "srv", "count" => 0}, _} =
             Functions.query(ctx.user, vis_app.id, "intQ", %{"label" => "srv"},
               visibility_scope: :server
             )

    # Public mutation calls internalMutation + internalQuery in the same transaction
    assert {:ok, %{"id" => inserted_id, "count" => 1}} =
             Functions.mutate(ctx.user, vis_app.id, "pubM", %{"body" => "Via internal"}, nil,
               visibility_scope: :external_client
             )

    assert is_binary(inserted_id)

    # Query cannot call runMutation
    assert {:error, msg} = Functions.query(ctx.user, vis_app.id, "illegalMutFromQuery", %{})
    assert msg =~ "runMutation"

    # Sub-query called from a mutation receives read-only db
    assert {:error, msg} = Functions.mutate(ctx.user, vis_app.id, "callSneakSubQuery", %{})
    assert msg =~ "Only a mutation writes"

    # Recursion depth limit is enforced
    assert {:error, msg} =
             Functions.query(ctx.user, vis_app.id, "recurse", %{"n" => 25},
               visibility_scope: :server
             )

    assert msg =~ "depth"
  end

  defp bodies(ctx) do
    {:ok, bodies, _read} = Functions.query(ctx.user, ctx.block.id, "bodies", %{})
    bodies
  end

  defp guest!(ctx) do
    {:ok, {user, _identity}} =
      Accounts.register_workspace_user(ctx.workspace, %{
        name: "Guest",
        email: "guest-#{System.unique_integer([:positive])}@example.local",
        password: "very-secure-password",
        account_type: "guest"
      })

    user
  end

  defp post!(ctx) do
    args = %{"channel" => "General", "body" => "Count"}
    {:ok, %{"_id" => id}} = Functions.mutate(ctx.user, ctx.block.id, "post", args)
    id
  end

  defp bump_slowly(ctx, id),
    do: Task.async(fn -> Functions.mutate(ctx.user, ctx.block.id, "slowBump", %{"id" => id}) end)

  defp score(ctx, id) do
    {:ok, [row], _} = Functions.query(ctx.user, ctx.block.id, "both", %{"ids" => [id]})
    row["Score"]
  end

  defp put_fn_blob!(workspace_id, source),
    do: workspace_id |> Backend.Apps.Blobs.put_blob!(source) |> elem(0)

  defp share!(ctx, user_id, role, block_id) do
    {:ok, _} =
      Permissions.create_binding(ctx.user, ctx.workspace, %{
        principalType: "user",
        principalId: user_id,
        roleId: Repo.get_by!(Role, workspace_id: ctx.workspace.id, seed_key: role).id,
        scopeType: "resource",
        scopeId: block_id
      })
  end
end
