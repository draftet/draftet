defmodule Backend.Messages do
  import Ecto.Query

  alias Backend.{Authz, Events, People, Permissions, Repo, Workspaces}
  alias Backend.Events.Event
  alias Backend.Emojis.CustomEmoji
  alias Backend.Messages.{Conversation, Message, MessageMention, MessageReaction, ReadState}

  @default_page_limit 50
  # Different emoji on one message.
  @max_reactions 50
  @emoji ~r/\p{Extended_Pictographic}|\p{Regional_Indicator}|\x{20E3}/u
  @max_page_limit 100

  def get_conversation(id), do: Repo.get(Conversation, id)
  def get_conversation!(id), do: Repo.get!(Conversation, id)

  def create_channel(user, workspace_id, attrs \\ %{}) do
    with {:ok, workspace} <- fetch_workspace(workspace_id),
         space_id <- Map.get(attrs, :space_id) || Map.get(attrs, "spaceId"),
         space <-
           if(space_id,
             do: Repo.get_by(Backend.Permissions.Space, id: space_id, workspace_id: workspace.id),
             else: Permissions.first_shared_space!(workspace.id)
           ),
         %Backend.Permissions.Space{} <- space,
         :ok <- authorize_space(user, :create_resource, space) do
      insert_channel(%{
        workspace_id: workspace.id,
        space_id: space.id,
        kind: "channel",
        parent_type: "workspace",
        parent_id: workspace.id,
        created_by: user.id
      })
    end
  end

  def create_channel_for_block!(block, actor_id) do
    attrs = %{
      id: block.id,
      workspace_id: block.workspace_id,
      space_id: block.space_id,
      kind: "channel",
      parent_type: "workspace",
      parent_id: block.workspace_id,
      created_by: actor_id
    }

    case insert_channel(attrs) do
      {:ok, conversation} ->
        conversation

      {:error, %Ecto.Changeset{} = changeset} ->
        raise Ecto.InvalidChangesetError, changeset: changeset
    end
  end

  def list_channels(user, workspace_id) do
    with {:ok, workspace} <- fetch_workspace(workspace_id) do
      channels =
        Repo.all(
          from conversation in Conversation,
            where: conversation.workspace_id == ^workspace.id and conversation.kind == "channel",
            order_by: [asc: conversation.inserted_at, asc: conversation.id]
        )
        |> then(fn conversations ->
          Authz.with_cache(fn ->
            Enum.filter(conversations, &Authz.can_conversation?(user, :view, &1))
          end)
        end)

      {:ok, channels}
    end
  end

  def create_message(user, conversation_id, attrs) do
    create_message_with_event(user, conversation_id, attrs)
    |> discard_event()
  end

  def create_message_with_event(user, conversation_id, attrs) do
    # One cache for the post check and the mention checks, which ask the same.
    Authz.with_cache(fn -> insert_message(user, conversation_id, attrs) end)
  end

  defp insert_message(user, conversation_id, attrs) do
    body_format =
      Map.get(attrs, "bodyFormat") ||
        Map.get(attrs, :bodyFormat) ||
        Map.get(attrs, "body_format") ||
        Map.get(attrs, :body_format) ||
        "plain"

    raw_attachments = Map.get(attrs, "attachments") || Map.get(attrs, :attachments) || []

    with %Conversation{} = conversation <- Authz.load_conversation(conversation_id),
         :ok <- authorize_conversation(user, :post, conversation),
         {:ok, mentions} <- validate_mentions(user, conversation, attrs),
         {:ok, message} <-
           %Message{}
           |> Message.changeset(%{
             conversation_id: conversation.id,
             workspace_id: conversation.workspace_id,
             author_id: user.id,
             body: Map.get(attrs, "body") || Map.get(attrs, :body),
             body_format: body_format,
             attachments: raw_attachments
           })
           |> Ecto.Changeset.apply_action(:insert),
         :ok <- authorize_attachments(user, conversation.workspace_id, message.attachments) do
      {:ok, write_message(message, user, mentions, conversation)}
    else
      nil -> {:error, :not_found}
      error -> error
    end
  end

  defp authorize_attachments(_user, _workspace_id, []), do: :ok

  defp authorize_attachments(user, workspace_id, attachments) do
    Enum.reduce_while(attachments, :ok, fn
      %{"type" => "app_embed", "appId" => app_id}, :ok ->
        case Repo.get_by(Backend.Blocks.Block,
               id: app_id,
               workspace_id: workspace_id,
               type: :app,
               alive: true
             ) do
          %Backend.Blocks.Block{} = app_block ->
            if Authz.can?(user, :share_resource, app_block),
              do: {:cont, :ok},
              else: {:halt, {:error, :forbidden}}

          nil ->
            {:halt, {:error, :not_found}}
        end

      _other, :ok ->
        {:cont, :ok}
    end)
  end

  # The message, its mentions and its event in one statement, so one round trip and no
  # transaction around it. What the event carries is built here; a thread's reply count,
  # which needs the replies, in the statement.
  defp write_message(message, author, mentions, conversation) do
    now = DateTime.utc_now()

    message = %{
      message
      | id: Ecto.UUID.generate(),
        inserted_at: now,
        updated_at: now,
        author: author,
        mentions:
          Enum.map(mentions, fn mention ->
            %MessageMention{
              id: Ecto.UUID.generate(),
              user_id: mention.user_id,
              start: mention.start,
              length: mention.length,
              user: mention.user,
              inserted_at: now
            }
          end)
    }

    message = %{message | mentions: Enum.map(message.mentions, &%{&1 | message_id: message.id})}
    # Its reply count comes from the statement.
    thread = thread_summary_for_conversation(conversation, nil)

    event = %Event{
      id: Ecto.UUID.generate(),
      workspace_id: message.workspace_id,
      type: "message.created",
      schema_version: 1,
      actor_id: author.id,
      subject_type: "message",
      subject_id: message.id,
      data: %{"message" => serialize_message(message), "thread" => thread},
      inserted_at: now
    }

    uuid = &Ecto.UUID.dump!/1

    %{rows: [[reply_count]]} =
      Repo.query!(
        """
        WITH message AS (
          INSERT INTO messages
            (id, conversation_id, workspace_id, author_id, body, body_format, attachments, inserted_at, updated_at)
          VALUES ($1, $2, $3, $4, $5, $6, $16, $7, $7)
        ), mentions AS (
          INSERT INTO message_mentions (id, message_id, user_id, start, length, inserted_at)
          SELECT mention.id, $1, mention.user_id, mention.start, mention.length, $7
          FROM unnest($8::uuid[], $9::uuid[], $10::int[], $11::int[])
            AS mention(id, user_id, start, length)
        ), replies AS (
          -- The new reply isn't visible here yet.
          SELECT CASE WHEN $12 THEN count(*) + 1 END AS count
          FROM messages
          WHERE $12 AND conversation_id = $2 AND deleted_at IS NULL
        ), event AS (
          INSERT INTO workspace_events
            (id, workspace_id, type, schema_version, actor_id, subject_type, subject_id, data,
             inserted_at)
          SELECT $13, $3, $14, 1, $4, 'message', $1,
            CASE WHEN $12 THEN jsonb_set($15::jsonb, '{thread,replyCount}', to_jsonb(replies.count))
              ELSE $15::jsonb END,
            $7
          FROM replies
        )
        SELECT count FROM replies
        """,
        [
          uuid.(message.id),
          uuid.(message.conversation_id),
          uuid.(message.workspace_id),
          uuid.(author.id),
          message.body,
          message.body_format,
          now,
          Enum.map(message.mentions, &uuid.(&1.id)),
          Enum.map(message.mentions, &uuid.(&1.user_id)),
          Enum.map(message.mentions, & &1.start),
          Enum.map(message.mentions, & &1.length),
          not is_nil(thread),
          uuid.(event.id),
          event.type,
          event.data,
          message.attachments || []
        ]
      )

    event =
      if thread,
        do: put_in(event.data["thread"].replyCount, reply_count),
        else: event

    Backend.Events.after_commit(fn ->
      Backend.Search.sync_message(message)
      Backend.Notifications.Triggers.on_message_created(message, author, conversation)
    end)

    {message, Events.inserted(event)}
  end

  def delete_message(user, conversation_id, message_id) do
    delete_message_with_event(user, conversation_id, message_id)
    |> discard_event()
  end

  def delete_message_with_event(user, conversation_id, message_id) do
    with {:ok, conversation} <- fetch_conversation(conversation_id),
         {:ok, message} <- fetch_message(message_id),
         true <- message.conversation_id == conversation.id,
         :ok <- authorize_message_delete(user, conversation, message) do
      changeset = Ecto.Changeset.change(message, deleted_at: DateTime.utc_now())

      result =
        update_with_event(changeset, "message.deleted", fn deleted_message ->
          event_attrs(
            deleted_message.workspace_id,
            user.id,
            "message",
            deleted_message.id,
            %{
              "message" => serialize_message(deleted_message),
              "thread" => thread_summary_for_conversation(conversation)
            }
          )
        end)

      if match?({:ok, _}, result) do
        Backend.Events.after_commit(fn ->
          Backend.Search.delete_message(message.workspace_id, message.id)
        end)

        if (message.attachments || []) != [] do
          Backend.Functions.Cache.bump!(message.workspace_id)
        end
      end

      result
    else
      false -> {:error, :not_found}
      other -> other
    end
  end

  def list_messages(user, conversation_id, opts \\ []) do
    limit = page_limit(opts)

    with {:ok, conversation} <- fetch_conversation(conversation_id),
         :ok <- authorize_conversation(user, :view, conversation) do
      messages =
        Repo.all(
          from message in shown_messages(conversation.id),
            order_by: [desc: message.inserted_at, desc: message.id],
            limit: ^limit,
            preload: [:author, mentions: :user]
        )
        |> Enum.reverse()
        |> attach_details(user)

      {:ok, messages}
    end
  end

  def list_latest_messages_page(user, conversation_id, opts \\ []) do
    limit = page_limit(opts)

    with {:ok, conversation} <- fetch_conversation(conversation_id),
         :ok <- authorize_conversation(user, :view, conversation) do
      fetched =
        Repo.all(
          from message in shown_messages(conversation.id),
            order_by: [desc: message.inserted_at, desc: message.id],
            limit: ^(limit + 1),
            preload: [:author, mentions: :user]
        )

      messages =
        fetched
        |> Enum.take(limit)
        |> Enum.reverse()
        |> attach_details(user)

      {:ok, %{messages: messages, hasOlder: length(fetched) > limit, hasNewer: false}}
    end
  end

  def list_messages_before(user, conversation_id, before_message_id, opts \\ []) do
    limit = page_limit(opts)

    with {:ok, conversation} <- fetch_conversation(conversation_id),
         {:ok, cursor} <- fetch_message(before_message_id),
         true <- cursor.conversation_id == conversation.id,
         :ok <- authorize_conversation(user, :view, conversation) do
      fetched =
        Repo.all(
          from message in shown_messages(conversation.id),
            where:
              message.inserted_at < ^cursor.inserted_at or
                (message.inserted_at == ^cursor.inserted_at and message.id < ^cursor.id),
            order_by: [desc: message.inserted_at, desc: message.id],
            limit: ^(limit + 1),
            preload: [:author, mentions: :user]
        )

      messages =
        fetched
        |> Enum.take(limit)
        |> Enum.reverse()
        |> attach_details(user)

      {:ok, %{messages: messages, hasOlder: length(fetched) > limit, hasNewer: true}}
    else
      false -> {:error, :not_found}
      other -> other
    end
  end

  def list_messages_after(user, conversation_id, after_message_id, opts \\ []) do
    limit = page_limit(opts)

    with {:ok, conversation} <- fetch_conversation(conversation_id),
         {:ok, cursor} <- fetch_message(after_message_id),
         true <- cursor.conversation_id == conversation.id,
         :ok <- authorize_conversation(user, :view, conversation) do
      fetched =
        Repo.all(
          from message in shown_messages(conversation.id),
            where:
              message.inserted_at > ^cursor.inserted_at or
                (message.inserted_at == ^cursor.inserted_at and message.id > ^cursor.id),
            order_by: [asc: message.inserted_at, asc: message.id],
            limit: ^(limit + 1),
            preload: [:author, mentions: :user]
        )

      messages =
        fetched
        |> Enum.take(limit)
        |> attach_details(user)

      {:ok, %{messages: messages, hasOlder: true, hasNewer: length(fetched) > limit}}
    else
      false -> {:error, :not_found}
      other -> other
    end
  end

  def list_messages_around(user, conversation_id, message_id, opts \\ []) do
    before_limit = opts |> Keyword.get(:before_limit, 25) |> min(50)
    after_limit = opts |> Keyword.get(:after_limit, 25) |> min(50)

    with {:ok, conversation} <- fetch_conversation(conversation_id),
         {:ok, target} <- fetch_message(message_id),
         true <- target.conversation_id == conversation.id,
         true <- is_nil(target.deleted_at),
         :ok <- authorize_conversation(user, :view, conversation) do
      fetched_before =
        Repo.all(
          from message in shown_messages(conversation.id),
            where:
              message.inserted_at < ^target.inserted_at or
                (message.inserted_at == ^target.inserted_at and message.id < ^target.id),
            order_by: [desc: message.inserted_at, desc: message.id],
            limit: ^(before_limit + 1),
            preload: [:author, mentions: :user]
        )

      before_messages =
        fetched_before
        |> Enum.take(before_limit)
        |> Enum.reverse()

      fetched_after =
        Repo.all(
          from message in shown_messages(conversation.id),
            where:
              message.inserted_at > ^target.inserted_at or
                (message.inserted_at == ^target.inserted_at and message.id > ^target.id),
            order_by: [asc: message.inserted_at, asc: message.id],
            limit: ^(after_limit + 1),
            preload: [:author, mentions: :user]
        )

      after_messages = Enum.take(fetched_after, after_limit)

      messages =
        (before_messages ++ [target] ++ after_messages)
        |> attach_details(user)

      {:ok,
       %{
         messages: messages,
         hasOlder: length(fetched_before) > before_limit,
         hasNewer: length(fetched_after) > after_limit
       }}
    else
      false -> {:error, :not_found}
      other -> other
    end
  end

  def read_summary(user, conversation_id) do
    with {:ok, conversation} <- fetch_conversation(conversation_id),
         :ok <- authorize_conversation(user, :view, conversation) do
      read_state = Repo.get_by(ReadState, conversation_id: conversation.id, user_id: user.id)
      last_read_at = read_state && read_state.last_read_at

      unread_base_query =
        from message in Message,
          where:
            message.conversation_id == ^conversation.id and is_nil(message.deleted_at) and
              message.author_id != ^user.id

      unread_base_query =
        if last_read_at do
          from message in unread_base_query, where: message.inserted_at > ^last_read_at
        else
          unread_base_query
        end

      first_unread =
        Repo.one(
          from message in unread_base_query,
            order_by: [asc: message.inserted_at, asc: message.id],
            select: message.id,
            limit: 1
        )

      unread_count =
        Repo.one(
          from message in unread_base_query,
            select: count(message.id)
        )

      {:ok,
       %{
         lastReadMessageId: read_state && read_state.last_read_message_id,
         lastReadAt: last_read_at,
         firstUnreadMessageId: first_unread,
         unreadCount: unread_count
       }}
    end
  end

  # Unread messages per channel the user can view, leaving out channels with none. Threads have no
  # place in the sidebar, and opening a channel doesn't read its threads, so they don't count.
  @doc """
  Unread messages per channel the user can see. With `through`, only those whose
  `message.created` event is numbered up to it: the client counts the events after it.
  """
  def unread_counts(user, workspace_id, through \\ nil) do
    counted =
      if through do
        from message in Message,
          as: :message,
          where:
            not exists(
              from event in Event,
                where:
                  event.subject_type == "message" and
                    event.subject_id == parent_as(:message).id and
                    event.type == "message.created" and
                    (is_nil(event.sequence) or event.sequence > ^through)
            )
      else
        Message
      end

    counts =
      Repo.all(
        from message in counted,
          join: conversation in assoc(message, :conversation),
          left_join: read_state in ReadState,
          on: read_state.conversation_id == conversation.id and read_state.user_id == ^user.id,
          where:
            conversation.workspace_id == ^workspace_id and conversation.kind == "channel" and
              is_nil(message.deleted_at) and message.author_id != ^user.id and
              (is_nil(read_state.last_read_at) or message.inserted_at > read_state.last_read_at),
          group_by: conversation.id,
          select: {conversation, count(message.id)}
      )

    Authz.with_cache(fn ->
      for {conversation, count} <- counts,
          Authz.can_conversation?(user, :view, conversation),
          into: %{},
          do: {conversation.id, count}
    end)
  end

  # When the user last read each channel, for telling whether a deleted message was unread.
  def channel_read_times(user, workspace_id) do
    Repo.all(
      from read_state in ReadState,
        join: conversation in assoc(read_state, :conversation),
        where:
          read_state.user_id == ^user.id and read_state.workspace_id == ^workspace_id and
            conversation.kind == "channel" and not is_nil(read_state.last_read_at),
        select: {read_state.conversation_id, read_state.last_read_at}
    )
    |> Map.new()
  end

  def mark_read(user, conversation_id, message_id) do
    with {:ok, conversation} <- fetch_conversation(conversation_id),
         {:ok, message} <- fetch_message(message_id),
         true <- message.conversation_id == conversation.id,
         :ok <- authorize_conversation(user, :view, conversation) do
      now = DateTime.utc_now()
      read_at = message.inserted_at

      # Only ever forward: another tab can report an older message after this one.
      move_forward =
        from read_state in ReadState,
          where: is_nil(read_state.last_read_at) or read_state.last_read_at < ^read_at,
          update: [
            set: [last_read_message_id: ^message.id, last_read_at: ^read_at, updated_at: ^now]
          ]

      Events.transaction(fn ->
        {moved, _} =
          Repo.insert_all(
            ReadState,
            [
              %{
                id: Ecto.UUID.generate(),
                workspace_id: conversation.workspace_id,
                conversation_id: conversation.id,
                user_id: user.id,
                last_read_message_id: message.id,
                last_read_at: read_at,
                inserted_at: now,
                updated_at: now
              }
            ],
            on_conflict: move_forward,
            conflict_target: [:workspace_id, :conversation_id, :user_id]
          )

        if moved > 0 do
          Events.append!(conversation.workspace_id, "conversation.read",
            actor_id: user.id,
            subject_type: "conversation",
            subject_id: conversation.id,
            data: %{
              "conversationId" => conversation.id,
              "userId" => user.id,
              "lastReadMessageId" => message.id,
              "lastReadAt" => read_at
            }
          )
        end

        Repo.get_by!(ReadState, conversation_id: conversation.id, user_id: user.id)
      end)
    else
      false -> {:error, :not_found}
      other -> other
    end
  end

  def create_thread(user, parent_message_id, _attrs \\ %{}) do
    create_thread_with_event(user, parent_message_id)
    |> discard_event()
  end

  def create_thread_with_event(user, parent_message_id, _attrs \\ %{}) do
    with {:ok, parent_message} <- fetch_message(parent_message_id),
         parent_message <- Repo.preload(parent_message, :conversation),
         {:ok, workspace} <- fetch_workspace(parent_message.workspace_id) do
      case get_thread_for_message(parent_message.id) do
        nil -> insert_thread(user, workspace, parent_message)
        thread -> open_thread(user, parent_message, thread)
      end
    end
  end

  # Reading a thread takes no more than reading its conversation.
  defp open_thread(user, parent_message, thread) do
    with :ok <- authorize_conversation(user, :view, parent_message.conversation) do
      {:ok, {thread, nil}}
    end
  end

  defp insert_thread(user, workspace, parent_message) do
    with :ok <- authorize_conversation(user, :post, parent_message.conversation),
         nil <- parent_message.deleted_at do
      changeset =
        Conversation.system_changeset(%Conversation{}, %{
          workspace_id: workspace.id,
          space_id: parent_message.conversation.space_id,
          kind: "message_thread",
          parent_type: "message",
          parent_id: parent_message.id,
          parent_conversation_id: parent_message.conversation_id,
          parent_message_id: parent_message.id,
          created_by: user.id
        })

      insert_with_event(changeset, "conversation.created", fn thread ->
        event_attrs(thread.workspace_id, user.id, "conversation", thread.id, %{
          "conversation" => serialize_conversation(thread),
          "thread" => thread_summary_for_conversation(thread)
        })
      end)
    else
      %DateTime{} -> {:error, :not_found}
      error -> error
    end
  end

  def get_thread_for_message(message_id) do
    Repo.one(
      from conversation in Conversation,
        where:
          conversation.kind == "message_thread" and conversation.parent_type == "message" and
            conversation.parent_id == ^message_id,
        limit: 1
    )
  end

  def thread_summary_for_message(message_id) do
    case get_thread_for_message(message_id) do
      nil ->
        nil

      thread ->
        %{
          threadId: thread.id,
          parentMessageId: message_id,
          parentConversationId: thread.parent_conversation_id,
          replyCount: reply_count(thread.id)
        }
    end
  end

  def can_read?(user, %Conversation{} = conversation) do
    Authz.can_conversation?(user, :view, conversation)
  end

  def serialize_conversation(%Conversation{} = conversation) do
    %{
      id: conversation.id,
      workspaceId: conversation.workspace_id,
      spaceId: conversation.space_id,
      permissionMode: conversation.permission_mode,
      kind: conversation.kind,
      parentType: conversation.parent_type,
      parentId: conversation.parent_id,
      parentConversationId: conversation.parent_conversation_id,
      parentMessageId: conversation.parent_message_id,
      createdBy: conversation.created_by,
      insertedAt: conversation.inserted_at,
      updatedAt: conversation.updated_at
    }
  end

  def serialize_message(%Message{} = message) do
    deleted = not is_nil(message.deleted_at)

    %{
      id: message.id,
      conversationId: message.conversation_id,
      workspaceId: message.workspace_id,
      authorId: message.author_id,
      author: serialize_message_author(message),
      body: if(deleted, do: "", else: message.body),
      bodyFormat: message.body_format,
      attachments: if(deleted, do: [], else: message.attachments || []),
      editedAt: message.edited_at,
      deletedAt: message.deleted_at,
      threadId: message.thread_id,
      threadReplyCount: message.thread_reply_count || 0,
      threadUnreadCount: message.thread_unread_count || 0,
      threadLastReadAt: message.thread_last_read_at,
      mentions: if(deleted, do: [], else: serialize_mentions(message)),
      reactions: if(deleted, do: [], else: message.reactions),
      insertedAt: message.inserted_at,
      updatedAt: message.updated_at
    }
  end

  defp serialize_message_author(%Message{author: %Ecto.Association.NotLoaded{}}), do: nil
  defp serialize_message_author(%Message{author: nil}), do: nil
  defp serialize_message_author(%Message{author: author}), do: People.serialize(author)

  defp serialize_mentions(%Message{mentions: %Ecto.Association.NotLoaded{}}), do: []

  defp serialize_mentions(%Message{mentions: mentions}) do
    Enum.map(mentions, fn mention ->
      %{
        userId: mention.user_id,
        start: mention.start,
        length: mention.length,
        name: mention.user.name,
        avatar: mention.user.avatar
      }
    end)
  end

  # A conversation's messages, with deleted ones kept only as the way into their live replies.
  # Postgres turns the check into a set it builds once per query: nesting the reply check and
  # keeping to the conversation's threads keeps that set small instead of every live message.
  defp shown_messages(conversation_id) do
    live_reply =
      from reply in Message,
        where: reply.conversation_id == parent_as(:thread).id and is_nil(reply.deleted_at),
        select: 1

    live_replies =
      from thread in Conversation,
        as: :thread,
        where:
          thread.kind == "message_thread" and thread.parent_conversation_id == ^conversation_id and
            thread.parent_id == parent_as(:message).id and exists(live_reply),
        select: 1

    from message in Message,
      as: :message,
      where:
        message.conversation_id == ^conversation_id and
          (is_nil(message.deleted_at) or exists(live_replies))
  end

  defp validate_mentions(user, conversation, attrs) do
    mentions = Map.get(attrs, "mentions") || Map.get(attrs, :mentions) || []
    body = Map.get(attrs, "body") || Map.get(attrs, :body) || ""

    body_length =
      body |> :unicode.characters_to_binary(:utf8, {:utf16, :little}) |> byte_size() |> div(2)

    cond do
      mentions == [] ->
        {:ok, []}

      is_list(mentions) and length(mentions) <= 50 ->
        with {:ok, parsed} <- parse_mentions(mentions, body_length),
             visible <- People.visible_by_ids(user, conversation, Enum.map(parsed, & &1.user_id)),
             visible_ids = MapSet.new(visible, & &1.id),
             true <- Enum.all?(parsed, &MapSet.member?(visible_ids, &1.user_id)) do
          users = Map.new(visible, &{&1.id, &1})

          {:ok,
           parsed
           |> Enum.uniq_by(&{&1.user_id, &1.start})
           |> Enum.reverse()
           |> Enum.map(&Map.put(&1, :user, Map.fetch!(users, &1.user_id)))}
        else
          _ -> {:error, :invalid_mention}
        end

      true ->
        {:error, :invalid_mention}
    end
  end

  defp parse_mentions(mentions, body_length) do
    Enum.reduce_while(mentions, {:ok, []}, fn raw, {:ok, acc} ->
      user_id = Map.get(raw, "userId") || Map.get(raw, :userId) || Map.get(raw, :user_id)
      start = Map.get(raw, "start") || Map.get(raw, :start)
      length = Map.get(raw, "length") || Map.get(raw, :length)

      if is_binary(user_id) && is_integer(start) && start >= 0 && is_integer(length) &&
           length > 0 && start + length <= body_length do
        {:cont, {:ok, [%{user_id: user_id, start: start, length: length} | acc]}}
      else
        {:halt, {:error, :invalid_mention}}
      end
    end)
  end

  @doc """
  Adds `reaction` (`%{"emoji" => "👍"}` or `%{"customEmojiId" => id}`) to the message for `user`;
  the message's reactions after it, and the event when they changed.
  """
  def add_reaction_with_event(user, conversation_id, message_id, reaction) do
    with {:ok, conversation, message} <- reaction_target(conversation_id, message_id),
         :ok <- authorize_conversation(user, :post, conversation),
         {:ok, key} <- parse_reaction(reaction, conversation.workspace_id) do
      change_reactions(user, conversation, message, fn reactions ->
        cond do
          Enum.any?(reactions, &(reaction_key(&1) == key and user.id in &1.userIds)) ->
            :unchanged

          length(reactions) >= @max_reactions and
              not Enum.any?(reactions, &(reaction_key(&1) == key)) ->
            {:error, :too_many_reactions}

          true ->
            {emoji, custom_emoji_id} = key

            Repo.insert_all(MessageReaction, [
              %{
                id: Ecto.UUID.generate(),
                message_id: message.id,
                user_id: user.id,
                emoji: emoji,
                custom_emoji_id: custom_emoji_id,
                inserted_at: DateTime.utc_now()
              }
            ])

            :changed
        end
      end)
    end
  end

  @doc "Takes `user`'s `reaction` off the message, as `add_reaction_with_event/4` answers."
  def remove_reaction_with_event(user, conversation_id, message_id, reaction) do
    with {:ok, conversation, message} <- reaction_target(conversation_id, message_id),
         :ok <- authorize_conversation(user, :view, conversation),
         {:ok, {emoji, custom_emoji_id}} <- parse_reaction(reaction, nil) do
      change_reactions(user, conversation, message, fn _reactions ->
        query =
          from reaction in MessageReaction,
            where: reaction.message_id == ^message.id and reaction.user_id == ^user.id

        query =
          if emoji,
            do: where(query, [reaction], reaction.emoji == ^emoji),
            else: where(query, [reaction], reaction.custom_emoji_id == ^custom_emoji_id)

        case Repo.delete_all(query) do
          {0, _} -> :unchanged
          _ -> :changed
        end
      end)
    end
  end

  defp reaction_target(conversation_id, message_id) do
    with {:ok, conversation} <- fetch_conversation(conversation_id),
         %Message{} = message <- Repo.get(Message, message_id),
         true <- message.conversation_id == conversation.id and is_nil(message.deleted_at) do
      {:ok, conversation, message}
    else
      {:error, _} = error -> error
      _ -> {:error, :not_found}
    end
  end

  # A Unicode emoji, or a custom emoji of the workspace (any id, to take one off).
  defp parse_reaction(%{"emoji" => emoji}, _workspace_id) when is_binary(emoji) do
    if byte_size(emoji) <= 64 and length(String.graphemes(emoji)) == 1 and
         Regex.match?(@emoji, emoji),
       do: {:ok, {emoji, nil}},
       else: {:error, :invalid_reaction}
  end

  defp parse_reaction(%{"customEmojiId" => id}, workspace_id) when is_binary(id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         true <-
           is_nil(workspace_id) or
             Repo.exists?(
               from emoji in CustomEmoji,
                 where: emoji.id == ^id and emoji.workspace_id == ^workspace_id
             ) do
      {:ok, {nil, id}}
    else
      _ -> {:error, :invalid_reaction}
    end
  end

  defp parse_reaction(_reaction, _workspace_id), do: {:error, :invalid_reaction}

  defp reaction_key(reaction), do: {reaction.emoji, reaction.customEmojiId}

  # The message is locked, so each event carries every reaction of the changes before it.
  defp change_reactions(user, conversation, message, change) do
    Events.transaction(fn ->
      Repo.one!(from m in Message, where: m.id == ^message.id, lock: "FOR UPDATE", select: m.id)

      case change.(Map.get(reactions_by_message([message.id]), message.id, [])) do
        {:error, reason} ->
          Repo.rollback(reason)

        :unchanged ->
          {Map.get(reactions_by_message([message.id]), message.id, []), nil}

        :changed ->
          reactions = Map.get(reactions_by_message([message.id]), message.id, [])

          event =
            Events.append!(conversation.workspace_id, "message.reactions_changed",
              actor_id: user.id,
              subject_type: "message",
              subject_id: message.id,
              data: %{
                "conversationId" => conversation.id,
                "messageId" => message.id,
                "reactions" => reactions
              }
            )

          {reactions, event}
      end
    end)
  end

  # Each message's reactions, in the order they were first added, with who added them.
  defp reactions_by_message([]), do: %{}

  defp reactions_by_message(message_ids) do
    Repo.all(
      from reaction in MessageReaction,
        join: user in assoc(reaction, :user),
        where: reaction.message_id in ^message_ids,
        order_by: [asc: reaction.inserted_at, asc: reaction.id],
        select:
          {reaction.message_id, reaction.emoji, reaction.custom_emoji_id, user.id, user.name}
    )
    |> Enum.group_by(&elem(&1, 0), &Tuple.delete_at(&1, 0))
    |> Map.new(fn {message_id, rows} -> {message_id, group_reactions(rows)} end)
  end

  # Rows in the order added; one entry per emoji, where it was first added.
  defp group_reactions(rows) do
    keys = rows |> Enum.map(fn {emoji, custom, _, _} -> {emoji, custom} end) |> Enum.uniq()
    by_key = Enum.group_by(rows, fn {emoji, custom, _, _} -> {emoji, custom} end)

    Enum.map(keys, fn {emoji, custom} = key ->
      same = Map.fetch!(by_key, key)

      %{
        emoji: emoji,
        customEmojiId: custom,
        count: length(same),
        userIds: Enum.map(same, &elem(&1, 2)),
        userNames: Enum.map(same, &(elem(&1, 3) || ""))
      }
    end)
  end

  defp attach_details(messages, user) do
    reactions = reactions_by_message(Enum.map(messages, & &1.id))

    messages
    |> attach_thread_summaries(user)
    |> Enum.map(&%{&1 | reactions: Map.get(reactions, &1.id, [])})
  end

  defp attach_thread_summaries([], _user), do: []

  defp attach_thread_summaries(messages, user) do
    message_ids = Enum.map(messages, & &1.id)

    summaries =
      Repo.all(
        from thread in Conversation,
          left_join: reply in Message,
          on: reply.conversation_id == thread.id and is_nil(reply.deleted_at),
          left_join: read_state in ReadState,
          on: read_state.conversation_id == thread.id and read_state.user_id == ^user.id,
          where: thread.kind == "message_thread" and thread.parent_id in ^message_ids,
          group_by: [thread.id, thread.parent_id, read_state.last_read_at],
          select:
            {thread.parent_id,
             %{
               thread_id: thread.id,
               thread_reply_count: count(reply.id),
               thread_unread_count:
                 filter(
                   count(reply.id),
                   reply.author_id != ^user.id and
                     (is_nil(read_state.last_read_at) or
                        reply.inserted_at > read_state.last_read_at)
                 ),
               thread_last_read_at: read_state.last_read_at
             }}
      )
      |> Map.new()

    Enum.map(messages, fn message ->
      case Map.get(summaries, message.id) do
        nil -> message
        summary -> struct!(message, summary)
      end
    end)
  end

  defp reply_count(thread_id) do
    Repo.one(
      from message in Message,
        where: message.conversation_id == ^thread_id and is_nil(message.deleted_at),
        select: count(message.id)
    )
  end

  defp page_limit(opts) do
    opts
    |> Keyword.get(:limit, @default_page_limit)
    |> min(@max_page_limit)
    |> max(1)
  end

  defp fetch_workspace(workspace_id) do
    {:ok, Workspaces.get_workspace!(workspace_id)}
  rescue
    Ecto.NoResultsError -> {:error, :not_found}
  end

  defp fetch_conversation(conversation_id) do
    case Repo.get(Conversation, conversation_id) do
      nil -> {:error, :not_found}
      conversation -> {:ok, conversation}
    end
  end

  defp fetch_message(message_id) do
    case Repo.get(Message, message_id) |> Repo.preload([:author, mentions: :user]) do
      nil -> {:error, :not_found}
      message -> {:ok, message}
    end
  end

  defp authorize_space(user, capability, space) do
    if Authz.can?(user, capability, space), do: :ok, else: {:error, :forbidden}
  end

  defp authorize_conversation(user, capability, conversation) do
    if Authz.can_conversation?(user, capability, conversation),
      do: :ok,
      else: {:error, :forbidden}
  end

  defp authorize_message_delete(user, conversation, message) do
    capability = if message.author_id == user.id, do: :delete_own_message, else: :manage_messages
    authorize_conversation(user, capability, conversation)
  end

  defp insert_channel(attrs) do
    changeset = Conversation.system_changeset(%Conversation{}, attrs)

    insert_with_event(
      changeset,
      "conversation.created",
      fn conversation ->
        event_attrs(
          conversation.workspace_id,
          conversation.created_by,
          "conversation",
          conversation.id,
          %{"conversation" => serialize_conversation(conversation)}
        )
      end
    )
    |> discard_event()
  end

  defp insert_with_event(changeset, event_type, event_attrs_fun) do
    Events.transaction(fn ->
      case Repo.insert(changeset) do
        {:ok, resource} ->
          event = event_attrs_fun.(resource)
          logged_event = Events.append!(event.workspace_id, event_type, event.attrs)

          {resource, logged_event}

        {:error, changeset} ->
          Repo.rollback(changeset)
      end
    end)
  end

  defp update_with_event(changeset, event_type, event_attrs_fun) do
    Events.transaction(fn ->
      case Repo.update(changeset) do
        {:ok, resource} ->
          event = event_attrs_fun.(resource)
          logged_event = Events.append!(event.workspace_id, event_type, event.attrs)

          {resource, logged_event}

        {:error, changeset} ->
          Repo.rollback(changeset)
      end
    end)
  end

  defp event_attrs(workspace_id, actor_id, subject_type, subject_id, data) do
    %{
      workspace_id: workspace_id,
      attrs: [
        actor_id: actor_id,
        subject_type: subject_type,
        subject_id: subject_id,
        data: data
      ]
    }
  end

  defp thread_summary_for_conversation(conversation),
    do: thread_summary_for_conversation(conversation, &reply_count/1)

  defp thread_summary_for_conversation(%Conversation{kind: "message_thread"} = thread, count) do
    %{
      threadId: thread.id,
      parentMessageId: thread.parent_message_id,
      parentConversationId: thread.parent_conversation_id,
      replyCount: if(count, do: count.(thread.id))
    }
  end

  defp thread_summary_for_conversation(_conversation, _count), do: nil

  defp discard_event({:ok, {resource, _event}}), do: {:ok, resource}
  defp discard_event(error), do: error
end
