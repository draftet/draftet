defmodule BackendWeb.ConversationChannelTest do
  use BackendWeb.ConnCase

  import Phoenix.ChannelTest, except: [connect: 2, push: 3]

  alias Backend.Messages
  alias BackendWeb.{ConversationChannel, UserSocket}

  test "joins an authorized conversation topic", %{conn: conn} do
    %{user: user, workspace: workspace, token: token} = register_and_log_in_user(conn)
    {:ok, channel} = Messages.create_channel(user, workspace.id)

    assert {:ok, socket} = Phoenix.ChannelTest.connect(UserSocket, %{"token" => token})

    assert {:ok,
            %{
              conversation: %{id: conversation_id},
              messagePage: %{messages: [], hasOlder: false, hasNewer: false},
              eventCursor: 0
            }, _socket} =
             subscribe_and_join(socket, ConversationChannel, "conversation:#{channel.id}")

    assert conversation_id == channel.id
  end

  test "denies a conversation topic without workspace access", %{conn: conn} do
    %{user: owner, workspace: workspace} =
      register_and_log_in_user(build_conn(), %{email: "conversation-owner@example.local"})

    {:ok, channel} = Messages.create_channel(owner, workspace.id)
    %{token: token} = register_and_log_in_user(conn, %{email: "conversation-other@example.local"})

    assert {:ok, socket} = Phoenix.ChannelTest.connect(UserSocket, %{"token" => token})

    assert {:error, %{reason: "unauthorized"}} =
             subscribe_and_join(socket, ConversationChannel, "conversation:#{channel.id}")
  end

  # Live events come with the workspace channel; the conversation channel only answers.
  test "creates messages", %{conn: conn} do
    %{user: user, workspace: workspace, token: token} = register_and_log_in_user(conn)
    {:ok, channel} = Messages.create_channel(user, workspace.id)

    {:ok, socket} = Phoenix.ChannelTest.connect(UserSocket, %{"token" => token})

    {:ok, _reply, socket} =
      subscribe_and_join(socket, ConversationChannel, "conversation:#{channel.id}")

    ref = Phoenix.ChannelTest.push(socket, "message:create", %{"body" => "hello"})

    assert_reply ref,
                 :ok,
                 %{
                   message: %{body: "hello", conversationId: conversation_id},
                   event: %{sequence: nil, type: "message.created"}
                 },
                 1_000

    refute_broadcast "event", _

    assert conversation_id == channel.id
  end

  test "creates message threads", %{conn: conn} do
    %{user: user, workspace: workspace, token: token} = register_and_log_in_user(conn)
    {:ok, channel} = Messages.create_channel(user, workspace.id)
    {:ok, message} = Messages.create_message(user, channel.id, %{body: "thread this"})

    {:ok, socket} = Phoenix.ChannelTest.connect(UserSocket, %{"token" => token})

    {:ok, _reply, socket} =
      subscribe_and_join(socket, ConversationChannel, "conversation:#{channel.id}")

    ref = Phoenix.ChannelTest.push(socket, "thread:create", %{"messageId" => message.id})

    assert_reply ref,
                 :ok,
                 %{
                   conversation: %{kind: "message_thread", parentMessageId: message_id},
                   event: %{
                     type: "conversation.created",
                     data: %{
                       "conversation" => %{kind: "message_thread"},
                       "thread" => %{parentMessageId: message_id, replyCount: 0}
                     }
                   }
                 },
                 1_000

    assert message_id == message.id
  end

  test "deletes messages", %{conn: conn} do
    %{user: user, workspace: workspace, token: token} = register_and_log_in_user(conn)
    {:ok, channel} = Messages.create_channel(user, workspace.id)
    {:ok, message} = Messages.create_message(user, channel.id, %{body: "remove this"})

    {:ok, socket} = Phoenix.ChannelTest.connect(UserSocket, %{"token" => token})

    {:ok, _reply, socket} =
      subscribe_and_join(socket, ConversationChannel, "conversation:#{channel.id}")

    ref = Phoenix.ChannelTest.push(socket, "message:delete", %{"messageId" => message.id})

    assert_reply ref,
                 :ok,
                 %{
                   message: %{id: message_id, deletedAt: deleted_at},
                   event: %{type: "message.deleted", data: %{"message" => %{id: message_id}}}
                 },
                 1_000

    assert message_id == message.id
    assert %DateTime{} = deleted_at
  end

  test "loads paginated messages before and after cursors", %{conn: conn} do
    %{user: user, workspace: workspace, token: token} = register_and_log_in_user(conn)
    {:ok, channel} = Messages.create_channel(user, workspace.id)
    {:ok, first} = Messages.create_message(user, channel.id, %{body: "first"})
    {:ok, second} = Messages.create_message(user, channel.id, %{body: "second"})
    {:ok, third} = Messages.create_message(user, channel.id, %{body: "third"})

    {:ok, socket} = Phoenix.ChannelTest.connect(UserSocket, %{"token" => token})

    {:ok, _reply, socket} =
      subscribe_and_join(socket, ConversationChannel, "conversation:#{channel.id}")

    before_ref = Phoenix.ChannelTest.push(socket, "messages:before", %{"messageId" => third.id})

    assert_reply before_ref,
                 :ok,
                 %{messagePage: %{messages: [%{id: first_id}, %{id: second_id}], hasNewer: true}},
                 1_000

    assert first_id == first.id
    assert second_id == second.id

    after_ref = Phoenix.ChannelTest.push(socket, "messages:after", %{"messageId" => first.id})

    assert_reply after_ref,
                 :ok,
                 %{
                   messagePage: %{messages: [%{id: ^second_id}, %{id: third_id}], hasOlder: true}
                 },
                 1_000

    assert third_id == third.id

    latest_ref = Phoenix.ChannelTest.push(socket, "messages:latest", %{})

    assert_reply latest_ref,
                 :ok,
                 %{
                   messagePage: %{
                     messages: [%{id: ^first_id}, %{id: ^second_id}, %{id: ^third_id}],
                     hasNewer: false
                   }
                 },
                 1_000
  end

  test "a reply's event carries its thread's summary for the parent conversation",
       %{conn: conn} do
    %{user: user, workspace: workspace, token: token} = register_and_log_in_user(conn)
    {:ok, channel} = Messages.create_channel(user, workspace.id)
    {:ok, parent_message} = Messages.create_message(user, channel.id, %{body: "parent"})
    {:ok, thread} = Messages.create_thread(user, parent_message.id)

    {:ok, thread_socket} = Phoenix.ChannelTest.connect(UserSocket, %{"token" => token})

    {:ok, _reply, thread_socket} =
      subscribe_and_join(thread_socket, ConversationChannel, "conversation:#{thread.id}")

    ref = Phoenix.ChannelTest.push(thread_socket, "message:create", %{"body" => "reply"})

    assert_reply ref,
                 :ok,
                 %{
                   event: %{
                     type: "message.created",
                     data: %{"thread" => %{replyCount: 1, parentConversationId: parent_id}}
                   }
                 },
                 1_000

    assert parent_id == channel.id
  end
end
