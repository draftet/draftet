defmodule Backend.MessagesTest do
  use BackendWeb.ConnCase

  alias Backend.{Messages, Operations, Sidebar}
  alias Backend.Blocks.Block
  alias Backend.Repo

  test "creates multiple channels in a workspace", %{conn: conn} do
    %{user: user, workspace: workspace} = register_and_log_in_user(conn)

    assert {:ok, general} = Messages.create_channel(user, workspace.id)
    assert {:ok, engineering} = Messages.create_channel(user, workspace.id)

    assert general.kind == "channel"
    assert general.parent_type == "workspace"
    assert general.parent_id == workspace.id
    assert engineering.parent_id == workspace.id
  end

  test "creates messages in a channel", %{conn: conn} do
    %{user: user, workspace: workspace} = register_and_log_in_user(conn)
    {:ok, channel} = Messages.create_channel(user, workspace.id)

    assert {:ok, message} = Messages.create_message(user, channel.id, %{body: "hello"})
    assert message.conversation_id == channel.id
    assert message.workspace_id == workspace.id
    assert message.author_id == user.id
    assert message.body == "hello"

    assert Messages.serialize_message(message).author == %{
             id: user.id,
             name: user.name,
             avatar: user.avatar,
             agent: false,
             app: false
           }
  end

  test "stores validated mentions by workspace user id", %{conn: conn} do
    %{user: owner, workspace: workspace} = register_and_log_in_user(conn)

    %{user: member} =
      register_and_log_in_user(build_conn(), %{
        workspace: workspace,
        name: "Alice Two",
        email: "mentioned@example.local",
        role: "member"
      })

    {:ok, channel} = Messages.create_channel(owner, workspace.id)

    assert {:ok, message} =
             Messages.create_message(owner, channel.id, %{
               body: "hello @Alice Two",
               mentions: [%{userId: member.id, start: 6, length: 10}]
             })

    assert [%{userId: user_id, start: 6, length: 10, name: "Alice Two"}] =
             Messages.serialize_message(message).mentions

    member |> Backend.Accounts.WorkspaceUser.changeset(%{name: "Renamed User"}) |> Repo.update!()

    assert {:ok, %{messages: [reloaded]}} =
             Messages.list_latest_messages_page(owner, channel.id, limit: 1)

    assert [%{userId: ^user_id, name: "Renamed User"}] =
             Messages.serialize_message(reloaded).mentions
  end

  test "a message is written in one statement, its event as stored", %{conn: conn} do
    %{user: owner, workspace: workspace} = register_and_log_in_user(conn)
    {:ok, channel} = Messages.create_channel(owner, workspace.id)
    {:ok, parent} = Messages.create_message(owner, channel.id, %{body: "parent"})
    {:ok, thread} = Messages.create_thread(owner, parent.id)
    {:ok, _} = Messages.create_message(owner, thread.id, %{body: "first"})

    queries = collect_queries()

    {:ok, {message, _event}} =
      Messages.create_message_with_event(owner, channel.id, %{body: "hello"})

    # The message and its workspace_events row are written together in one CTE statement.
    ran = queries.()
    assert Enum.count(ran, &String.contains?(&1, "INSERT INTO messages")) == 1
    assert Enum.count(ran, &String.contains?(&1, "INSERT INTO workspace_events")) == 1
    assert Repo.get!(Backend.Messages.Message, message.id).body == "hello"

    {:ok, {_reply, event}} = Messages.create_message_with_event(owner, thread.id, %{body: "two"})
    assert event.data["thread"].replyCount == 2

    stored = Repo.get!(Backend.Events.Event, event.id)
    assert stored.data == event.data |> Jason.encode!() |> Jason.decode!()
    assert stored.type == "message.created" and is_nil(stored.sequence)
  end

  test "a chat on a nested page is checked with the pages above it, read at once", %{conn: conn} do
    %{user: owner, workspace: workspace} = register_and_log_in_user(conn)

    %{user: member} =
      register_and_log_in_user(build_conn(), %{workspace: workspace, role: "member"})

    root = Backend.Blocks.create_root_page!(workspace, owner, "Root")
    middle = insert_child!(root, :page)
    chat_block = insert_child!(insert_child!(middle, :page), :conversation)
    chat = Messages.create_channel_for_block!(chat_block, owner.id)

    queries = collect_queries()
    {:ok, {_message, event}} = Messages.create_message_with_event(owner, chat.id, %{body: "hi"})
    before_prepare = length(queries.())
    assert Enum.count(queries.(), &String.contains?(&1, "conversation_chain")) == 1

    # The dispatcher's read for every recipient: one query, none to decide.
    prepared = Backend.WorkspaceDelivery.Projector.prepare(event)
    assert length(queries.()) - before_prepare == 1

    assert {true, _} =
             Backend.Authz.with_user_cache(prepared.authz, fn ->
               Backend.Authz.can_conversation?(member, :view, chat)
             end)

    middle |> Ecto.Changeset.change(permission_mode: "restricted") |> Repo.update!()
    {_chat, resources} = Backend.Authz.conversation_resources(chat.id)

    assert {false, _} =
             Backend.Authz.with_user_cache(resources, fn ->
               Backend.Authz.can_conversation?(member, :view, chat)
             end)
  end

  defp insert_child!(parent, type) do
    Repo.insert!(
      Block.system_changeset(%Block{}, %{
        workspace_id: parent.workspace_id,
        space_id: parent.space_id,
        parent_id: parent.id,
        type: type,
        alive: true,
        children: [],
        properties: %{},
        created_by: parent.created_by,
        updated_by: parent.created_by
      })
    )
  end

  defp collect_queries do
    agent = start_supervised!({Agent, fn -> [] end})
    handler = "messages-test-#{System.unique_integer([:positive])}"
    me = self()

    :telemetry.attach(
      handler,
      [:backend, :repo, :query],
      fn _, _, metadata, _ ->
        if self() == me, do: Agent.update(agent, &[metadata.query | &1])
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    fn -> Agent.get(agent, &Enum.reverse/1) end
  end

  test "rejects mentions of people outside the visible resource", %{conn: conn} do
    %{user: owner, workspace: workspace} = register_and_log_in_user(conn)

    %{user: outsider} =
      register_and_log_in_user(build_conn(), %{email: "mention-outsider@example.local"})

    {:ok, channel} = Messages.create_channel(owner, workspace.id)

    assert {:error, :invalid_mention} =
             Messages.create_message(owner, channel.id, %{
               body: "hello @Outsider",
               mentions: [%{userId: outsider.id, start: 6, length: 9}]
             })
  end

  test "creates one thread conversation per parent message", %{conn: conn} do
    %{user: user, workspace: workspace} = register_and_log_in_user(conn)
    {:ok, channel} = Messages.create_channel(user, workspace.id)
    {:ok, message} = Messages.create_message(user, channel.id, %{body: "split this out"})

    assert {:ok, thread} = Messages.create_thread(user, message.id)
    assert {:ok, same_thread} = Messages.create_thread(user, message.id)

    assert same_thread.id == thread.id
    assert thread.kind == "message_thread"
    assert thread.parent_type == "message"
    assert thread.parent_id == message.id
    assert thread.parent_message_id == message.id
    assert thread.parent_conversation_id == channel.id
  end

  test "rejects users without workspace access", %{conn: conn} do
    %{user: owner, workspace: workspace} =
      register_and_log_in_user(build_conn(), %{email: "messages-owner@example.local"})

    %{user: other} = register_and_log_in_user(conn, %{email: "messages-other@example.local"})

    assert {:ok, channel} = Messages.create_channel(owner, workspace.id)
    assert {:error, :forbidden} = Messages.create_message(other, channel.id, %{body: "nope"})
  end

  test "tracks unread messages per user and conversation", %{conn: conn} do
    %{user: owner, workspace: workspace} =
      register_and_log_in_user(build_conn(), %{email: "read-owner@example.local"})

    %{user: member} =
      register_and_log_in_user(conn, %{workspace: workspace, email: "read-member@example.local"})

    {:ok, channel} = Messages.create_channel(owner, workspace.id)
    {:ok, first} = Messages.create_message(owner, channel.id, %{body: "first"})
    {:ok, second} = Messages.create_message(owner, channel.id, %{body: "second"})
    {:ok, _own_message} = Messages.create_message(member, channel.id, %{body: "mine"})

    assert {:ok, %{firstUnreadMessageId: first_unread_id, unreadCount: 2}} =
             Messages.read_summary(member, channel.id)

    assert first_unread_id == first.id

    assert {:ok, _read_state} = Messages.mark_read(member, channel.id, first.id)

    assert {:ok, %{firstUnreadMessageId: second_unread_id, unreadCount: 1}} =
             Messages.read_summary(member, channel.id)

    assert second_unread_id == second.id
  end

  test "the read position never moves backward", %{conn: conn} do
    %{user: owner, workspace: workspace} =
      register_and_log_in_user(build_conn(), %{email: "forward-owner@example.local"})

    %{user: member} =
      register_and_log_in_user(conn, %{
        workspace: workspace,
        email: "forward-member@example.local"
      })

    {:ok, channel} = Messages.create_channel(owner, workspace.id)
    {:ok, first} = Messages.create_message(owner, channel.id, %{body: "first"})
    {:ok, second} = Messages.create_message(owner, channel.id, %{body: "second"})

    assert {:ok, %{last_read_message_id: last_read}} =
             Messages.mark_read(member, channel.id, second.id)

    assert last_read == second.id
    events = Repo.aggregate(Backend.Events.Event, :count)

    assert {:ok, %{last_read_message_id: ^last_read}} =
             Messages.mark_read(member, channel.id, first.id)

    # Not moving back appends no event.
    assert Repo.aggregate(Backend.Events.Event, :count) == events
    assert {:ok, %{unreadCount: 0}} = Messages.read_summary(member, channel.id)
  end

  test "counts unread messages of the channels a user can view", %{conn: conn} do
    %{user: owner, workspace: workspace} =
      register_and_log_in_user(build_conn(), %{email: "counts-owner@example.local"})

    %{user: member} =
      register_and_log_in_user(conn, %{workspace: workspace, email: "counts-member@example.local"})

    {:ok, channel} = Messages.create_channel(owner, workspace.id)
    {:ok, read_channel} = Messages.create_channel(owner, workspace.id)
    {:ok, first} = Messages.create_message(owner, channel.id, %{body: "first"})
    {:ok, _second} = Messages.create_message(owner, channel.id, %{body: "second"})
    {:ok, deleted} = Messages.create_message(owner, channel.id, %{body: "gone"})
    {:ok, _deleted} = Messages.delete_message(owner, channel.id, deleted.id)
    {:ok, _own} = Messages.create_message(member, channel.id, %{body: "mine"})
    {:ok, thread} = Messages.create_thread(owner, first.id)
    {:ok, _reply} = Messages.create_message(owner, thread.id, %{body: "reply"})
    {:ok, read} = Messages.create_message(owner, read_channel.id, %{body: "read"})
    {:ok, _state} = Messages.mark_read(member, read_channel.id, read.id)

    assert Messages.unread_counts(member, workspace.id) == %{channel.id => 2}

    %{user: outsider} =
      register_and_log_in_user(build_conn(), %{email: "counts-outsider@example.local"})

    assert Messages.unread_counts(outsider, workspace.id) == %{}

    # Up to a sequence: messages whose events aren't numbered up to it come as events.
    assert Messages.unread_counts(member, workspace.id, 0) == %{}
  end

  test "a deleted message stays as the way into its live replies", %{conn: conn} do
    %{user: user, workspace: workspace} = register_and_log_in_user(conn)
    {:ok, channel} = Messages.create_channel(user, workspace.id)
    {:ok, parent} = Messages.create_message(user, channel.id, %{body: "secret"})
    {:ok, thread} = Messages.create_thread(user, parent.id)
    {:ok, reply} = Messages.create_message(user, thread.id, %{body: "reply"})
    {:ok, plain} = Messages.create_message(user, channel.id, %{body: "plain"})

    {:ok, _} = Messages.delete_message(user, channel.id, parent.id)
    {:ok, _} = Messages.delete_message(user, channel.id, plain.id)

    assert {:ok, %{messages: [shown]}} = Messages.list_latest_messages_page(user, channel.id)
    assert shown.id == parent.id
    assert shown.thread_id == thread.id

    assert Repo.get!(Backend.Messages.Message, parent.id).body == "secret"

    serialized = Messages.serialize_message(shown)
    assert serialized.body == ""
    assert serialized.mentions == []
    assert serialized.deletedAt

    assert {:ok, same_thread} = Messages.create_thread(user, parent.id)
    assert same_thread.id == thread.id

    {:ok, _} = Messages.delete_message(user, thread.id, reply.id)
    assert {:ok, %{messages: []}} = Messages.list_latest_messages_page(user, channel.id)
  end

  test "a deleted message without a thread can't get one", %{conn: conn} do
    %{user: user, workspace: workspace} = register_and_log_in_user(conn)
    {:ok, channel} = Messages.create_channel(user, workspace.id)
    {:ok, message} = Messages.create_message(user, channel.id, %{body: "gone"})
    {:ok, _} = Messages.delete_message(user, channel.id, message.id)

    assert {:error, :not_found} = Messages.create_thread(user, message.id)
  end

  test "lists each thread's unread replies per user", %{conn: conn} do
    %{user: owner, workspace: workspace} =
      register_and_log_in_user(build_conn(), %{email: "thread-owner@example.local"})

    %{user: member} =
      register_and_log_in_user(conn, %{workspace: workspace, email: "thread-member@example.local"})

    {:ok, channel} = Messages.create_channel(owner, workspace.id)
    {:ok, parent} = Messages.create_message(owner, channel.id, %{body: "parent"})
    {:ok, thread} = Messages.create_thread(owner, parent.id)
    {:ok, first} = Messages.create_message(owner, thread.id, %{body: "first"})
    {:ok, second} = Messages.create_message(owner, thread.id, %{body: "second"})
    {:ok, deleted} = Messages.create_message(owner, thread.id, %{body: "gone"})
    {:ok, _} = Messages.delete_message(owner, thread.id, deleted.id)
    {:ok, _own} = Messages.create_message(member, thread.id, %{body: "mine"})

    listed = fn user ->
      {:ok, %{messages: [message]}} = Messages.list_latest_messages_page(user, channel.id)
      Messages.serialize_message(message)
    end

    assert %{threadReplyCount: 3, threadUnreadCount: 2, threadLastReadAt: nil} = listed.(member)
    assert %{threadUnreadCount: 1} = listed.(owner)

    {:ok, read_state} = Messages.mark_read(member, thread.id, first.id)
    last_read_at = read_state.last_read_at
    assert %{threadUnreadCount: 1, threadLastReadAt: ^last_read_at} = listed.(member)

    {:ok, _} = Messages.mark_read(member, thread.id, second.id)
    assert %{threadUnreadCount: 0} = listed.(member)
  end

  test "people who can't post can open a thread but not start one", %{conn: conn} do
    %{user: owner, workspace: workspace} =
      register_and_log_in_user(build_conn(), %{email: "open-owner@example.local"})

    %{user: viewer} =
      register_and_log_in_user(conn, %{
        workspace: workspace,
        email: "open-viewer@example.local",
        role: "guest"
      })

    {:ok, channel} = Messages.create_channel(owner, workspace.id)

    viewer_role =
      Repo.get_by!(Backend.Permissions.Role, workspace_id: workspace.id, seed_key: "viewer")

    {:ok, _} =
      Backend.Permissions.create_binding(owner, workspace, %{
        principalType: "user",
        principalId: viewer.id,
        roleId: viewer_role.id,
        scopeType: "space",
        scopeId: channel.space_id
      })

    {:ok, with_thread} = Messages.create_message(owner, channel.id, %{body: "has a thread"})
    {:ok, thread} = Messages.create_thread(owner, with_thread.id)
    {:ok, without} = Messages.create_message(owner, channel.id, %{body: "no thread"})

    refute Backend.Authz.can_conversation?(viewer, :post, channel)
    assert Backend.Authz.can_conversation?(viewer, :view, channel)

    assert {:ok, opened} = Messages.create_thread(viewer, with_thread.id)
    assert opened.id == thread.id
    assert {:error, :forbidden} = Messages.create_thread(viewer, without.id)
  end

  test "lists a message window around a target message", %{conn: conn} do
    %{user: user, workspace: workspace} = register_and_log_in_user(conn)
    {:ok, channel} = Messages.create_channel(user, workspace.id)
    {:ok, _first} = Messages.create_message(user, channel.id, %{body: "first"})
    {:ok, second} = Messages.create_message(user, channel.id, %{body: "second"})
    {:ok, third} = Messages.create_message(user, channel.id, %{body: "third"})
    {:ok, fourth} = Messages.create_message(user, channel.id, %{body: "fourth"})
    {:ok, _fifth} = Messages.create_message(user, channel.id, %{body: "fifth"})

    assert {:ok, page} =
             Messages.list_messages_around(user, channel.id, third.id,
               before_limit: 1,
               after_limit: 1
             )

    assert Enum.map(page.messages, & &1.id) == [second.id, third.id, fourth.id]
    assert page.hasOlder
    assert page.hasNewer
  end

  test "lists messages before and after cursor messages", %{conn: conn} do
    %{user: user, workspace: workspace} = register_and_log_in_user(conn)
    {:ok, channel} = Messages.create_channel(user, workspace.id)
    {:ok, first} = Messages.create_message(user, channel.id, %{body: "first"})
    {:ok, second} = Messages.create_message(user, channel.id, %{body: "second"})
    {:ok, third} = Messages.create_message(user, channel.id, %{body: "third"})
    {:ok, fourth} = Messages.create_message(user, channel.id, %{body: "fourth"})

    assert {:ok, before_page} =
             Messages.list_messages_before(user, channel.id, third.id, limit: 2)

    assert Enum.map(before_page.messages, & &1.id) == [first.id, second.id]
    refute before_page.hasOlder
    assert before_page.hasNewer

    assert {:ok, after_page} = Messages.list_messages_after(user, channel.id, second.id, limit: 1)
    assert Enum.map(after_page.messages, & &1.id) == [third.id]
    assert after_page.hasOlder
    assert after_page.hasNewer

    assert {:ok, latest_page} = Messages.list_latest_messages_page(user, channel.id, limit: 2)
    assert Enum.map(latest_page.messages, & &1.id) == [third.id, fourth.id]
    assert latest_page.hasOlder
    refute latest_page.hasNewer
  end

  test "conversation channel join includes read state", %{conn: conn} do
    %{user: user, workspace: workspace} = register_and_log_in_user(conn)
    {:ok, channel} = Messages.create_channel(user, workspace.id)

    assert {:ok, %{unreadCount: 0, firstUnreadMessageId: nil}} =
             Messages.read_summary(user, channel.id)
  end

  test "creating a conversation block creates a matching channel conversation", %{conn: conn} do
    %{user: user, workspace: workspace} = register_and_log_in_user(conn)
    block_id = Ecto.UUID.generate()
    space = Backend.Permissions.first_shared_space!(workspace.id)

    Operations.Apply.apply!(workspace.id, user.id, %{
      "command" => "set",
      "pointer" => %{"table" => "block", "id" => block_id, "workspaceId" => workspace.id},
      "path" => [],
      "args" => %{
        "id" => block_id,
        "type" => "conversation",
        "workspace_id" => workspace.id,
        "space_id" => space.id,
        "alive" => true,
        "children" => [],
        "properties" => %{},
        "textState" => Base.encode64(Backend.TextCrdt.put_plain_text("Team chat").text_state)
      }
    })

    block = Repo.get!(Block, block_id)
    conversation = Messages.get_conversation!(block_id)

    assert block.type == :conversation
    assert block.text == "Team chat"
    assert conversation.kind == "channel"
    assert conversation.parent_type == "workspace"
    assert conversation.parent_id == workspace.id
  end

  test "conversation blocks can be added to the sidebar", %{conn: conn} do
    %{user: user, workspace: workspace} = register_and_log_in_user(conn)

    personal_space = Backend.Permissions.ensure_personal_space!(workspace, user.id)

    block =
      Backend.Blocks.create_root_page_in_space!(workspace, user, personal_space, "Chat")
      |> Ecto.Changeset.change(type: :conversation)
      |> Repo.update!()

    sidebar = Sidebar.add_page_to_private!(workspace, user, block.id)

    assert [%{items: items}] = Enum.filter(sidebar.sections, &(&1.kind == "private"))
    assert Enum.any?(items, &(&1.page_block_id == block.id))
  end

  test "adds and removes reactions, one per person and emoji", %{conn: conn} do
    %{user: owner, workspace: workspace} = register_and_log_in_user(conn)

    %{user: member} =
      register_and_log_in_user(build_conn(), %{
        workspace: workspace,
        name: "Reacting Member",
        email: "reacting@example.local"
      })

    {:ok, channel} = Messages.create_channel(owner, workspace.id)
    {:ok, message} = Messages.create_message(owner, channel.id, %{body: "hello"})

    assert {:ok, {[%{emoji: "👍", count: 1}], %{type: "message.reactions_changed"}}} =
             Messages.add_reaction_with_event(owner, channel.id, message.id, %{"emoji" => "👍"})

    # Once per person: the same again changes nothing.
    assert {:ok, {[%{count: 1}], nil}} =
             Messages.add_reaction_with_event(owner, channel.id, message.id, %{"emoji" => "👍"})

    assert {:ok, {_, _}} =
             Messages.add_reaction_with_event(member, channel.id, message.id, %{"emoji" => "🎉"})

    assert {:ok, {[thumbs, party], _}} =
             Messages.add_reaction_with_event(member, channel.id, message.id, %{"emoji" => "👍"})

    assert thumbs.count == 2 and thumbs.userIds == [owner.id, member.id]
    assert thumbs.userNames == [owner.name, "Reacting Member"]
    assert party.emoji == "🎉"

    assert {:ok, [listed]} = Messages.list_messages(owner, channel.id)
    assert [%{emoji: "👍", count: 2}, %{emoji: "🎉"}] = Messages.serialize_message(listed).reactions

    # The emoji are in the order of their earliest reaction left.
    assert {:ok, {[%{emoji: "🎉"}, %{emoji: "👍", userIds: [member_id]}], %{}}} =
             Messages.remove_reaction_with_event(owner, channel.id, message.id, %{"emoji" => "👍"})

    assert member_id == member.id

    assert {:error, :invalid_reaction} =
             Messages.add_reaction_with_event(owner, channel.id, message.id, %{"emoji" => "ab"})

    assert {:error, :invalid_reaction} =
             Messages.add_reaction_with_event(owner, channel.id, message.id, %{
               "customEmojiId" => Ecto.UUID.generate()
             })

    {:ok, _} = Messages.delete_message(owner, channel.id, message.id)

    assert {:error, :not_found} =
             Messages.add_reaction_with_event(owner, channel.id, message.id, %{"emoji" => "👍"})
  end

  test "supports plain and markdown body formats and rejects unsupported formats", %{conn: conn} do
    %{user: user, workspace: workspace} = register_and_log_in_user(conn)
    {:ok, channel} = Messages.create_channel(user, workspace.id)

    assert {:ok, plain} = Messages.create_message(user, channel.id, %{body: "plain text"})
    assert plain.body_format == "plain"
    assert Messages.serialize_message(plain).bodyFormat == "plain"

    assert {:ok, md} =
             Messages.create_message(user, channel.id, %{
               body: "**bold** and `code`",
               bodyFormat: "markdown"
             })

    assert md.body_format == "markdown"
    assert Messages.serialize_message(md).bodyFormat == "markdown"

    assert {:error, %Ecto.Changeset{}} =
             Messages.create_message(user, channel.id, %{
               body: "bad format",
               bodyFormat: "rtf"
             })
  end

  test "validates html message attachments and clears them on delete", %{conn: conn} do
    %{user: user, workspace: workspace} = register_and_log_in_user(conn)
    {:ok, channel} = Messages.create_channel(user, workspace.id)

    assert {:ok, message} =
             Messages.create_message(user, channel.id, %{
               body: "Daily report",
               bodyFormat: "markdown",
               attachments: [
                 %{
                   "type" => "html",
                   "html" => "<div class='card'>KPI: 42</div>",
                   "title" => "Daily KPI",
                   "height" => 180
                 }
               ]
             })

    assert [
             %{
               "type" => "html",
               "html" => "<div class='card'>KPI: 42</div>",
               "title" => "Daily KPI",
               "height" => 180
             }
           ] = Messages.serialize_message(message).attachments

    # Rejects out-of-bounds height
    assert {:error, %Ecto.Changeset{}} =
             Messages.create_message(user, channel.id, %{
               body: "Too tall",
               attachments: [%{"type" => "html", "html" => "<p>x</p>", "height" => 5000}]
             })

    # Deleting clears serialized attachments
    {:ok, deleted} = Messages.delete_message(user, channel.id, message.id)
    assert Messages.serialize_message(deleted).attachments == []
  end

  test "app_embed attachments require share permission and grant channel viewers embed-scoped access until deleted",
       %{conn: conn} do
    %{user: owner, workspace: workspace} = register_and_log_in_user(conn)

    %{user: member} =
      register_and_log_in_user(build_conn(), %{
        workspace: workspace,
        name: "Channel Member",
        email: "channel-embed-member@example.local",
        role: "member"
      })

    # Private app under a restricted root page: `member` has NO direct access to it.
    root = Backend.Blocks.create_root_page!(workspace, owner, "Private Apps")

    {:ok, _} =
      Backend.Permissions.update_resource(owner, root, %{permissionMode: "restricted"})

    app_block =
      Backend.Blocks.create_child!(root, owner, %{type: :app, text: "Approval Widget"})

    {:ok, _, _} =
      Backend.Apps.deploy!(owner, app_block, %{
        "ui" => %{"main" => "<h1>Admin</h1>", "card" => "<h1>Approve Card</h1>"},
        "functions" => """
        export const status = appQuery(async (ctx) => ({
          viewerId: ctx.auth?.id ?? null
        }));
        """
      })

    {:ok, channel} = Messages.create_channel(owner, workspace.id)

    # Member cannot attach an app they do not have share permission on.
    assert {:error, :forbidden} =
             Messages.create_message(member, channel.id, %{
               body: "Trying to embed",
               attachments: [
                 %{"type" => "app_embed", "appId" => app_block.id, "entry" => "card", "props" => %{}}
               ]
             })

    # Owner embeds the `card` entry in the channel.
    assert {:ok, msg} =
             Messages.create_message(owner, channel.id, %{
               body: "Please approve",
               attachments: [
                 %{
                   "type" => "app_embed",
                   "appId" => app_block.id,
                   "entry" => "card",
                   "props" => %{"ticketId" => "T-1"}
                 }
               ]
             })

    # Member still cannot access the app directly.
    assert :forbidden = Backend.Apps.describe(member, app_block.id)

    # Member CAN describe the app via the message embed, receiving ONLY the embedded `card` UI.
    assert {:ok, desc} = Backend.Apps.describe(member, app_block.id, embed_block_id: msg.id)
    assert desc.ui == %{"card" => "<h1>Approve Card</h1>"}
    assert desc.entries == ["card"]
    refute desc.canEmbed

    # Member CAN run app queries scoped to that message embed.
    assert {:ok, %{"viewerId" => viewer_id}, _deps} =
             Backend.Functions.query(member, app_block.id, "status", %{}, embed_block_id: msg.id)

    assert viewer_id == member.id

    # Deleting the message immediately revokes embed-granted access.
    assert {:ok, _} = Messages.delete_message(owner, channel.id, msg.id)
    assert :forbidden = Backend.Apps.describe(member, app_block.id, embed_block_id: msg.id)
  end
end
