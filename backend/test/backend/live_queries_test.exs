defmodule Backend.LiveQueriesTest do
  # Writes commit, as live queries follow the change log of committed transactions; each test
  # has its own workspace.
  use ExUnit.Case

  alias Backend.{Accounts, Blocks, LiveQueries, Permissions, Repo, Tables}
  alias Backend.Blocks.Block
  alias Backend.Tables.Field

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(Repo, :auto)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.mode(Repo, :manual) end)

    {:ok, {user, workspace, _identity, root}} =
      Accounts.register_workspace(%{
        name: "Live queries",
        email: "live-queries-#{System.unique_integer([:positive])}@example.local",
        password: "very-secure-password",
        workspace_name: "Live queries"
      })

    # Committed: removed with everything in it when the test ends.
    on_exit(fn ->
      Repo.query!("DELETE FROM workspaces WHERE id = $1", [Ecto.UUID.dump!(workspace.id)])
    end)

    table = fn name ->
      table =
        Blocks.create_child!(Repo.get!(Block, root.id), user, %{type: :table, text: name})

      Tables.ensure_required_fields!(workspace.id, user.id, table.id)
      table
    end

    messages = table.("Messages")
    projects = table.("Projects")

    create = fn table, name, type, config ->
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => name,
        "type" => type,
        "rank" => "b#{System.unique_integer([:positive])}",
        "config" => config
      })
    end

    channel = create.(messages, "Channel", "select", %{})
    body = create.(messages, "Body", "text", %{})
    create.(messages, "Score", "number", %{})

    [general, random] =
      for name <- ["General", "Random"] do
        Tables.create_field_option!(workspace.id, user.id, Ecto.UUID.generate(), %{
          "tableId" => messages.id,
          "fieldId" => channel.id,
          "name" => name,
          "rank" => "a#{name}"
        }).id
      end

    # Projects link to messages one way: a message can be in many projects.
    links =
      create.(projects, "Messages", "relation", %{
        "targetTableId" => messages.id,
        "cardinality" => "many"
      })

    bodies =
      create.(projects, "Bodies", "rollup", %{
        "relationFieldId" => links.id,
        "targetFieldId" => body.id,
        "aggregation" => "show_original"
      })

    # Owns the test's queries: their transitions come to the test as one message per result.
    test = self()

    owner =
      spawn_link(fn ->
        forward = fn forward ->
          receive do
            {:live_transition, transition} ->
              send(test, {:transition, transition})

              for {id, outcome} <- transition.queries do
                case outcome do
                  {:ok, result} -> send(test, {:live_query, id, result})
                  {:error, reason} -> send(test, {:live_query_failed, id, reason})
                end
              end
          end

          forward.(forward)
        end

        forward.(forward)
      end)

    %{
      owner: owner,
      workspace: workspace,
      root: root,
      user: user,
      messages: messages,
      projects: projects,
      channel: channel,
      body: body,
      general: general,
      random: random,
      links: links,
      bodies: Repo.get!(Field, bodies.id)
    }
  end

  test "pinned pages keep their range: rows written into one grow it, and it says where to split",
       ctx do
    for body <- ~w(a c e g i), do: message!(ctx, ctx.general, body)
    order = [%{"fieldId" => ctx.body.id, "direction" => "asc"}]
    query = %{"tableId" => ctx.messages.id, "orderBy" => order, "limit" => 2, "pin" => true}
    bodies = fn result -> Enum.map(result.rows, &value(result, &1, ctx.body)) end

    :ok = subscribe(ctx, "first", query)
    assert_receive {:live_query, "first", first}, 2_000
    assert bodies.(first) == ~w(a c)
    assert %{hasMore: true, endCursor: end_cursor} = first.page

    :ok =
      subscribe(ctx, "second", Map.put(query, "cursor", end_cursor))

    assert_receive {:live_query, "second", second}, 2_000
    assert bodies.(second) == ~w(e g)
    assert %{endCursor: second_end} = second.page

    :ok =
      subscribe(ctx, "last", Map.put(query, "cursor", second_end))

    assert_receive {:live_query, "last", last}, 2_000
    assert bodies.(last) == ~w(i)
    assert last.page.hasMore == false

    # Into the first page's range: it grows, and only it runs again.
    message!(ctx, ctx.general, "b")
    LiveQueries.changed(ctx.workspace.id)
    assert await(ctx, "first", ~w(a b c))
    refute_receive {:live_query, "second", _}, 300
    refute_receive {:live_query, "last", _}, 10

    # After every page: the last page takes it, alone.
    message!(ctx, ctx.general, "z")
    LiveQueries.changed(ctx.workspace.id)
    assert await(ctx, "last", ~w(i z))
    refute_receive {:live_query, "first", _}, 300
    refute_receive {:live_query, "second", _}, 10

    # A row in the second page's range changed: that page runs again, the others don't.
    second_row = Enum.at(second.rows, 0)
    set!(ctx, ctx.messages, second_row, ctx.body, "f")
    LiveQueries.changed(ctx.workspace.id)
    assert await(ctx, "second", ~w(f g))
    refute_receive {:live_query, "first", _}, 300
    refute_receive {:live_query, "last", _}, 10

    # The last page has no end: it grows past its limit, and past twice it says where to split.
    for body <- ~w(z1 z2), do: message!(ctx, ctx.general, body)
    LiveQueries.changed(ctx.workspace.id)
    assert %{page: %{hasMore: false, splitCursor: nil}} = await(ctx, "last", ~w(i z z1 z2))
    message!(ctx, ctx.general, "z3")
    LiveQueries.changed(ctx.workspace.id)
    assert %{page: %{splitCursor: split}} = await(ctx, "last", ~w(i z z1 z2 z3))
    assert is_binary(split)

    # Past twice its limit: where to split it.
    for body <- ~w(b1 b2), do: message!(ctx, ctx.general, body)
    LiveQueries.changed(ctx.workspace.id)
    big = await(ctx, "first", ~w(a b b1 b2 c))
    assert is_binary(big.page.splitCursor)

    :ok =
      subscribe(ctx, "split", query |> Map.put("endCursor", big.page.splitCursor))

    assert_receive {:live_query, "split", split}, 2_000
    assert bodies.(split) == ~w(a b)
  end

  test "a query is pushed again when a row of its page changes", ctx do
    message = message!(ctx, ctx.general, "Hello")

    :ok =
      subscribe(ctx, "all", %{"tableId" => ctx.messages.id})

    assert_receive {:live_query, "all", first}, 2_000
    assert value(first, message, ctx.body) == "Hello"

    set!(ctx, ctx.messages, message, ctx.body, "Edited")
    LiveQueries.changed(ctx.workspace.id)
    assert_receive {:live_query, "all", second}, 2_000
    assert value(second, message, ctx.body) == "Edited"

    # Nothing changed: nothing is pushed.
    LiveQueries.changed(ctx.workspace.id)
    refute_receive {:live_query, "all", _}, 300
  end

  test "a new row re-runs only the queries whose equality conditions it meets", ctx do
    message!(ctx, ctx.general, "First")

    for {id, option} <- [{"general", ctx.general}, {"random", ctx.random}] do
      :ok =
        subscribe(ctx, id, %{
          "tableId" => ctx.messages.id,
          "filter" => %{"fieldId" => ctx.channel.id, "operator" => "equals", "value" => option}
        })

      assert_receive {:live_query, ^id, _}, 2_000
    end

    added = message!(ctx, ctx.general, "Second")
    LiveQueries.changed(ctx.workspace.id)
    assert_receive {:live_query, "general", result}, 2_000
    assert added.id in Enum.map(result.rows, & &1.id)
    refute_receive {:live_query, "random", _}, 300

    # Moved to the other channel: it leaves one page and enters the other.
    set!(ctx, ctx.messages, added, ctx.channel, ctx.random)
    LiveQueries.changed(ctx.workspace.id)
    assert_receive {:live_query, "general", general}, 2_000
    assert_receive {:live_query, "random", random}, 2_000
    refute added.id in Enum.map(general.rows, & &1.id)
    assert added.id in Enum.map(random.rows, & &1.id)
  end

  test "a page read through an index re-runs only for rows sorted into it", ctx do
    score = Repo.get_by!(Field, table_id: ctx.messages.id, name: "Score")

    Backend.Tables.RowIndexes.declare!(ctx.workspace.id, ctx.messages.id, "channel_score", [
      ctx.channel.id,
      score.id
    ])

    rows =
      for value <- ["1", "2", "3", "4", "5"] do
        row = message!(ctx, ctx.general, value)
        set!(ctx, ctx.messages, row, score, value)
        row
      end

    three = Enum.at(rows, 2)
    filter = %{"fieldId" => ctx.channel.id, "operator" => "equals", "value" => ctx.general}

    # Pages of two: 1, 2 and 5, 4.
    for {id, direction} <- [{"first", "asc"}, {"last", "desc"}] do
      :ok =
        subscribe(ctx, id, %{
          "tableId" => ctx.messages.id,
          "filter" => filter,
          "orderBy" => [%{"fieldId" => score.id, "direction" => direction, "nulls" => "last"}],
          "limit" => 2
        })

      assert_receive {:live_query, ^id, _}, 2_000
    end

    # Still between the pages: neither re-runs.
    set!(ctx, ctx.messages, three, score, "3.5")
    LiveQueries.changed(ctx.workspace.id)
    refute_receive {:live_query, _, _}, 300

    # Into the last page only.
    set!(ctx, ctx.messages, three, score, "4.5")
    LiveQueries.changed(ctx.workspace.id)
    assert_receive {:live_query, "last", last}, 2_000
    assert Enum.map(last.rows, & &1.id) == [Enum.at(rows, 4).id, three.id]
    refute_receive {:live_query, "first", _}, 300

    # Out of the last page, into the first.
    set!(ctx, ctx.messages, three, score, "0")
    LiveQueries.changed(ctx.workspace.id)
    assert_receive {:live_query, "first", first}, 2_000
    assert_receive {:live_query, "last", _}, 2_000
    assert hd(first.rows).id == three.id
  end

  test "a computed rollup's linked rows are part of what the query read", ctx do
    message = message!(ctx, ctx.general, "Linked")
    other = message!(ctx, ctx.general, "Not linked")

    project =
      Tables.create_row!(ctx.workspace.id, ctx.user.id, Ecto.UUID.generate(), %{
        "tableId" => ctx.projects.id
      })

    Tables.add_relation!(ctx.workspace.id, ctx.user.id, %{
      "tableId" => ctx.projects.id,
      "rowId" => project.id,
      "fieldId" => ctx.links.id,
      "targetRowId" => message.id
    })

    :ok =
      subscribe(ctx, "projects", %{
        "tableId" => ctx.projects.id
      })

    assert_receive {:live_query, "projects", first}, 2_000
    assert value(first, project, ctx.bodies) == ["Linked"]

    set!(ctx, ctx.messages, other, ctx.body, "Still not linked")
    LiveQueries.changed(ctx.workspace.id)
    refute_receive {:live_query, "projects", _}, 300

    set!(ctx, ctx.messages, message, ctx.body, "Changed")
    LiveQueries.changed(ctx.workspace.id)
    assert_receive {:live_query, "projects", second}, 2_000
    assert value(second, project, ctx.bodies) == ["Changed"]
  end

  test "a query ends when unsubscribed or its owner exits", ctx do
    message = message!(ctx, ctx.general, "Hello")

    :ok =
      subscribe(ctx, "all", %{"tableId" => ctx.messages.id})

    assert_receive {:live_query, "all", _}, 2_000
    LiveQueries.unsubscribe(ctx.workspace.id, "all", ctx.owner)

    set!(ctx, ctx.messages, message, ctx.body, "Edited")
    LiveQueries.changed(ctx.workspace.id)
    refute_receive {:live_query, "all", _}, 300

    # A query that can't run says so, and stays.
    :ok =
      subscribe(ctx, "bad", %{
        "tableId" => ctx.messages.id,
        "orderBy" => [%{"fieldId" => Ecto.UUID.generate()}]
      })

    assert_receive {:live_query_failed, "bad", _}, 2_000
  end

  test "one commit's results come together, and a sync comes after what it waited for", ctx do
    message!(ctx, ctx.general, "First")

    for id <- ["one", "two"] do
      :ok = subscribe(ctx, id, %{"tableId" => ctx.messages.id})
      assert_receive {:live_query, ^id, _}, 2_000
    end

    added = message!(ctx, ctx.general, "Second")
    LiveQueries.sync(ctx.workspace.id, "after-write", ctx.owner)

    # Both queries in one transition, with the sync, of a snapshot with the write.
    assert_receive {:transition, %{queries: queries, syncs: ["after-write"]}}, 2_000

    assert [{"one", {:ok, one}}, {"two", {:ok, two}}] = Enum.sort(queries)
    assert added.id in Enum.map(one.rows, & &1.id)
    assert added.id in Enum.map(two.rows, & &1.id)

    # Nothing to show: the sync comes alone.
    LiveQueries.sync(ctx.workspace.id, "idle", ctx.owner)
    assert_receive {:transition, %{queries: [], syncs: ["idle"]}}, 2_000
  end

  test "a query through a view runs again when the view changes, and sends only a new result",
       ctx do
    message!(ctx, ctx.general, "General")
    message!(ctx, ctx.random, "Random")

    view =
      Blocks.create_child!(Repo.get!(Block, ctx.messages.id), ctx.user, %{
        type: :table_view,
        text: "View",
        properties: %{"viewType" => "grid", "tableBlockId" => ctx.messages.id}
      })

    :ok = subscribe(ctx, "view", %{"tableId" => ctx.messages.id, "viewId" => view.id})
    assert_receive {:live_query, "view", first}, 2_000
    assert length(first.rows) == 2

    # Renamed: it runs again, with the same result, which isn't sent.
    view |> Ecto.Changeset.change(text: "Renamed") |> Repo.update!()
    LiveQueries.sync(ctx.workspace.id, "renamed", ctx.owner)
    assert_receive {:transition, %{queries: [], syncs: ["renamed"]}}, 2_000

    # Its locked filter changed: the new result comes.
    filter = %{"fieldId" => ctx.channel.id, "operator" => "equals", "value" => ctx.general}

    view
    |> Repo.reload!()
    |> Ecto.Changeset.change(properties: Map.put(view.properties, "filter", filter))
    |> Repo.update!()

    LiveQueries.changed(ctx.workspace.id)
    assert_receive {:live_query, "view", filtered}, 2_000
    assert length(filtered.rows) == 1
  end

  test "access is that of the moment: a share taken away, or a member made a guest, stops the rows",
       ctx do
    {:ok, _} = Permissions.update_resource(ctx.user, ctx.root, %{permissionMode: "restricted"})
    message!(ctx, ctx.general, "Shared")

    view =
      Blocks.create_child!(Repo.get!(Block, ctx.messages.id), ctx.user, %{
        type: :table_view,
        text: "Members",
        properties: %{"viewType" => "grid", "tableBlockId" => ctx.messages.id}
      })

    {:ok, {member, _identity}} =
      Accounts.register_workspace_user(ctx.workspace, %{
        name: "Member",
        email: "member-#{System.unique_integer([:positive])}@example.local",
        password: "very-secure-password",
        account_type: "member"
      })

    assert :forbidden =
             LiveQueries.run(member, %{table_id: ctx.messages.id, params: %{"viewId" => view.id}})

    viewer =
      Repo.get_by!(Backend.Permissions.Role,
        workspace_id: ctx.workspace.id,
        seed_key: "viewer"
      )

    {:ok, binding} =
      Permissions.create_binding(ctx.user, ctx.workspace, %{
        principalType: "workspace_members",
        principalId: ctx.workspace.id,
        roleId: viewer.id,
        scopeType: "resource",
        scopeId: ctx.messages.id,
        appliesToChildren: true
      })

    for id <- ["table", "view"] do
      query = %{"tableId" => ctx.messages.id}
      query = if id == "view", do: Map.put(query, "viewId", view.id), else: query
      :ok = LiveQueries.subscribe(ctx.workspace.id, member, id, query, ctx.owner)
      assert_receive {:live_query, ^id, %{rows: [_]}}, 2_000
    end

    # A guest now: shares with workspace_members aren't theirs any more.
    {:ok, _} = Permissions.update_workspace_member(ctx.user, member, %{account_type: "guest"})
    LiveQueries.sync(ctx.workspace.id, "guest", ctx.owner)
    assert_receive {:transition, %{queries: queries, syncs: ["guest"]}}, 2_000
    assert {"view", {:error, "forbidden"}} in queries
    assert {"table", {:error, "forbidden"}} in queries

    # A member again, and then the share is taken away.
    {:ok, _} =
      Permissions.update_workspace_member(ctx.user, Repo.reload!(member), %{
        account_type: "member"
      })

    LiveQueries.sync(ctx.workspace.id, "member", ctx.owner)
    assert_receive {:transition, %{syncs: ["member"]}}, 2_000
    {:ok, _} = Permissions.delete_binding(ctx.user, binding)
    LiveQueries.sync(ctx.workspace.id, "unshared", ctx.owner)
    assert_receive {:transition, %{queries: queries, syncs: ["unshared"]}}, 2_000
    assert {"view", {:error, "forbidden"}} in queries
    assert {"table", {:error, "forbidden"}} in queries
  end

  test "an app live query reading ctx.auth.groups updates on group membership and rename", ctx do
    {fn_hash, _} =
      Backend.Apps.Blobs.put_blob!(ctx.workspace.id, """
      export const myGroups = appQuery((ctx) => ctx.auth.groups.map((g) => g.name));
      """)

    app =
      Blocks.create_child!(ctx.root, ctx.user, %{
        type: :app,
        text: "Groups App",
        properties: %{"functionsHash" => fn_hash}
      })

    query = %{"function" => %{"appId" => app.id, "name" => "myGroups", "args" => %{}}}
    :ok = subscribe(ctx, "groups", query)
    assert_receive {:live_query, "groups", []}, 2_000

    {:ok, group} = Permissions.create_group(ctx.user, ctx.workspace, %{name: "Moderators"})
    {:ok, _} = Permissions.add_group_member(ctx.user, group, ctx.user.id)
    LiveQueries.sync(ctx.workspace.id, "added", ctx.owner)

    assert_receive {:transition,
                    %{queries: [{"groups", {:ok, ["Moderators"]}}], syncs: ["added"]}},
                   2_000

    {:ok, renamed} = Permissions.update_group(ctx.user, group, %{name: "Admins"})
    LiveQueries.sync(ctx.workspace.id, "renamed", ctx.owner)

    assert_receive {:transition, %{queries: [{"groups", {:ok, ["Admins"]}}], syncs: ["renamed"]}},
                   2_000

    {:ok, _} = Permissions.remove_group_member(ctx.user, renamed, ctx.user.id)
    LiveQueries.sync(ctx.workspace.id, "removed", ctx.owner)
    assert_receive {:transition, %{queries: [{"groups", {:ok, []}}], syncs: ["removed"]}}, 2_000
  end

  test "an embed-granted live query updates and is revoked when the embed is deleted", ctx do
    {:ok, _} = Permissions.update_resource(ctx.user, ctx.root, %{permissionMode: "restricted"})

    {ui_hashes, _} =
      Backend.Apps.Blobs.put_ui_entries!(ctx.workspace.id, %{"form" => "<h1>Form</h1>"})

    {fn_hash, _} =
      Backend.Apps.Blobs.put_blob!(ctx.workspace.id, """
      export const count = appQuery(async (ctx) => (await ctx.db.query("Messages").collect()).length);
      """)

    app =
      Blocks.create_child!(ctx.root, ctx.user, %{
        type: :app,
        text: "Private Embedded App",
        properties: %{
          "uiHashes" => ui_hashes,
          "tables" => [%{"alias" => "Messages", "tableId" => ctx.messages.id}],
          "functionsHash" => fn_hash
        }
      })

    {:ok, %{user: app_user}} = Backend.Apps.open(ctx.user, app.id)

    editor_role =
      Repo.get_by!(Backend.Permissions.Role, workspace_id: ctx.workspace.id, seed_key: "editor")

    viewer_role =
      Repo.get_by!(Backend.Permissions.Role, workspace_id: ctx.workspace.id, seed_key: "viewer")

    {:ok, _} =
      Permissions.create_binding(ctx.user, ctx.workspace, %{
        principalType: "user",
        principalId: app_user.id,
        roleId: editor_role.id,
        scopeType: "resource",
        scopeId: ctx.messages.id
      })

    {:ok, {viewer, _}} =
      Accounts.register_workspace_user(ctx.workspace, %{
        name: "Embed Viewer",
        email: "embed-viewer-#{System.unique_integer([:positive])}@example.local",
        password: "very-secure-password",
        account_type: "guest"
      })

    host_page = Blocks.create_root_page!(ctx.workspace, ctx.user, "Embed Host")
    {:ok, _} = Permissions.update_resource(ctx.user, host_page, %{permissionMode: "restricted"})

    {:ok, _} =
      Permissions.create_binding(ctx.user, ctx.workspace, %{
        principalType: "user",
        principalId: viewer.id,
        roleId: viewer_role.id,
        scopeType: "resource",
        scopeId: host_page.id,
        appliesToChildren: true
      })

    embed =
      Blocks.create_child!(host_page, ctx.user, %{
        type: :app_embed,
        properties: %{"appId" => app.id, "entry" => "form", "props" => %{}}
      })

    # Viewer has no direct access to the app page, only to the host page containing `embed`.
    assert :forbidden = Backend.Apps.open(viewer, app.id)

    LiveQueries.subscribe(
      ctx.workspace.id,
      viewer,
      "embed-count",
      %{"function" => %{"appId" => app.id, "embedBlockId" => embed.id, "name" => "count"}},
      ctx.owner
    )

    assert_receive {:transition, %{queries: [{"embed-count", {:ok, 0}}]}}, 2_000

    # A new row pushes a live update through the embed subscription.
    message!(ctx, ctx.general, "Hello")
    LiveQueries.sync(ctx.workspace.id, "added", ctx.owner)
    assert_receive {:transition, %{queries: [{"embed-count", {:ok, 1}}], syncs: ["added"]}}, 2_000

    # Soft-deleting the embed revokes the viewer's live query immediately.
    {:ok, _} =
      Backend.PageWrites.submit(
        ctx.user,
        ctx.workspace.id,
        [
          %{
            "command" => "update",
            "pointer" => %{"table" => "block", "id" => embed.id},
            "path" => [],
            "args" => %{"alive" => false}
          }
        ],
        Ecto.UUID.generate()
      )

    LiveQueries.sync(ctx.workspace.id, "revoked", ctx.owner)
    assert_receive {:live_query_failed, "embed-count", "forbidden"}, 2_000
  end

  test "grouped table queries push live updates when rows are added or change group", ctx do
    row1 = message!(ctx, ctx.general, "hello")
    subscribe(ctx, "grouped", %{"tableId" => ctx.messages.id, "groupByFieldId" => ctx.channel.id, "perGroupLimit" => 10})

    assert_receive {:live_query, "grouped", first}, 2_000
    counts = Map.new(first.groups, &{&1.key, &1.totalCount})
    assert counts[ctx.general] == 1
    assert counts[ctx.random] == 0

    # Move row1 from General to Random and add a new General message
    set!(ctx, ctx.messages, row1, ctx.channel, ctx.random)
    message!(ctx, ctx.general, "second")
    LiveQueries.changed(ctx.workspace.id)

    updated =
      Stream.repeatedly(fn ->
        receive do
          {:live_query, "grouped", res} -> res
        after
          2_000 -> flunk("grouped query never updated")
        end
      end)
      |> Enum.find(fn res ->
        c = Map.new(res.groups, &{&1.key, &1.totalCount})
        c[ctx.general] == 1 and c[ctx.random] == 1
      end)

    assert updated != nil
  end

  defp subscribe(ctx, id, query),
    do: LiveQueries.subscribe(ctx.workspace.id, ctx.user, id, query, ctx.owner)

  # The query's next result with these bodies; earlier runs' results are passed over.
  defp await(ctx, id, expected) do
    receive do
      {:live_query, ^id, result} ->
        if Enum.map(result.rows, &value(result, &1, ctx.body)) == expected,
          do: result,
          else: await(ctx, id, expected)
    after
      2_000 -> flunk("#{id} never showed #{inspect(expected)}")
    end
  end

  defp message!(ctx, channel, body) do
    row =
      Tables.create_row!(ctx.workspace.id, ctx.user.id, Ecto.UUID.generate(), %{
        "tableId" => ctx.messages.id
      })

    set!(ctx, ctx.messages, row, ctx.channel, channel)
    set!(ctx, ctx.messages, row, ctx.body, body)
    row
  end

  defp set!(ctx, table, row, field, value) do
    Tables.set_cell!(ctx.workspace.id, ctx.user.id, %{
      "tableId" => table.id,
      "rowId" => row.id,
      "fieldId" => field.id,
      "value" => value
    })
  end

  defp value(result, row, field) do
    Enum.find_value(result.values, fn value ->
      if value.rowId == row.id and value.fieldId == field.id do
        case value.value do
          %{value: inner} -> inner
          other -> other
        end
      end
    end)
  end
end
