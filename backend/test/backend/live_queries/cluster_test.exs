defmodule Backend.LiveQueries.ClusterTest do
  # Two nodes on one database, as two servers of a deployment: the workspace's live query
  # server runs on one of them, its subscribers on either. Writes commit (each test has its own
  # workspace), so the other node sees them.
  use ExUnit.Case

  alias Backend.{Accounts, Blocks, LiveQueries, Repo, Tables}
  alias Backend.LiveQueries.{Owners, Placement, Server}

  @moduletag timeout: 120_000

  setup_all do
    unless Node.alive?() do
      {_, 0} = System.cmd("epmd", ["-daemon"])

      {:ok, _} =
        :net_kernel.start(:"primary#{System.unique_integer([:positive])}@127.0.0.1", %{
          name_domain: :longnames
        })
    end

    {:ok, peer, peer_node} =
      :peer.start_link(%{
        name: :"peer#{System.unique_integer([:positive])}",
        host: ~c"127.0.0.1",
        longnames: true,
        args: [~c"-setcookie", Atom.to_charlist(Node.get_cookie())]
      })

    :ok = :erpc.call(peer_node, :code, :add_paths, [:code.get_path()])

    # The same configuration, but with connections of its own instead of the test sandbox's.
    envs =
      for {app, _description, _version} <- Application.loaded_applications(),
          do: {app, Application.get_all_env(app)}

    repo = Application.get_env(:backend, Repo)
    repo = repo |> Keyword.put(:pool, DBConnection.ConnectionPool) |> Keyword.put(:pool_size, 5)

    envs =
      List.keystore(
        envs,
        :backend,
        0,
        {:backend, Keyword.put(Application.get_all_env(:backend), Repo, repo)}
      )

    :ok = :erpc.call(peer_node, Application, :put_all_env, [envs, [persistent: true]])
    {:ok, _} = :erpc.call(peer_node, Application, :ensure_all_started, [:backend])

    on_exit(fn -> :peer.stop(peer) end)
    %{peer: peer, peer_node: peer_node}
  end

  setup ctx do
    Ecto.Adapters.SQL.Sandbox.mode(Repo, :auto)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.mode(Repo, :manual) end)

    # Leases run out fast, so a node that's gone is taken over within the test.
    for node <- [node(), ctx.peer_node] do
      env(node, :live_query_lease_ms, 1_500)
      env(node, :live_query_renew_ms, 200)
      :erpc.call(node, Kernel, :send, [Owners, :renew])
    end

    on_exit(fn ->
      for node <- [node(), ctx.peer_node], Node.ping(node) == :pong do
        for key <- [:live_query_lease_ms, :live_query_renew_ms, :live_query_cache],
            do: :erpc.call(node, Application, :delete_env, [:backend, key])
      end
    end)

    {:ok, {user, workspace, _identity, root}} =
      Accounts.register_workspace(%{
        name: "Cluster",
        email: "cluster-#{System.unique_integer([:positive])}@example.local",
        password: "very-secure-password",
        workspace_name: "Cluster"
      })

    on_exit(fn ->
      Repo.query!("DELETE FROM workspaces WHERE id = $1", [Ecto.UUID.dump!(workspace.id)])
    end)

    table = Blocks.create_child!(root, user, %{type: :table, text: "Messages"})

    Tables.ensure_required_fields!(workspace.id, user.id, table.id)

    body =
      Tables.create_field!(workspace.id, user.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "name" => "Body",
        "type" => "text",
        "rank" => "b",
        "config" => %{}
      })

    %{workspace: workspace, user: user, table: table, body: body}
  end

  test "a subscriber gets results from the server on the other node, which hears of commits",
       ctx do
    {:ok, server} = Server.start(ctx.peer_node, ctx.workspace.id, [])
    assert node(server) == ctx.peer_node

    owner = owner(ctx)
    message!(ctx, "Hello")
    subscribe(ctx, owner)
    assert_receive {:owner_is, ^server}, 5_000
    assert_receive {:result, ["Hello"]}, 5_000

    # The commit's notice reaches the server where it runs.
    message!(ctx, "Again")
    LiveQueries.changed(ctx.workspace.id)
    assert_receive {:result, ["Hello", "Again"]}, 5_000
  end

  test "a workspace moved to the other node keeps its subscribers", ctx do
    {:ok, server} = Server.start(node(), ctx.workspace.id, [])
    owner = owner(ctx)
    subscribe(ctx, owner)
    assert_receive {:owner_is, ^server}, 5_000
    assert_receive {:result, []}, 5_000

    ref = Process.monitor(server)
    send(server, {:hand_off, ctx.peer_node})
    assert_receive {:owner_is, moved}, 5_000
    assert node(moved) == ctx.peer_node and Server.whereis(ctx.workspace.id) == moved
    assert_receive {:DOWN, ^ref, :process, ^server, :normal}, 5_000

    message!(ctx, "Moved")
    LiveQueries.changed(ctx.workspace.id)
    assert_receive {:result, ["Moved"]}, 5_000
  end

  test "a node gone, its workspaces start elsewhere once its lease runs out", ctx do
    {:ok, peer, peer_node} = start_peer(ctx)
    {:ok, server} = Server.start(peer_node, ctx.workspace.id, [])
    owner = owner(ctx)
    subscribe(ctx, owner)
    assert_receive {:owner_is, ^server}, 5_000
    assert_receive {:result, []}, 5_000
    ref = Process.monitor(server)

    :peer.stop(peer)
    assert_receive {:DOWN, ^ref, :process, ^server, _}, 5_000

    # Subscribed again, as a channel does: on a node still up, once the lease is free.
    started = System.monotonic_time(:millisecond)
    subscribe(ctx, owner)
    assert_receive {:owner_is, replacement}, 10_000
    assert node(replacement) in [node(), ctx.peer_node]
    assert System.monotonic_time(:millisecond) - started < 5_000

    message!(ctx, "Back")
    LiveQueries.changed(ctx.workspace.id)
    assert_receive {:result, ["Back"]}, 5_000
  end

  test "a full node moves a workspace only to a node with room for it, and it isn't moved back",
       ctx do
    {:ok, server} = Server.start(node(), ctx.workspace.id, [])
    owner = owner(ctx)
    message!(ctx, "Some text to take memory")
    subscribe(ctx, owner)
    assert_receive {:owner_is, ^server}, 5_000
    assert_receive {:result, [_]}, 5_000
    bytes = await_bytes(server)

    # This node is past 80 % of its limit; the other would be past 60 % of its own with it.
    cache(node(), node_bytes: bytes, hand_off_after: 0)
    cache(ctx.peer_node, node_bytes: bytes)
    check(ctx.peer_node)
    check(node())
    check(node())
    Process.sleep(500)
    assert Server.whereis(ctx.workspace.id) == server

    # With room on the other node, it moves there, once.
    cache(ctx.peer_node, node_bytes: bytes * 10, hand_off_after: 0)
    check(ctx.peer_node)
    check(node())
    assert_receive {:owner_is, moved}, 5_000
    assert node(moved) == ctx.peer_node

    # There it's below its mark: neither node moves it again.
    for _ <- 1..3, node <- [ctx.peer_node, node()], do: check(node)
    Process.sleep(500)
    assert Server.whereis(ctx.workspace.id) == moved
    refute_receive {:owner_is, _}, 200
  end

  ## Helpers

  defp start_peer(ctx) do
    {:ok, peer, node} =
      :peer.start(%{
        name: :"gone#{System.unique_integer([:positive])}",
        host: ~c"127.0.0.1",
        longnames: true,
        args: [~c"-setcookie", Atom.to_charlist(Node.get_cookie())]
      })

    :ok = :erpc.call(node, :code, :add_paths, [:code.get_path()])
    envs = :erpc.call(ctx.peer_node, Application, :loaded_applications, [])

    envs =
      for {app, _, _} <- envs,
          do: {app, :erpc.call(ctx.peer_node, Application, :get_all_env, [app])}

    :ok = :erpc.call(node, Application, :put_all_env, [envs, [persistent: true]])
    {:ok, _} = :erpc.call(node, Application, :ensure_all_started, [:backend])
    :erpc.call(node, Kernel, :send, [Owners, :renew])
    {:ok, peer, node}
  end

  defp env(node, key, value), do: :erpc.call(node, Application, :put_env, [:backend, key, value])

  defp cache(node, settings), do: env(node, :live_query_cache, settings)

  # A placement check now, and its published numbers seen on the other node.
  defp check(node) do
    :erpc.call(node, Kernel, :send, [Placement, :check])
    Process.sleep(100)
  end

  defp await_bytes(server, tries \\ 50) do
    case :sys.get_state(server).bytes do
      0 when tries > 0 ->
        Process.sleep(50)
        await_bytes(server, tries - 1)

      bytes ->
        bytes
    end
  end

  defp subscribe(ctx, owner) do
    :ok =
      LiveQueries.subscribe(
        ctx.workspace.id,
        ctx.user,
        "all",
        %{"tableId" => ctx.table.id},
        owner
      )
  end

  defp message!(ctx, body) do
    row =
      Tables.create_row!(ctx.workspace.id, ctx.user.id, Ecto.UUID.generate(), %{
        "tableId" => ctx.table.id
      })

    Tables.set_cell!(ctx.workspace.id, ctx.user.id, %{
      "tableId" => ctx.table.id,
      "rowId" => row.id,
      "fieldId" => ctx.body.id,
      "value" => body
    })
  end

  # Owns the test's query: its bodies come as `{:result, bodies}`, which server has it as
  # `{:owner_is, server}`.
  defp owner(ctx) do
    test = self()
    field = ctx.body.id

    spawn_link(fn ->
      loop = fn loop ->
        receive do
          {:live_queries_owner, _workspace, server} ->
            send(test, {:owner_is, server})

          {:live_transition, %{queries: queries}} ->
            for {"all", {:ok, result}} <- queries,
                do: send(test, {:result, Enum.map(result.rows, &body(result, &1, field))})
        end

        loop.(loop)
      end

      loop.(loop)
    end)
  end

  defp body(result, row, field) do
    Enum.find_value(result.values, fn value ->
      if value.rowId == row.id and value.fieldId == field do
        case value.value do
          %{value: inner} -> inner
          other -> other
        end
      end
    end)
  end
end
