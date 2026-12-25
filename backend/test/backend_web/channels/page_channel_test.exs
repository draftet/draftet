defmodule BackendWeb.PageChannelTest do
  use BackendWeb.ConnCase

  require Phoenix.ChannelTest

  alias Backend.Blocks
  alias BackendWeb.{PageChannel, UserSocket}

  test "connect rejects missing token" do
    assert :error = Phoenix.ChannelTest.connect(UserSocket, %{})
  end

  test "joins authorized page topic", %{conn: conn} do
    %{user: user, workspace: workspace, token: token} = register_and_log_in_user(conn)
    page = Blocks.create_root_page!(workspace, user, "Socket Page")

    assert {:ok, socket} = Phoenix.ChannelTest.connect(UserSocket, %{"token" => token})

    assert {:ok, %{pageId: page_id, workspaceId: workspace_id}, _socket} =
             Phoenix.ChannelTest.subscribe_and_join(socket, PageChannel, "page:#{page.id}")

    assert page_id == page.id
    assert workspace_id == workspace.id
  end

  test "joins authorized table topic", %{conn: conn} do
    %{user: user, workspace: workspace, token: token} = register_and_log_in_user(conn)
    root = Blocks.create_root_page!(workspace, user, "Socket Root")
    table = Blocks.create_child!(root, user, %{type: :table, text: "Socket Table"})

    assert {:ok, socket} = Phoenix.ChannelTest.connect(UserSocket, %{"token" => token})

    assert {:ok, %{pageId: page_id, workspaceId: workspace_id}, _socket} =
             Phoenix.ChannelTest.subscribe_and_join(socket, PageChannel, "page:#{table.id}")

    assert page_id == table.id
    assert workspace_id == workspace.id
  end

  test "denies page topic without workspace access", %{conn: conn} do
    %{workspace: workspace, user: owner} =
      register_and_log_in_user(build_conn(), %{email: "socket-owner@example.local"})

    page = Blocks.create_root_page!(workspace, owner, "Denied Page")
    %{token: token} = register_and_log_in_user(conn, %{email: "socket-other@example.local"})

    assert {:ok, socket} = Phoenix.ChannelTest.connect(UserSocket, %{"token" => token})

    assert {:error, %{reason: "unauthorized"}} =
             Phoenix.ChannelTest.subscribe_and_join(socket, PageChannel, "page:#{page.id}")
  end

  test "a member who loses access to the page leaves its topic", %{conn: conn} do
    %{user: owner, workspace: workspace} = register_and_log_in_user(conn)
    page = Blocks.create_root_page!(workspace, owner, "Shared Page")

    %{token: token} =
      register_and_log_in_user(build_conn(), %{workspace: workspace, role: "member"})

    {:ok, socket} = Phoenix.ChannelTest.connect(UserSocket, %{"token" => token})

    {:ok, _reply, socket} =
      Phoenix.ChannelTest.subscribe_and_join(socket, PageChannel, "page:#{page.id}")

    Process.unlink(socket.channel_pid)
    monitor = Process.monitor(socket.channel_pid)

    # A change that leaves the member's access as it was keeps them.
    {:ok, _space} = Backend.Permissions.create_space(owner, workspace, %{name: "Other"})
    refute_receive {:DOWN, ^monitor, _, _, _}, 200

    {:ok, _page} =
      Backend.Permissions.update_resource(
        owner,
        Backend.Repo.get!(Backend.Blocks.Block, page.id),
        %{
          permissionMode: "restricted"
        }
      )

    assert_receive {:DOWN, ^monitor, _, _, _}, 1_000
  end

  test "tracks tabs that join with a presence id and shares their cursors", %{conn: conn} do
    %{user: user, workspace: workspace, token: token} = register_and_log_in_user(conn)
    page = Blocks.create_root_page!(workspace, user, "Presence Page")
    block = Blocks.create_child!(page, user, %{type: :text, text: "Shared"})
    {:ok, socket} = Phoenix.ChannelTest.connect(UserSocket, %{"token" => token})

    {:ok, _reply, socket} =
      Phoenix.ChannelTest.subscribe_and_join(socket, PageChannel, "page:#{page.id}", %{
        "presenceId" => "tab-1"
      })

    user_id = user.id

    Phoenix.ChannelTest.assert_push("presence_state", %{
      "tab-1" => %{metas: [%{userId: ^user_id}]}
    })

    Phoenix.ChannelTest.assert_broadcast("presence_diff", %{
      joins: %{"tab-1" => %{metas: [%{userId: ^user_id}]}}
    })

    Phoenix.ChannelTest.push(socket, "cursor", %{
      "blockId" => block.id,
      "anchor" => "AAEC",
      "head" => "AAED"
    })

    block_id = block.id

    Phoenix.ChannelTest.assert_broadcast("cursor", %{
      presenceId: "tab-1",
      blockId: ^block_id,
      anchor: "AAEC",
      head: "AAED"
    })

    # To the others only.
    Phoenix.ChannelTest.refute_push("cursor", _payload)

    Phoenix.ChannelTest.push(socket, "cursor", %{"blockId" => "not-a-block", "anchor" => nil})
    Phoenix.ChannelTest.refute_broadcast("cursor", _payload)

    Phoenix.ChannelTest.push(socket, "cursor", %{"blockId" => nil})
    Phoenix.ChannelTest.assert_broadcast("cursor", %{presenceId: "tab-1", blockId: nil})
    Phoenix.ChannelTest.refute_broadcast("presence_diff", _payload)
  end

  test "tabs without a presence id are not tracked", %{conn: conn} do
    %{user: user, workspace: workspace, token: token} = register_and_log_in_user(conn)
    page = Blocks.create_root_page!(workspace, user, "Quiet Page")
    {:ok, socket} = Phoenix.ChannelTest.connect(UserSocket, %{"token" => token})

    {:ok, _reply, socket} =
      Phoenix.ChannelTest.subscribe_and_join(socket, PageChannel, "page:#{page.id}")

    Phoenix.ChannelTest.push(socket, "cursor", %{"blockId" => nil})
    Phoenix.ChannelTest.refute_push("presence_state", _payload)
    Phoenix.ChannelTest.refute_broadcast("presence_diff", _payload)
    Phoenix.ChannelTest.refute_broadcast("cursor", _payload)
  end
end
