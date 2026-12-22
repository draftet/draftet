defmodule BackendWeb.WorkspaceChannelTest do
  use BackendWeb.ConnCase

  import Ecto.Query
  import Phoenix.ChannelTest, except: [connect: 2]

  alias Backend.Events
  alias Backend.Events.DeliveryState
  alias Backend.Permissions
  alias Backend.Repo
  alias Backend.WorkspaceDelivery.{Coordinator, DispatcherRegistry}
  alias BackendWeb.{UserSocket, WorkspaceChannel}

  test "joining reports the user's unread messages per channel", %{conn: conn} do
    %{token: token, user: user, workspace: workspace} = register_and_log_in_user(conn)

    %{user: author} =
      register_and_log_in_user(build_conn(), %{
        workspace: workspace,
        email: "unread-author@example.local"
      })

    {:ok, channel} = Backend.Messages.create_channel(user, workspace.id)
    {:ok, _message} = Backend.Messages.create_message(author, channel.id, %{body: "hello"})

    assert {:ok, socket} = Phoenix.ChannelTest.connect(UserSocket, %{"token" => token})

    assert {:ok, %{sessionId: session_id, unreadByConversation: unread}, _channel} =
             subscribe_and_join(socket, WorkspaceChannel, "workspace:#{workspace.id}", %{})

    on_exit(fn -> stop_delivery_processes(workspace.id, session_id) end)

    channel_id = channel.id
    assert %{^channel_id => 1} = unread
  end

  test "delivers authorization invalidations and resumes a buffered session", %{conn: conn} do
    %{token: token, user: user, workspace: workspace} = register_and_log_in_user(conn)

    assert {:ok, socket} = Phoenix.ChannelTest.connect(UserSocket, %{"token" => token})

    assert {:ok, %{sessionId: session_id, sequence: 0}, channel} =
             subscribe_and_join(
               socket,
               WorkspaceChannel,
               "workspace:#{workspace.id}",
               %{"afterWorkspaceSequence" => 0}
             )

    on_exit(fn -> stop_delivery_processes(workspace.id, session_id) end)

    assert {:ok, role} =
             Permissions.create_role(user, workspace, %{
               "name" => "Project role",
               "capabilities" => ["view"]
             })

    deliver_latest_and_drain(workspace.id, session_id)

    assert_push "event", %{
      sessionId: ^session_id,
      sequence: 1,
      workspaceSequence: 1,
      type: "authorization.invalidated",
      eventId: event_id
    }

    assert is_binary(event_id)

    assert %{last_dispatched_sequence: 1, last_sequence: 1} =
             Repo.get!(DeliveryState, workspace.id)

    Process.unlink(channel.channel_pid)
    leave(channel)

    assert {:ok, _updated_role} =
             Permissions.update_role(user, role, %{"name" => "Renamed project role"})

    deliver_latest_and_drain(workspace.id, session_id)

    assert {:ok, resumed_socket} =
             Phoenix.ChannelTest.connect(UserSocket, %{"token" => token})

    assert {:ok, %{sessionId: ^session_id, sequence: 1, resyncRequired: false}, _channel} =
             subscribe_and_join(
               resumed_socket,
               WorkspaceChannel,
               "workspace:#{workspace.id}",
               %{"sessionId" => session_id, "sequence" => 1}
             )

    assert_push "event", %{
      sessionId: ^session_id,
      sequence: 2,
      workspaceSequence: 2,
      type: "authorization.invalidated"
    }
  end

  test "a session keeps for a resume no more than its bytes allow", %{conn: conn} do
    Application.put_env(:backend, :workspace_session_buffer_bytes, 300)
    on_exit(fn -> Application.delete_env(:backend, :workspace_session_buffer_bytes) end)
    %{token: token, user: user, workspace: workspace} = register_and_log_in_user(conn)
    assert {:ok, socket} = Phoenix.ChannelTest.connect(UserSocket, %{"token" => token})

    assert {:ok, %{sessionId: session_id}, channel} =
             subscribe_and_join(socket, WorkspaceChannel, "workspace:#{workspace.id}", %{
               "afterWorkspaceSequence" => 0
             })

    on_exit(fn -> stop_delivery_processes(workspace.id, session_id) end)
    Process.unlink(channel.channel_pid)
    leave(channel)

    {:ok, role} = Permissions.create_role(user, workspace, %{"name" => "A", "capabilities" => []})
    deliver_latest_and_drain(workspace.id, session_id)
    {:ok, _} = Permissions.update_role(user, role, %{"name" => "B"})
    deliver_latest_and_drain(workspace.id, session_id)

    # Only the second is kept: from before it, the client starts over.
    assert {:ok, resumed} = Phoenix.ChannelTest.connect(UserSocket, %{"token" => token})

    assert {:ok, %{resyncRequired: true} = response, _channel} =
             subscribe_and_join(resumed, WorkspaceChannel, "workspace:#{workspace.id}", %{
               "sessionId" => session_id,
               "sequence" => 0
             })

    on_exit(fn -> stop_delivery_processes(workspace.id, response.sessionId) end)

    assert {:ok, again} = Phoenix.ChannelTest.connect(UserSocket, %{"token" => token})

    assert {:ok, %{resyncRequired: false}, _channel} =
             subscribe_and_join(again, WorkspaceChannel, "workspace:#{workspace.id}", %{
               "sessionId" => session_id,
               "sequence" => 1
             })
  end

  test "answers editing requests, errors with their HTTP status", %{conn: conn} do
    %{token: token, user: user, workspace: workspace} = register_and_log_in_user(conn)
    page = Backend.Blocks.create_root_page!(workspace, user)

    assert {:ok, socket} = Phoenix.ChannelTest.connect(UserSocket, %{"token" => token})

    assert {:ok, %{sessionId: session_id}, channel} =
             subscribe_and_join(socket, WorkspaceChannel, "workspace:#{workspace.id}", %{})

    on_exit(fn -> stop_delivery_processes(workspace.id, session_id) end)

    ref = Phoenix.ChannelTest.push(channel, "page:load", %{"pageId" => page.id})
    assert_reply ref, :ok, %{pageId: page_id}, 1_000
    assert page_id == page.id

    ref = Phoenix.ChannelTest.push(channel, "page:load", %{"pageId" => Ecto.UUID.generate()})
    assert_reply ref, :error, %{httpStatus: 404, error: "page not found"}, 1_000
  end

  test "an expired session requests a resync and creates a replacement", %{conn: conn} do
    %{token: token, workspace: workspace} = register_and_log_in_user(conn)
    assert {:ok, socket} = Phoenix.ChannelTest.connect(UserSocket, %{"token" => token})

    expired_id = Ecto.UUID.generate()

    assert {:ok, response, _channel} =
             subscribe_and_join(
               socket,
               WorkspaceChannel,
               "workspace:#{workspace.id}",
               %{"sessionId" => expired_id, "sequence" => 4}
             )

    assert response.resyncRequired
    refute response.sessionId == expired_id
    on_exit(fn -> stop_delivery_processes(workspace.id, response.sessionId) end)
  end

  test "numbers events whose direct message was lost", %{conn: conn} do
    %{token: token, user: user, workspace: workspace} = register_and_log_in_user(conn)
    assert {:ok, socket} = Phoenix.ChannelTest.connect(UserSocket, %{"token" => token})

    assert {:ok, %{sessionId: session_id}, _channel} =
             subscribe_and_join(
               socket,
               WorkspaceChannel,
               "workspace:#{workspace.id}",
               %{"afterWorkspaceSequence" => 0}
             )

    on_exit(fn -> stop_delivery_processes(workspace.id, session_id) end)

    assert {:ok, _role} =
             Permissions.create_role(user, workspace, %{
               "name" => "First role",
               "capabilities" => ["view"]
             })

    [first] = committed_events(workspace.id)

    assert {:ok, _role} =
             Permissions.create_role(user, workspace, %{
               "name" => "Second role",
               "capabilities" => ["view"]
             })

    [^first, second] = committed_events(workspace.id)
    Coordinator.committed(second)
    _ = :sys.get_state(Coordinator)
    dispatcher = dispatcher!(workspace.id)
    _ = :sys.get_state(dispatcher)

    assert_push "event", %{sequence: 1, workspaceSequence: 1, eventId: second_id}
    assert second_id == second.id

    # The first one's message never came: the dispatcher finds it when it looks again.
    send(dispatcher, :recover)
    _ = :sys.get_state(dispatcher)

    assert_push "event", %{sequence: 2, workspaceSequence: 2, eventId: first_id}
    assert first_id == first.id
    assert Enum.map(Events.list_after(workspace.id, 0), & &1.id) == [second.id, first.id]
  end

  test "messages reach only those who can see them, also after access changes", %{conn: conn} do
    %{user: owner, workspace: workspace} = register_and_log_in_user(conn)

    %{user: guest, token: token} =
      register_and_log_in_user(build_conn(), %{workspace: workspace, role: "guest"})

    {:ok, channel} = Backend.Messages.create_channel(owner, workspace.id)
    viewer = Repo.get_by!(Permissions.Role, workspace_id: workspace.id, seed_key: "viewer")

    {:ok, binding} =
      Permissions.create_binding(owner, workspace, %{
        principalType: "user",
        principalId: guest.id,
        roleId: viewer.id,
        scopeType: "space",
        scopeId: channel.space_id
      })

    assert {:ok, socket} = Phoenix.ChannelTest.connect(UserSocket, %{"token" => token})

    assert {:ok, %{sessionId: session_id}, _channel} =
             subscribe_and_join(socket, WorkspaceChannel, "workspace:#{workspace.id}", %{})

    on_exit(fn -> stop_delivery_processes(workspace.id, session_id) end)

    {:ok, _} = Backend.Messages.create_message_with_event(owner, channel.id, %{body: "one"})
    deliver_latest_and_drain(workspace.id, session_id)
    assert_push "event", %{type: "message.created"}

    {:ok, _} =
      Permissions.delete_binding(owner, Permissions.get_binding!(workspace.id, binding.id))

    deliver_latest_and_drain(workspace.id, session_id)
    assert_push "event", %{type: "authorization.invalidated"}

    {:ok, _} = Backend.Messages.create_message_with_event(owner, channel.id, %{body: "two"})
    deliver_latest_and_drain(workspace.id, session_id)
    refute_push "event", %{type: "message.created"}
  end

  test "a message after a revocation doesn't reach whom it was revoked from, whichever arrives first",
       %{conn: conn} do
    %{user: owner, workspace: workspace} = register_and_log_in_user(conn)

    %{user: guest, token: token} =
      register_and_log_in_user(build_conn(), %{workspace: workspace, role: "guest"})

    {:ok, channel} = Backend.Messages.create_channel(owner, workspace.id)
    viewer = Repo.get_by!(Permissions.Role, workspace_id: workspace.id, seed_key: "viewer")

    {:ok, binding} =
      Permissions.create_binding(owner, workspace, %{
        principalType: "user",
        principalId: guest.id,
        roleId: viewer.id,
        scopeType: "space",
        scopeId: channel.space_id
      })

    assert {:ok, socket} = Phoenix.ChannelTest.connect(UserSocket, %{"token" => token})

    assert {:ok, %{sessionId: session_id}, _channel} =
             subscribe_and_join(socket, WorkspaceChannel, "workspace:#{workspace.id}", %{})

    on_exit(fn -> stop_delivery_processes(workspace.id, session_id) end)

    {:ok, _} = Backend.Messages.create_message_with_event(owner, channel.id, %{body: "one"})
    deliver_latest_and_drain(workspace.id, session_id)
    assert_push "event", %{type: "message.created"}

    # The revocation's event hasn't reached the dispatcher when the message after it does.
    {:ok, _} =
      Permissions.delete_binding(owner, Permissions.get_binding!(workspace.id, binding.id))

    {:ok, _} = Backend.Messages.create_message_with_event(owner, channel.id, %{body: "two"})
    deliver_latest_and_drain(workspace.id, session_id)
    refute_push "event", %{type: "message.created"}
  end

  test "a new session starting too far back starts at the latest, and its client over",
       %{conn: conn} do
    Application.put_env(:backend, :workspace_session_max_replay, 1)
    on_exit(fn -> Application.delete_env(:backend, :workspace_session_max_replay) end)
    %{token: token, user: user, workspace: workspace} = register_and_log_in_user(conn)

    for name <- ["A", "B"],
        do:
          {:ok, _} =
            Permissions.create_role(user, workspace, %{"name" => name, "capabilities" => []})

    {:ok, socket} = Phoenix.ChannelTest.connect(UserSocket, %{"token" => token})

    {:ok, %{sessionId: id}, _} =
      subscribe_and_join(socket, WorkspaceChannel, "workspace:#{workspace.id}", %{})

    on_exit(fn -> stop_delivery_processes(workspace.id, id) end)
    # A new dispatcher numbers every event it finds.
    deliver_latest_and_drain(workspace.id, id)
    latest = Events.latest_sequence(workspace.id)
    assert latest >= 2

    for {after_sequence, resync} <- [{0, true}, {latest - 1, false}] do
      {:ok, socket} = Phoenix.ChannelTest.connect(UserSocket, %{"token" => token})

      assert {:ok, %{resyncRequired: ^resync, workspaceSequence: from} = response, _} =
               subscribe_and_join(socket, WorkspaceChannel, "workspace:#{workspace.id}", %{
                 "afterWorkspaceSequence" => after_sequence
               })

      on_exit(fn -> stop_delivery_processes(workspace.id, response.sessionId) end)
      assert from == if(resync, do: latest, else: after_sequence)
    end
  end

  test "a session learns how far the events for others went", %{conn: conn} do
    %{user: owner, workspace: workspace} = register_and_log_in_user(conn)

    %{token: token} =
      register_and_log_in_user(build_conn(), %{workspace: workspace, role: "guest"})

    {:ok, channel} = Backend.Messages.create_channel(owner, workspace.id)
    assert {:ok, socket} = Phoenix.ChannelTest.connect(UserSocket, %{"token" => token})

    assert {:ok, %{sessionId: session_id}, _channel} =
             subscribe_and_join(socket, WorkspaceChannel, "workspace:#{workspace.id}", %{})

    on_exit(fn -> stop_delivery_processes(workspace.id, session_id) end)

    # Not for the guest.
    {:ok, _} = Backend.Messages.create_message_with_event(owner, channel.id, %{body: "one"})
    deliver_latest_and_drain(workspace.id, session_id)
    refute_push "event", %{type: "message.created"}
    [{session, _}] = Registry.lookup(Backend.WorkspaceDelivery.SessionRegistry, session_id)
    before = :sys.get_state(session).source_sequence

    dispatcher = dispatcher!(workspace.id)
    send(dispatcher, :renew)
    _ = :sys.get_state(dispatcher)
    assert :sys.get_state(session).source_sequence == Events.latest_sequence(workspace.id)
    assert :sys.get_state(session).source_sequence > before
  end

  test "a crashed dispatcher is replaced after its lease expires and remains unique", %{
    conn: conn
  } do
    %{token: token, workspace: workspace} = register_and_log_in_user(conn)
    assert {:ok, socket} = Phoenix.ChannelTest.connect(UserSocket, %{"token" => token})

    assert {:ok, %{sessionId: session_id}, _channel} =
             subscribe_and_join(
               socket,
               WorkspaceChannel,
               "workspace:#{workspace.id}",
               %{"afterWorkspaceSequence" => 0}
             )

    on_exit(fn -> stop_delivery_processes(workspace.id, session_id) end)

    first_dispatcher = dispatcher!(workspace.id)

    assert {:ok, ^first_dispatcher} = Backend.WorkspaceDelivery.ensure_dispatcher(workspace.id)
    monitor = Process.monitor(first_dispatcher)
    GenServer.stop(first_dispatcher, :forced_crash)
    assert_receive {:DOWN, ^monitor, :process, ^first_dispatcher, :forced_crash}
    _ = :sys.get_state(Backend.WorkspaceDelivery.DispatcherSupervisor)

    [{session, _value}] = Registry.lookup(Backend.WorkspaceDelivery.SessionRegistry, session_id)
    send(session, :resubscribe)
    _ = :sys.get_state(session)

    replacement = dispatcher!(workspace.id)

    refute replacement == first_dispatcher
    assert {:ok, ^replacement} = Backend.WorkspaceDelivery.ensure_dispatcher(workspace.id)
  end

  defp deliver_latest_and_drain(workspace_id, session_id) do
    workspace_id
    |> committed_events()
    |> List.last()
    |> Coordinator.committed()

    _ = :sys.get_state(Coordinator)
    dispatcher = dispatcher!(workspace_id)

    # The first returns once the event arrived; it's delivered in the drain queued after it.
    _ = :sys.get_state(dispatcher)
    _ = :sys.get_state(dispatcher)

    [{session, _value}] = Registry.lookup(Backend.WorkspaceDelivery.SessionRegistry, session_id)
    _ = :sys.get_state(session)
  end

  # Direct delivery is off in tests, so events stay unnumbered until a test sends them.
  defp committed_events(workspace_id) do
    Repo.all(
      from event in Backend.Events.Event,
        where: event.workspace_id == ^workspace_id,
        order_by: [asc: event.inserted_at, asc: event.id]
    )
  end

  defp stop_delivery_processes(workspace_id, session_id) do
    case Registry.lookup(Backend.WorkspaceDelivery.SessionRegistry, session_id) do
      [{pid, _value}] ->
        DynamicSupervisor.terminate_child(Backend.WorkspaceDelivery.SessionSupervisor, pid)

      [] ->
        :ok
    end

    case DispatcherRegistry.lookup(workspace_id) do
      {:ok, pid, _metadata} ->
        DynamicSupervisor.terminate_child(Backend.WorkspaceDelivery.DispatcherSupervisor, pid)

      :error ->
        :ok
    end
  end

  defp dispatcher!(workspace_id) do
    assert {:ok, pid, _metadata} = DispatcherRegistry.lookup(workspace_id)
    pid
  end
end
