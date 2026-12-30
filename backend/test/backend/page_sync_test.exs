defmodule Backend.PageSyncTest do
  # Page versions are stamped when a transaction commits, so these tests commit for real (no
  # sandbox transaction) and delete their workspace afterwards.
  use ExUnit.Case, async: false

  import Ecto.Query
  import Phoenix.ChannelTest, except: [connect: 2]
  import Phoenix.ConnTest, only: [build_conn: 0, post: 3, json_response: 2]
  import Backend.TransactionFixtures

  alias Backend.{Accounts, Blocks, PageSync, Permissions, Repo, Tables}
  alias Backend.Blocks.Block
  alias Backend.Workspaces.Workspace
  alias Backend.WorkspaceDelivery.{DispatcherRegistry, Leases}
  alias BackendWeb.{UserSocket, WorkspaceChannel}

  @endpoint BackendWeb.Endpoint

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(Repo, :auto)
    previous = Application.get_env(:backend, :workspace_page_changes_interval_ms)
    Application.put_env(:backend, :workspace_page_changes_interval_ms, 300)
    # Tests otherwise wait for dispatchers to find events themselves.
    Application.put_env(:backend, :workspace_delivery_direct_events, true)
    suffix = System.unique_integer([:positive])

    {:ok, {owner, workspace, _identity, root}} =
      Accounts.register_workspace(%{
        name: "Page Sync Owner",
        email: "page-sync-owner-#{suffix}@example.local",
        password: "very-secure-password",
        workspace_name: "Page Sync #{suffix}"
      })

    {:ok, {member, identity}} =
      Accounts.register_workspace_user(workspace, %{
        name: "Page Sync Member",
        email: "page-sync-member-#{suffix}@example.local",
        password: "very-secure-password",
        account_type: "member"
      })

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.mode(Repo, :auto)

      # Setup's permission change starts the workspace's dispatcher, which holds a connection.
      with {:ok, pid, _metadata} <- DispatcherRegistry.lookup(workspace.id),
           do:
             DynamicSupervisor.terminate_child(
               Backend.WorkspaceDelivery.DispatcherSupervisor,
               pid
             )

      delete_workspace!(workspace.id)
      Application.put_env(:backend, :workspace_page_changes_interval_ms, previous || 2_000)
      Application.put_env(:backend, :workspace_delivery_direct_events, false)
      Ecto.Adapters.SQL.Sandbox.mode(Repo, :manual)
    end)

    page = Blocks.create_child!(root, owner, %{type: :page, text: "Shared"})
    secret = Blocks.create_child!(root, owner, %{type: :page, text: "Secret"})
    {:ok, _} = Permissions.update_resource(owner, secret, %{permissionMode: "restricted"})

    %{workspace: workspace, owner: owner, member: member, identity: identity, root: root}
    |> Map.merge(%{page: page, secret: secret})
  end

  test "sends the rows of changed pages the user can see, with their versions", context do
    join!(context)

    create_block!(context.workspace, context.owner, context.page.id, "Hello")
    create_block!(context.workspace, context.owner, context.secret.id, "Hidden")

    pages = receive_pages()
    assert [%{id: id, text: "Shared", version: version}] = pages.pages
    assert id == context.page.id
    assert version > 0
    refute context.secret.id in Enum.map(pages.pages, & &1.id)
  end

  test "changes in a row come at most once per interval", context do
    join!(context)
    started = System.monotonic_time(:millisecond)

    create_block!(context.workspace, context.owner, context.page.id, "One")
    assert %{pages: [%{version: first}]} = receive_pages()

    interval = 1_000
    Application.put_env(:backend, :workspace_page_changes_interval_ms, interval)
    create_block!(context.workspace, context.owner, context.page.id, "Two")
    create_block!(context.workspace, context.owner, context.page.id, "Three")

    # How many come depends on how long the writes take, but each waits out an interval.
    pushes = pushes_until(first + 2)
    assert pushes * interval <= System.monotonic_time(:millisecond) - started
  end

  test "table rows come only when the client keeps them", context do
    table = Blocks.create_child!(context.page, context.owner, %{type: :table, text: "Table"})
    every_row_view!(context, table)

    row =
      Tables.create_row!(context.workspace.id, context.owner.id, Ecto.UUID.generate(), %{
        "tableId" => table.id
      })

    channel = join!(context)

    set_text(row.id, "Row one")
    look_now(context)
    refute_push "event", %{type: "pages.changed"}, 400

    assert_reply push(channel, "pages:keep", %{"pageIds" => [row.id]}), :ok
    set_text(row.id, "Row two")
    look_now(context)
    assert %{pages: [%{text: "Row two"}]} = receive_page(row.id)
  end

  test "a kept table is said to have changed when a row's page does", context do
    [kept, other] =
      for name <- ["Kept", "Other"] do
        table = Blocks.create_child!(context.page, context.owner, %{type: :table, text: name})
        every_row_view!(context, table)
        table
      end

    [row, other_row] =
      for table <- [kept, other] do
        Tables.create_row!(context.workspace.id, context.owner.id, Ecto.UUID.generate(), %{
          "tableId" => table.id
        })
      end

    channel = join!(context)
    assert_reply push(channel, "pages:keep", %{"pageIds" => [kept.id]}), :ok

    set_text(other_row.id, "Row of the other")
    look_now(context)
    refute_push "event", %{type: "tables.changed"}, 400

    set_text(row.id, "Row of the kept")
    look_now(context)
    assert_push "event", %{type: "tables.changed", data: %{tableIds: [table_id]}}, 3_000
    assert table_id == kept.id
  end

  test "pages written without an event come too, deleted ones as removed", context do
    join!(context)

    # No event: the dispatcher finds it the next time it looks (every lease renewal).
    other = Blocks.create_child!(context.root, context.owner, %{type: :page, text: "Quiet"})
    look_now(context)
    receive_page(other.id)

    Repo.delete!(Repo.get!(Block, other.id))
    look_now(context)
    receive_page(other.id, :removed)
  end

  test "a page lost comes as removed, edits to pages the user can't see don't come", context do
    join!(context)

    create_block!(context.workspace, context.owner, context.secret.id, "Hidden edit")
    refute_push "event", %{type: "pages.changed"}, 400

    {:ok, _} =
      Permissions.update_resource(context.owner, context.page, %{permissionMode: "restricted"})

    receive_page(context.page.id, :removed)
  end

  test "a page given while online comes with the user's capabilities, before its event does",
       context do
    # The dispatcher finds the change on a lease renewal, before the authorization event.
    Application.put_env(:backend, :workspace_delivery_direct_events, false)
    join!(context)

    # Checked for the member and kept: they can't see it.
    create_block!(context.workspace, context.owner, context.secret.id, "Hidden edit")
    look_now(context)
    refute_push "event", %{type: "pages.changed"}, 400

    viewer =
      Repo.get_by!(Permissions.Role, workspace_id: context.workspace.id, seed_key: "viewer")

    {:ok, _} =
      Permissions.create_binding(context.owner, context.workspace, %{
        principalType: "user",
        principalId: context.member.id,
        roleId: viewer.id,
        scopeType: "resource",
        scopeId: context.secret.id
      })

    {:ok, pid, _metadata} = DispatcherRegistry.lookup(context.workspace.id)
    send(pid, :renew)

    %{pages: pages} = receive_page(context.secret.id)
    page = Enum.find(pages, &(&1.id == context.secret.id))
    secret = Repo.get!(Block, context.secret.id)

    assert page.access ==
             Backend.Authz.encode_mask(
               Backend.Authz.with_fresh_cache(fn ->
                 Backend.Authz.effective_capability_mask(context.member, secret)
               end)
             )
  end

  test "sessions read nothing for page changes, the dispatcher reads them for all", context do
    join!(context)

    for n <- 1..2 do
      {:ok, {user, identity}} =
        Accounts.register_workspace_user(context.workspace, %{
          name: "Online #{n}",
          email: "page-sync-online-#{n}-#{System.unique_integer([:positive])}@example.local",
          password: "very-secure-password",
          account_type: "member"
        })

      join!(%{context | member: user, identity: identity})
    end

    assert session_queries(context, 3) == 0
  end

  test "a dispatcher taking over after changes the one before didn't send has the client catch up",
       context do
    join!(context)
    {:ok, pid, _metadata} = DispatcherRegistry.lookup(context.workspace.id)

    # A change it never sends: it hangs, then goes, its lease run out.
    :sys.suspend(pid)
    create_block!(context.workspace, context.owner, context.page.id, "Unsent")

    # Not renewed anymore, so the lease stays run out.
    Leases.drop(pid)
    :sys.get_state(Leases)

    Repo.query!(
      "UPDATE workspace_delivery_states SET lease_expires_at = now() WHERE workspace_id = $1",
      [Ecto.UUID.dump!(context.workspace.id)]
    )

    Process.exit(pid, :kill)
    assert_push "event", %{type: "pages.stale"}, 2_000
    refute_push "event", %{type: "pages.stale"}, 300
  end

  test "changes that each take one of a user's last two grants note the loss",
       context do
    viewer =
      Repo.get_by!(Permissions.Role, workspace_id: context.workspace.id, seed_key: "viewer")

    {:ok, group} = Permissions.create_group(context.owner, context.workspace, %{name: "Two"})
    {:ok, _} = Permissions.add_group_member(context.owner, group, context.member.id)

    [first, second] =
      for {type, id} <- [{"user", context.member.id}, {"group", group.id}] do
        {:ok, binding} =
          Permissions.create_binding(context.owner, context.workspace, %{
            principalType: type,
            principalId: id,
            roleId: viewer.id,
            scopeType: "resource",
            scopeId: context.secret.id
          })

        binding
      end

    test = self()

    # Each waits after checking who lost what, before committing.
    remove = fn binding ->
      Repo.transaction(fn ->
        PageSync.changing_access(
          context.workspace.id,
          [{:resource, context.secret.id}],
          fn -> Repo.delete!(binding) end,
          [context.member.id]
        )

        send(test, {:checked, self()})
        receive do: (:go -> :ok)
      end)
    end

    tasks = [Task.async(fn -> remove.(first) end), Task.async(fn -> remove.(second) end)]
    assert_receive {:checked, pid}
    # The other checks only once the first committed.
    refute_receive {:checked, _pid}, 300
    send(pid, :go)
    assert_receive {:checked, pid}, 2_000
    send(pid, :go)
    Enum.each(tasks, &Task.await/1)

    assert Repo.exists?(
             from l in "page_access_losses",
               where:
                 l.page_id == type(^context.secret.id, Ecto.UUID) and
                   l.user_id == type(^context.member.id, Ecto.UUID)
           )
  end

  test "users are answered by as many workers as they need, one for few", context do
    Application.put_env(:backend, :workspace_page_users_per_worker, 2)
    on_exit(fn -> Application.delete_env(:backend, :workspace_page_users_per_worker) end)
    join!(context)

    others =
      for n <- 1..2 do
        {:ok, {user, identity}} =
          Accounts.register_workspace_user(context.workspace, %{
            name: "Worker #{n}",
            email: "page-sync-worker-#{n}-#{System.unique_integer([:positive])}@example.local",
            password: "very-secure-password",
            account_type: "member"
          })

        %{context | member: user, identity: identity}
      end

    join!(hd(others))
    {:ok, pid, _metadata} = DispatcherRegistry.lookup(context.workspace.id)
    assert map_size(:sys.get_state(pid).workers) == 1

    join!(List.last(others))
    assert map_size(:sys.get_state(pid).workers) == 2

    create_block!(context.workspace, context.owner, context.page.id, "Edit")
    for _ <- 1..3, do: receive_page(context.page.id)
  end

  test "when users leave, the users of a worker they no longer need move to the others",
       context do
    # Their channels, linked to the test, go with their sessions.
    Process.flag(:trap_exit, true)
    Application.put_env(:backend, :workspace_page_users_per_worker, 2)
    on_exit(fn -> Application.delete_env(:backend, :workspace_page_users_per_worker) end)

    others =
      for n <- 1..2 do
        {:ok, {user, identity}} =
          Accounts.register_workspace_user(context.workspace, %{
            name: "Leaving #{n}",
            email: "page-sync-leaving-#{n}-#{System.unique_integer([:positive])}@example.local",
            password: "very-secure-password",
            account_type: "member"
          })

        %{context | member: user, identity: identity}
      end

    for user <- [context | others], do: join!(user)
    {:ok, pid, _metadata} = DispatcherRegistry.lookup(context.workspace.id)
    state = :sys.get_state(pid)
    assert state.workers |> Map.values() |> Enum.sort() == [1, 2]

    # A user of the full worker leaves: two users, one worker.
    {full, 2} = Enum.max_by(state.workers, &elem(&1, 1))
    leaving = Enum.find_value(state.user_workers, fn {user_id, pid} -> pid == full && user_id end)

    for {session_pid, %{user_id: ^leaving}} <- state.sessions do
      ref = Process.monitor(session_pid)
      DynamicSupervisor.terminate_child(Backend.WorkspaceDelivery.SessionSupervisor, session_pid)
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}
    end

    state = :sys.get_state(pid)
    assert [{worker, 2}] = Map.to_list(state.workers)
    staying = Enum.map([context | others], & &1.member.id) -- [leaving]
    assert :sys.get_state(worker).sessions |> Map.keys() |> Enum.sort() == Enum.sort(staying)

    create_block!(context.workspace, context.owner, context.page.id, "Edit")
    for _ <- 1..2, do: receive_page(context.page.id)
  end

  test "creating a Space notes the grant its creator gets", context do
    {count, _changes} = PageSync.access_changes_since(context.workspace.id, nil)
    {:ok, space} = Permissions.create_space(context.owner, context.workspace, %{name: "New"})

    binding =
      Repo.get_by!(Backend.Permissions.RoleBinding,
        workspace_id: context.workspace.id,
        scope_type: "space",
        scope_id: space.id
      )

    assert {_count, %{bindings: [id]}} =
             PageSync.access_changes_since(context.workspace.id, count)

    assert id == binding.id
  end

  describe "catching up" do
    test "without a cursor sends the structure the user can see, and starts over", context do
      table = Blocks.create_child!(context.page, context.owner, %{type: :table, text: "Table"})
      every_row_view!(context, table)

      row =
        Tables.create_row!(context.workspace.id, context.owner.id, Ecto.UUID.generate(), %{
          "tableId" => table.id
        })

      {pages, resets, _cursor} = catch_up_all(context.member, nil, limit: 2)
      ids = Enum.map(pages, & &1.id)

      assert context.root.id in ids and context.page.id in ids and table.id in ids
      # With the user's capabilities on each.
      assert %{access: "0x" <> _} = Enum.find(pages, &(&1.id == context.page.id))
      refute context.secret.id in ids
      # Tables are listed in structure; their rows are not.
      refute row.id in ids
      assert Enum.uniq(resets) == [true]
      assert length(ids) == length(Enum.uniq(ids))

      {pages, _resets, _cursor} = catch_up_all(context.member, nil, kept: [row.id])
      assert row.id in Enum.map(pages, & &1.id)
    end

    test "from a cursor sends the pages changed since, once", context do
      {_pages, _resets, cursor} = catch_up_all(context.member, nil)

      create_block!(context.workspace, context.owner, context.page.id, "New")
      create_block!(context.workspace, context.owner, context.page.id, "Newer")

      {pages, resets, cursor} = catch_up_all(context.member, cursor)
      assert [%{id: id, version: version}] = pages
      assert id == context.page.id
      assert version > String.to_integer(cursor) - 1
      assert resets == [false]

      assert {[], [false], ^cursor} = catch_up_all(context.member, cursor)
    end

    test "restricting a page sends it and the pages below it, without starting over", context do
      child = Blocks.create_child!(context.page, context.owner, %{type: :page, text: "Child"})
      {_pages, _resets, member_cursor} = catch_up_all(context.member, nil)
      {_pages, _resets, owner_cursor} = catch_up_all(context.owner, nil)

      {:ok, _} =
        Permissions.update_resource(context.owner, context.page, %{permissionMode: "restricted"})

      assert {:ok, %{reset: false, pages: [], removed: removed}} =
               PageSync.catch_up(context.member, member_cursor)

      assert Enum.sort(removed) == Enum.sort([context.page.id, child.id])

      assert {:ok, %{reset: false, pages: pages}} = PageSync.catch_up(context.owner, owner_cursor)
      assert Enum.sort(Enum.map(pages, & &1.id)) == Enum.sort([context.page.id, child.id])
    end

    test "sharing a page, directly or through a group, sends it", context do
      {_pages, _resets, cursor} = catch_up_all(context.member, nil)

      viewer =
        Repo.get_by!(Backend.Permissions.Role,
          workspace_id: context.workspace.id,
          seed_key: "viewer"
        )

      {:ok, group} =
        Permissions.create_group(context.owner, context.workspace, %{name: "Readers"})

      {:ok, _} =
        Permissions.create_binding(context.owner, context.workspace, %{
          principalType: "group",
          principalId: group.id,
          roleId: viewer.id,
          scopeType: "resource",
          scopeId: context.secret.id,
          appliesToChildren: true
        })

      assert {:ok, %{pages: [], cursor: cursor}} = PageSync.catch_up(context.member, cursor)

      {:ok, _} = Permissions.add_group_member(context.owner, group, context.member.id)

      assert {:ok, %{reset: false, pages: [%{id: id}]}} =
               PageSync.catch_up(context.member, cursor)

      assert id == context.secret.id
    end

    test "views come with the structure, and sharing one sends it with the user's capabilities",
         context do
      table =
        Blocks.create_child!(Repo.get!(Block, context.secret.id), context.owner, %{
          type: :table,
          text: "Table"
        })

      view =
        Blocks.create_child!(Repo.get!(Block, table.id), context.owner, %{
          type: :table_view,
          text: "Mine",
          properties: %{"viewType" => "grid", "tableBlockId" => table.id}
        })

      {owner_pages, _resets, _cursor} = catch_up_all(context.owner, nil)
      assert %{access: owner_access} = Enum.find(owner_pages, &(&1.id == view.id))

      assert owner_access ==
               Backend.Authz.encode_mask(
                 Backend.Authz.effective_capability_mask(context.owner, view)
               )

      {pages, _resets, cursor} = catch_up_all(context.member, nil)
      refute Enum.any?(pages, &(&1.id == view.id))

      editor =
        Repo.get_by!(Backend.Permissions.Role,
          workspace_id: context.workspace.id,
          seed_key: "editor"
        )

      {:ok, binding} =
        Permissions.create_binding(context.owner, context.workspace, %{
          principalType: "user",
          principalId: context.member.id,
          roleId: editor.id,
          scopeType: "resource",
          scopeId: table.id,
          appliesToChildren: true
        })

      assert {:ok, %{reset: false, pages: synced_pages, cursor: cursor}} =
               PageSync.catch_up(context.member, cursor)

      assert %{id: id, access: access} = Enum.find(synced_pages, &(&1.id == view.id))
      assert id == view.id

      assert access ==
               Backend.Authz.encode_mask(
                 Backend.Authz.effective_capability_mask(
                   context.member,
                   Repo.get!(Block, view.id)
                 )
               )

      {:ok, _} = Permissions.delete_binding(context.owner, binding)
      assert {:ok, %{removed: removed}} = PageSync.catch_up(context.member, cursor)
      assert view.id in removed
    end

    test "losing a page through a group or a binding sends it as removed", context do
      viewer =
        Repo.get_by!(Backend.Permissions.Role,
          workspace_id: context.workspace.id,
          seed_key: "viewer"
        )

      {:ok, group} =
        Permissions.create_group(context.owner, context.workspace, %{name: "Readers"})

      {:ok, _} = Permissions.add_group_member(context.owner, group, context.member.id)

      share = fn principal_type, principal_id ->
        Permissions.create_binding(context.owner, context.workspace, %{
          principalType: principal_type,
          principalId: principal_id,
          roleId: viewer.id,
          scopeType: "resource",
          scopeId: context.secret.id
        })
      end

      {:ok, _} = share.("group", group.id)
      {_pages, _resets, cursor} = catch_up_all(context.member, nil)
      {:ok, _} = Permissions.remove_group_member(context.owner, group, context.member.id)

      assert {:ok, %{removed: [id], cursor: cursor}} = PageSync.catch_up(context.member, cursor)
      assert id == context.secret.id

      {:ok, binding} = share.("user", context.member.id)
      {:ok, %{pages: [_page], cursor: cursor}} = PageSync.catch_up(context.member, cursor)
      {:ok, _} = Permissions.delete_binding(context.owner, binding)

      assert {:ok, %{removed: [id]}} = PageSync.catch_up(context.member, cursor)
      assert id == context.secret.id
    end

    test "moving a page under a restricted one sends the pages below it", context do
      child = Blocks.create_child!(context.page, context.owner, %{type: :page, text: "Child"})
      {_pages, _resets, cursor} = catch_up_all(context.member, nil)

      submit!(context.workspace, context.owner, [
        %{
          "command" => "setParent",
          "pointer" => pointer(context.page.id),
          "args" => %{"parentId" => context.secret.id}
        }
      ])

      assert {:ok, %{reset: false, removed: removed}} = PageSync.catch_up(context.member, cursor)
      assert Enum.sort(removed) == Enum.sort([context.page.id, child.id])
    end

    test "pages the user never saw don't come, not even as removed", context do
      hidden = Blocks.create_child!(context.secret, context.owner, %{type: :page, text: "Hidden"})
      {_pages, _resets, cursor} = catch_up_all(context.member, nil)

      create_block!(context.workspace, context.owner, context.secret.id, "Edit")
      Blocks.create_child!(hidden, context.owner, %{type: :page, text: "Deeper"})

      {:ok, _} =
        Permissions.update_resource(context.owner, hidden, %{permissionMode: "restricted"})

      assert {:ok, %{pages: [], removed: []}} = PageSync.catch_up(context.member, cursor)
    end

    test "a page lost and given back comes as it is", context do
      {_pages, _resets, cursor} = catch_up_all(context.member, nil)

      {:ok, _} =
        Permissions.update_resource(context.owner, context.page, %{permissionMode: "restricted"})

      {:ok, _} =
        Permissions.update_resource(context.owner, context.page, %{permissionMode: "inherit"})

      assert {:ok, %{pages: [%{id: id}], removed: []}} = PageSync.catch_up(context.member, cursor)
      assert id == context.page.id
    end

    test "losses past the retention are pruned, cursors from before load everything", context do
      {_pages, _resets, old_cursor} = catch_up_all(context.member, nil)

      {:ok, _} =
        Permissions.update_resource(context.owner, context.page, %{permissionMode: "restricted"})

      {_pages, _resets, recent_cursor} = catch_up_all(context.member, old_cursor)

      Repo.update_all(
        from(l in "page_access_losses",
          where: l.workspace_id == type(^context.workspace.id, Ecto.UUID)
        ),
        set: [inserted_at: DateTime.add(DateTime.utc_now(), -31, :day)]
      )

      # The next access change prunes.
      {:ok, _} =
        Permissions.update_resource(context.owner, context.secret, %{permissionMode: "inherit"})

      refute Repo.exists?(
               from l in "page_access_losses",
                 where: l.workspace_id == type(^context.workspace.id, Ecto.UUID)
             )

      assert {:ok, %{reset: true}} = PageSync.catch_up(context.member, old_cursor)
      assert {:ok, %{reset: false}} = PageSync.catch_up(context.member, recent_cursor)
    end

    test "a member's account type changing starts over for them alone", context do
      {_pages, _resets, member_cursor} = catch_up_all(context.member, nil)
      {_pages, _resets, owner_cursor} = catch_up_all(context.owner, nil)

      {:ok, _} = Permissions.update_workspace_member(context.owner, context.member, "guest")

      assert {:ok, %{reset: true}} = PageSync.catch_up(context.member, member_cursor)
      assert {:ok, %{reset: false}} = PageSync.catch_up(context.owner, owner_cursor)
    end

    test "refuses cursors it didn't make", context do
      for cursor <- ["x", "-1", "1:x", "all:1", "all:x:#{Ecto.UUID.generate()}", "1:2:3"] do
        assert {:error, :invalid_cursor} = PageSync.catch_up(context.member, cursor)
      end
    end

    test "works over HTTP", context do
      token = Accounts.generate_workspace_session(context.member, context.identity.id)

      body =
        build_conn()
        |> Plug.Conn.put_req_header("authorization", "Bearer " <> token)
        |> post("/api/pages/catch-up", %{})
        |> json_response(200)

      assert body["reset"]
      assert context.page.id in Enum.map(body["pages"], & &1["id"])
    end
  end

  describe "loading a page" do
    test "sends its blocks down to, not into, child pages, with its version", context do
      text = create_block!(context.workspace, context.owner, context.page.id, "Mine")
      child = Blocks.create_child!(context.page, context.owner, %{type: :page, text: "Child"})
      inside = create_block!(context.workspace, context.owner, child.id, "Child's")

      assert {:ok, loaded} = PageSync.load(context.member, context.page.id)
      ids = Enum.map(loaded.blocks, & &1.id)

      assert context.page.id in ids and text in ids and child.id in ids
      refute inside in ids
      assert loaded.version == version(context.page.id)
      assert Enum.find(loaded.blocks, &(&1.id == text)).textState
    end

    test "a table's content has its views, not the table's rows", context do
      table =
        Blocks.create_child!(context.page, context.owner, %{
          type: :table,
          text: "Table"
        })

      view = every_row_view!(context, table)

      row =
        Tables.create_row!(context.workspace.id, context.owner.id, Ecto.UUID.generate(), %{
          "tableId" => table.id
        })

      assert {:ok, loaded} = PageSync.load(context.member, table.id)
      ids = Enum.map(loaded.blocks, & &1.id)
      assert table.id in ids
      assert view.id in ids
      refute row.id in ids
    end

    test "since a version sends only the blocks changed after it, deleted ones as removed",
         context do
      same = create_block!(context.workspace, context.owner, context.page.id, "Same")
      changed = create_block!(context.workspace, context.owner, context.page.id, "Changed")
      gone = create_block!(context.workspace, context.owner, context.page.id, "Gone")
      assert {:ok, %{version: since}} = PageSync.load(context.member, context.page.id)

      set_text(changed, "Changed again")
      added = create_block!(context.workspace, context.owner, context.page.id, "Added")
      Repo.delete_all(from b in Block, where: b.id == ^gone)

      assert {:ok, loaded} = PageSync.load(context.member, context.page.id, since)
      ids = Enum.map(loaded.blocks, & &1.id)

      assert changed in ids and added in ids and context.page.id in ids
      refute same in ids
      assert loaded.removed == [gone]
      assert loaded.version == version(context.page.id)

      assert {:ok, %{blocks: [], removed: []}} =
               PageSync.load(context.member, context.page.id, loaded.version)
    end

    test "a block moved in brings the blocks below it", context do
      other = Blocks.create_child!(context.root, context.owner, %{type: :page, text: "Other"})
      moved = create_block!(context.workspace, context.owner, other.id, "Moved")
      below = create_block!(context.workspace, context.owner, moved, "Below")
      assert {:ok, %{version: since}} = PageSync.load(context.member, context.page.id)

      Repo.transaction(fn ->
        Repo.update_all(from(b in Block, where: b.id == ^moved),
          set: [parent_id: context.page.id]
        )

        Repo.update_all(from(b in Block, where: b.id == ^context.page.id),
          push: [children: moved]
        )
      end)

      assert {:ok, loaded} = PageSync.load(context.member, context.page.id, since)
      ids = Enum.map(loaded.blocks, & &1.id)
      assert moved in ids and below in ids
    end

    test "refuses pages the user can't see", context do
      assert {:error, :not_found} = PageSync.load(context.member, context.secret.id)
      assert {:error, :not_found} = PageSync.load(context.member, Ecto.UUID.generate())
    end
  end

  describe "live stale notification on resets" do
    test "connected session receives pages.stale on large-change fallback, SCIM removal, OIDC login, and OIDC mapping deletion",
         context do
      _channel = join!(context)

      viewer =
        Repo.get_by!(Backend.Permissions.Role,
          workspace_id: context.workspace.id,
          seed_key: "viewer"
        )

      # 1. Large-change fallback pushes pages.stale live
      prev = Application.get_env(:backend, :page_access_loss_max_pairs)
      Application.put_env(:backend, :page_access_loss_max_pairs, 0)

      try do
        {:ok, binding} =
          Permissions.create_binding(context.owner, context.workspace, %{
            principalType: "user",
            principalId: context.member.id,
            roleId: viewer.id,
            scopeType: "resource",
            scopeId: context.secret.id
          })

        drain_pages()
        {:ok, _} = Permissions.delete_binding(context.owner, binding)
        assert_push "event", %{type: "pages.stale"}, 2_000
      after
        if is_nil(prev),
          do: Application.delete_env(:backend, :page_access_loss_max_pairs),
          else: Application.put_env(:backend, :page_access_loss_max_pairs, prev)
      end

      # 2. SCIM group removal pushes pages.stale live
      {:ok, scim_group} =
        Backend.Accounts.SCIM.create_group(context.workspace, %{
          "displayName" => "Live SCIM",
          "members" => [%{"value" => context.member.id}]
        })

      assert_push "event", %{type: "pages.stale"}, 2_000

      {:ok, _} =
        Backend.Accounts.SCIM.replace_group(context.workspace, scim_group.id, %{
          "displayName" => "Live SCIM",
          "members" => []
        })

      assert_push "event", %{type: "pages.stale"}, 2_000

      # 3. OIDC login group reconciliation and OIDC group mapping deletion push pages.stale live
      {:ok, conn_rec} =
        Backend.Accounts.OIDC.create(context.workspace, %{
          name: "Okta",
          issuer: "https://okta.example.com",
          clientId: "cid",
          clientSecret: "csecret"
        })

      {:ok, oidc_group} =
        Permissions.create_group(context.owner, context.workspace, %{name: "OIDC Team"})

      {:ok, mapping} =
        Backend.Accounts.OIDC.create_group_mapping(conn_rec, %{
          external_group: "eng",
          group_id: oidc_group.id
        })

      assert {:ok, _code, _slug} =
               Backend.Accounts.FederatedLogin.finish(conn_rec, "sub-123", %{
                 email: context.member.email,
                 name: context.member.name,
                 groups: ["eng"]
               })

      assert_push "event", %{type: "pages.stale"}, 2_000

      assert :ok = Backend.Accounts.OIDC.delete_group_mapping(conn_rec, mapping.id)
      assert_push "event", %{type: "pages.stale"}, 2_000
    end

    test "list move commands record access losses when moving a page under a restricted parent",
         context do
      restricted =
        Blocks.create_child!(context.page, context.owner, %{type: :page, text: "Restricted"})

      {:ok, restricted} =
        Permissions.update_resource(context.owner, restricted, %{permissionMode: "restricted"})

      p1 = Blocks.create_child!(context.page, context.owner, %{type: :page, text: "Move 1"})
      p2 = Blocks.create_child!(context.page, context.owner, %{type: :page, text: "Move 2"})
      p3 = Blocks.create_child!(context.page, context.owner, %{type: :page, text: "Move 3"})

      {_pages, _resets, cursor} = catch_up_all(context.member, nil)

      for op <- [
            %{
              "command" => "listAfter",
              "pointer" => %{"table" => "block", "id" => restricted.id},
              "args" => %{"id" => p1.id}
            },
            %{
              "command" => "listBefore",
              "pointer" => %{"table" => "block", "id" => restricted.id},
              "args" => %{"id" => p2.id}
            },
            %{
              "command" => "insertChildrenAfter",
              "pointer" => %{"table" => "block", "id" => restricted.id},
              "args" => %{"ids" => [p3.id]}
            }
          ] do
        Backend.Operations.submit!(
          %{
            "workspaceId" => context.workspace.id,
            "requestId" => Ecto.UUID.generate(),
            "deviceId" => "dev-list-move",
            "transactions" => [
              %{
                "clientTransactionId" => Ecto.UUID.generate(),
                "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
                "operations" => [op]
              }
            ]
          },
          context.owner
        )
      end

      assert {:ok, part} = PageSync.catch_up(context.member, cursor, MapSet.new())
      assert p1.id in part.removed
      assert p2.id in part.removed
      assert p3.id in part.removed
    end
  end

  # Every part of a catch-up: the pages, each part's reset flag, and the last cursor.
  defp catch_up_all(user, cursor, opts \\ [], acc \\ {[], []}) do
    kept = opts |> Keyword.get(:kept, []) |> MapSet.new()
    assert {:ok, part} = PageSync.catch_up(user, cursor, kept, Keyword.take(opts, [:limit]))
    {pages, resets} = acc
    acc = {pages ++ part.pages, resets ++ [part.reset]}

    if part.hasMore do
      catch_up_all(user, part.cursor, opts, acc)
    else
      {pages, resets} = acc
      {pages, resets, part.cursor}
    end
  end

  defp version(page_id) do
    Repo.one(
      from v in "page_versions", where: v.page_id == type(^page_id, Ecto.UUID), select: v.sequence
    )
  end

  # The queries of the sessions for a change to the shared page, once `sessions` got it.
  defp session_queries(context, sessions) do
    session_pids =
      Registry.select(Backend.WorkspaceDelivery.SessionRegistry, [{{:_, :"$1", :_}, [], [:"$1"]}])

    counter = :counters.new(1, [])
    handler = "page-sync-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:backend, :repo, :query],
      fn _, _, _, _ -> if self() in session_pids, do: :counters.add(counter, 1, 1) end,
      nil
    )

    create_block!(context.workspace, context.owner, context.page.id, "Edit")
    for _ <- 1..sessions, do: receive_page(context.page.id)
    :telemetry.detach(handler)
    :counters.get(counter, 1)
  end

  defp join!(context) do
    token = Accounts.generate_workspace_session(context.member, context.identity.id)
    {:ok, socket} = Phoenix.ChannelTest.connect(UserSocket, %{"token" => token})

    {:ok, %{sessionId: session_id}, channel} =
      subscribe_and_join(socket, WorkspaceChannel, "workspace:#{context.workspace.id}", %{
        "afterWorkspaceSequence" => Backend.Events.latest_sequence(context.workspace.id)
      })

    on_exit(fn -> stop_delivery_processes(context.workspace.id, session_id) end)
    # Changes made in setup come first.
    look_now(context)
    drain_pages()
    channel
  end

  # What a lease renewal does, without waiting for it.
  defp look_now(context) do
    {:ok, pid, _metadata} = DispatcherRegistry.lookup(context.workspace.id)
    send(pid, :recover)
  end

  defp drain_pages do
    receive do
      %Phoenix.Socket.Message{event: "event", payload: %{type: "pages.changed"}} -> drain_pages()
    after
      500 -> :ok
    end
  end

  # Pushed pages until one with `id` comes (`removed` for removed ones).
  defp receive_page(id, key \\ :pages) do
    data = receive_pages()
    ids = if key == :pages, do: Enum.map(data.pages, & &1.id), else: data.removed
    if id in ids, do: data, else: receive_page(id, key)
  end

  # How many pushes it takes until the page comes with `version`.
  defp pushes_until(version, count \\ 1) do
    assert %{pages: [%{version: received}]} = receive_pages()
    assert received <= version
    if received == version, do: count, else: pushes_until(version, count + 1)
  end

  defp receive_pages do
    assert_push "event", %{type: "pages.changed", data: data}, 2_000
    # The rows come encoded, as the socket sends them.
    %{data | pages: data.pages |> Jason.encode!() |> Jason.decode!(keys: :atoms)}
  end

  defp set_text(id, text),
    do: Repo.update_all(from(b in Block, where: b.id == ^id), set: [text: text])

  # A dispatcher started again after the test (a recovery scan) can deadlock with the delete;
  # what's left would count in other tests.
  defp delete_workspace!(workspace_id, attempts \\ 3) do
    Repo.delete_all(from w in Workspace, where: w.id == ^workspace_id)
  rescue
    error in Postgrex.Error ->
      if error.postgres.code == :deadlock_detected and attempts > 1,
        do: delete_workspace!(workspace_id, attempts - 1),
        else: reraise(error, __STACKTRACE__)
  end

  defp stop_delivery_processes(workspace_id, session_id) do
    with [{pid, _value}] <- Registry.lookup(Backend.WorkspaceDelivery.SessionRegistry, session_id),
         do: DynamicSupervisor.terminate_child(Backend.WorkspaceDelivery.SessionSupervisor, pid)

    with {:ok, pid, _metadata} <- DispatcherRegistry.lookup(workspace_id),
         do:
           DynamicSupervisor.terminate_child(Backend.WorkspaceDelivery.DispatcherSupervisor, pid)
  end

  # Who can view a table reads its rows through its views (`Backend.Tables.ViewAccess`).
  defp every_row_view!(context, table) do
    Blocks.create_child!(Repo.get!(Block, table.id), context.owner, %{
      type: :table_view,
      text: "Every row",
      properties: %{"viewType" => "grid", "tableBlockId" => table.id}
    })
  end
end
