defmodule Backend.Notifications.Triggers do
  @moduledoc """
  Domain hooks that create inbox notifications (and enqueue smart push) after committed actions:
  - Message mentions & thread replies (`Backend.Messages`)
  - Page mentions, table person assignments, and date reminder syncing (`Backend.Operations`)
  - Offline conflict branches & recovery pages (`Backend.Branches`)
  - Explicit resource shares (`Backend.Permissions`)
  - Agent session completion / failure / needs-input (`Backend.Agents`)
  """

  import Ecto.Query
  require Logger

  alias Backend.Accounts.WorkspaceUser
  alias Backend.Agents.{Activity, Session}
  alias Backend.Authz
  alias Backend.Blocks
  alias Backend.Blocks.Block
  alias Backend.Messages.{Conversation, Message}
  alias Backend.Notifications
  alias Backend.Permissions.{GroupMembership, Role, RoleBinding}
  alias Backend.Repo
  alias Backend.Tables.{Field, Row}

  # -- Messages: mentions & thread replies -------------------------------------

  def on_message_created(%Message{} = message, %WorkspaceUser{} = author, %Conversation{} = conversation) do
    mentioned_ids =
      (message.mentions || [])
      |> Enum.map(& &1.user_id)
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()

    is_thread_reply? = conversation.kind == "message_thread" and is_binary(conversation.parent_message_id)

    if mentioned_ids == [] and not is_thread_reply? do
      :ok
    else
      do_on_message_created(message, author, conversation, mentioned_ids, is_thread_reply?)
    end
  rescue
    error ->
      Logger.warning("Notification trigger on_message_created failed: #{inspect(error)}")
      :ok
  end

  defp do_on_message_created(message, author, conversation, mentioned_ids, is_thread_reply?) do
    snippet = truncate(message.body || "", 180)
    actor_name = author.name || author.email || "Someone"
    conv_label = conversation_label(conversation)
    target_url = message_target_url(conversation, message.id)

    # 1. Explicit @mentions in the message
    if mentioned_ids != [] do
      Notifications.notify_many(mentioned_ids, %{
        workspace_id: message.workspace_id,
        actor_id: author.id,
        kind: "message_mention",
        resource_type: "message",
        resource_id: message.id,
        target_url: target_url,
        title: "#{actor_name} mentioned you in #{conv_label}",
        body: snippet,
        metadata: %{
          "conversationId" => conversation.id,
          "messageId" => message.id,
          "parentConversationId" => conversation.parent_conversation_id,
          "rootMessageId" => conversation.parent_message_id
        },
        dedupe_key: "msg-mention:#{message.id}"
      })
    end

    # 2. Thread replies -> notify root message author + prior thread participants (excluding
    #    anyone already notified by an explicit mention in this same message).
    if is_thread_reply? do
      root_author_id =
        Repo.one(
          from m in Message,
            where: m.id == ^conversation.parent_message_id,
            select: m.author_id
        )

      participant_ids =
        Repo.all(
          from m in Message,
            where:
              m.conversation_id == ^conversation.id and
                m.id != ^message.id and
                is_nil(m.deleted_at),
            distinct: m.author_id,
            select: m.author_id
        )

      mentioned_set = MapSet.new(mentioned_ids)

      reply_recipients =
        [root_author_id | participant_ids]
        |> Enum.filter(&is_binary/1)
        |> Enum.uniq()
        |> Enum.reject(&MapSet.member?(mentioned_set, &1))

      if reply_recipients != [] do
        Notifications.notify_many(reply_recipients, %{
          workspace_id: message.workspace_id,
          actor_id: author.id,
          kind: "thread_reply",
          resource_type: "message",
          resource_id: message.id,
          target_url: target_url,
          title: "#{actor_name} replied in a thread in #{conv_label}",
          body: snippet,
          metadata: %{
            "conversationId" => conversation.id,
            "messageId" => message.id,
            "parentConversationId" => conversation.parent_conversation_id,
            "rootMessageId" => conversation.parent_message_id
          },
          dedupe_key: "thread-reply:#{message.id}"
        })
      end
    end

    :ok
  end

  # -- Operations: page mentions, task assignments, date reminder sync ---------

  @doc """
  Snapshots relevant before-state inside the operations transaction before ops are applied:
  - `textUpdate` block user mentions (so we only notify newly added `@mentions`)
  - `setTableCell` `person` cells (so we only notify newly assigned people)
  """
  def snapshot_operations(workspace_id, transactions) do
    ops = Enum.flat_map(transactions, &(Map.get(&1, "operations") || []))

    text_block_ids =
      ops
      |> Enum.filter(&(Map.get(&1, "command") == "textUpdate"))
      |> Enum.map(&get_in(&1, ["pointer", "id"]))
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()

    created_text_block_ids =
      ops
      |> Enum.filter(&(Map.get(&1, "command") == "set"))
      |> Enum.map(&get_in(&1, ["pointer", "id"]))
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()

    cell_ops =
      ops
      |> Enum.filter(&(Map.get(&1, "command") == "setTableCell"))
      |> Enum.map(fn op ->
        args = Map.get(op, "args") || %{}
        {args["tableId"], args["rowId"], args["fieldId"], args["value"]}
      end)
      |> Enum.filter(fn {t, r, f, _v} -> is_binary(t) and is_binary(r) and is_binary(f) end)

    deleted_rows =
      ops
      |> Enum.filter(&(Map.get(&1, "command") == "deleteTableRow"))
      |> Enum.map(fn op ->
        {get_in(op, ["args", "tableId"]), get_in(op, ["pointer", "id"])}
      end)
      |> Enum.filter(fn {t, r} -> is_binary(t) and is_binary(r) end)
      |> Enum.uniq()

    before_mentions =
      if text_block_ids != [] do
        Repo.all(
          from b in Block,
            where: b.workspace_id == ^workspace_id and b.id in ^text_block_ids,
            select: {b.id, b.text_spans}
        )
        |> Map.new(fn {id, spans} -> {id, extract_mentioned_user_ids(spans)} end)
      else
        %{}
      end

    field_ids = cell_ops |> Enum.map(&elem(&1, 2)) |> Enum.uniq()

    field_types =
      if field_ids != [] do
        Repo.all(
          from f in Field,
            where: f.workspace_id == ^workspace_id and f.id in ^field_ids,
            select: {f.id, {f.type, f.name}}
        )
        |> Map.new()
      else
        %{}
      end

    person_ops =
      Enum.filter(cell_ops, fn {_t, _r, f, _v} ->
        match?({:person, _}, Map.get(field_types, f))
      end)

    datetime_ops =
      Enum.filter(cell_ops, fn {_t, _r, f, _v} ->
        match?({:datetime, _}, Map.get(field_types, f))
      end)

    person_row_ids = person_ops |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

    before_person_cells =
      if person_row_ids != [] do
        Repo.all(
          from r in Row,
            where: r.workspace_id == ^workspace_id and r.id in ^person_row_ids,
            select: {r.id, r.cell_values}
        )
        |> Map.new()
      else
        %{}
      end

    %{
      text_block_ids: Enum.uniq(text_block_ids ++ created_text_block_ids),
      before_mentions: before_mentions,
      person_ops: person_ops,
      before_person_cells: before_person_cells,
      datetime_ops: datetime_ops,
      deleted_rows: deleted_rows,
      field_types: field_types
    }
  end

  @doc """
  Computes newly added page mentions, newly assigned people, and datetime reminder updates
  at the end of the operations transaction (before commit) so `on_operations_committed/3` can
  fire them cleanly in `Events.after_commit`.
  """
  def diff_operations(workspace_id, snapshot) do
    mention_events =
      if snapshot.text_block_ids != [] do
        blocks =
          Repo.all(
            from b in Block,
              where: b.workspace_id == ^workspace_id and b.id in ^snapshot.text_block_ids and b.alive == true
          )

        Enum.flat_map(blocks, fn block ->
          before_ids = Map.get(snapshot.before_mentions, block.id, MapSet.new())
          after_ids = extract_mentioned_user_ids(block.text_spans)
          added = MapSet.difference(after_ids, before_ids) |> MapSet.to_list()

          if added == [] do
            []
          else
            [%{block: block, added_user_ids: added}]
          end
        end)
      else
        []
      end

    person_assignments =
      if snapshot.person_ops != [] do
        row_ids = snapshot.person_ops |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

        after_rows =
          Repo.all(
            from r in Row,
              where: r.workspace_id == ^workspace_id and r.id in ^row_ids and r.alive == true
          )
          |> Map.new(&{&1.id, &1})

        snapshot.person_ops
        |> Enum.map(fn {table_id, row_id, field_id, _val} -> {table_id, row_id, field_id} end)
        |> Enum.uniq()
        |> Enum.flat_map(fn {table_id, row_id, field_id} ->
          case Map.get(after_rows, row_id) do
            nil ->
              []

            row ->
              before_val = snapshot.before_person_cells |> Map.get(row_id, %{}) |> Map.get(field_id)
              after_val = Map.get(row.cell_values || %{}, field_id)
              added = person_ids_from_value(after_val) -- person_ids_from_value(before_val)

              if added == [] do
                []
              else
                {_, field_name} = Map.get(snapshot.field_types, field_id, {:person, "Assignee"})
                [%{table_id: table_id, row: row, field_id: field_id, field_name: field_name, added_user_ids: Enum.uniq(added)}]
              end
          end
        end)
      else
        []
      end

    # What the cells hold now: an edit that conflicted with another one wasn't written.
    datetime_changes =
      if snapshot.datetime_ops != [] do
        row_ids = snapshot.datetime_ops |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

        values =
          Repo.all(
            from r in Row,
              where: r.workspace_id == ^workspace_id and r.id in ^row_ids and r.alive == true,
              select: {r.id, r.cell_values}
          )
          |> Map.new()

        snapshot.datetime_ops
        |> Enum.map(fn {table_id, row_id, field_id, _value} -> {table_id, row_id, field_id} end)
        |> Enum.uniq()
        |> Enum.map(fn {_table_id, row_id, field_id} = cell ->
          {cell, (values[row_id] || %{})[field_id]}
        end)
      else
        []
      end

    %{
      mention_events: mention_events,
      person_assignments: person_assignments,
      datetime_changes: datetime_changes,
      deleted_rows: snapshot.deleted_rows
    }
  end

  def on_operations_committed(
        _workspace_id,
        _actor_id,
        %{
          mention_events: [],
          person_assignments: [],
          datetime_changes: [],
          deleted_rows: []
        }
      ),
      do: :ok

  def on_operations_committed(workspace_id, actor_id, diff) do
    actor = Repo.get_by(WorkspaceUser, id: actor_id, workspace_id: workspace_id)
    actor_name = (actor && (actor.name || actor.email)) || "Someone"

    # 1. Sync date reminders for modified datetime cells & deleted rows. An import changes
    # thousands of cells, few of them with a reminder.
    reminded =
      Notifications.cells_with_date_reminders(
        workspace_id,
        Enum.map(diff.datetime_changes, &elem(&1, 0))
      )

    for {{table_id, row_id, field_id} = cell, value} <- diff.datetime_changes,
        MapSet.member?(reminded, cell) do
      epoch_ms = if is_integer(value), do: value, else: nil
      Notifications.sync_date_reminders_for_cell(workspace_id, table_id, row_id, field_id, epoch_ms)
    end

    Notifications.cancel_date_reminders_for_rows(workspace_id, diff.deleted_rows)

    # 2. Page mentions
    Enum.each(diff.mention_events, fn %{block: block, added_user_ids: added_user_ids} ->
      page = resolve_containing_page(workspace_id, block)

      if page && page.alive do
        page_title = page_title_or_default(page)
        snippet = truncate(Notifications.extract_block_text(block), 180)

        viewable_recipients = filter_viewable_block_recipients(workspace_id, page, added_user_ids)

        if viewable_recipients != [] do
          Notifications.notify_many(viewable_recipients, %{
            workspace_id: workspace_id,
            actor_id: actor_id,
            kind: "page_mention",
            resource_type: "page",
            resource_id: page.id,
            target_url: "/p/#{page.id}",
            title: "#{actor_name} mentioned you in #{page_title}",
            body: snippet,
            metadata: %{
              "pageId" => page.id,
              "blockId" => block.id
            }
          })
        end
      end
    end)

    # 3. Table person assignments (tasks / rows)
    Enum.each(diff.person_assignments, fn %{
                                            table_id: table_id,
                                            row: row,
                                            field_id: field_id,
                                            field_name: field_name,
                                            added_user_ids: added_user_ids
                                          } ->
      case Repo.get_by(Block, id: table_id, workspace_id: workspace_id) do
        %Block{alive: true} = table ->
          viewable_recipients = filter_viewable_block_recipients(workspace_id, table, added_user_ids)

          if viewable_recipients != [] do
            row_title =
              case String.trim(row.title || "") do
                "" -> "Untitled item"
                t -> t
              end

            table_title = page_title_or_default(table, "a table")

            Notifications.notify_many(viewable_recipients, %{
              workspace_id: workspace_id,
              actor_id: actor_id,
              kind: "task_assigned",
              resource_type: "table_row",
              resource_id: row.id,
              target_url: "/p/#{table_id}?row=#{row.id}",
              title: "#{actor_name} assigned you to #{row_title}",
              body: "#{field_name} in #{table_title}",
              metadata: %{
                "tableId" => table_id,
                "rowId" => row.id,
                "fieldId" => field_id
              }
            })
          end

        _ ->
          :ok
      end
    end)

    :ok
  rescue
    error ->
      Logger.warning("Notification trigger on_operations_committed failed: #{inspect(error)}")
      :ok
  end

  # -- Offline conflicts & recovery pages --------------------------------------

  def on_offline_branch_created(%WorkspaceUser{} = user, %Block{} = page, branch) do
    page_title = page_title_or_default(page)

    Notifications.notify(%{
      workspace_id: user.workspace_id,
      recipient_id: user.id,
      actor_id: nil,
      allow_self: true,
      kind: "offline_conflict",
      resource_type: "branch",
      resource_id: page.id,
      target_url: "/p/#{page.id}",
      title: "Offline conflict on #{page_title}",
      body: "Your offline changes were saved to branch \"#{branch.name}\" for review.",
      metadata: %{
        "pageId" => page.id,
        "branchId" => branch.id,
        "branchName" => branch.name
      },
      dedupe_key: "offline-branch:#{branch.id}"
    })
  rescue
    error ->
      Logger.warning("Notification trigger on_offline_branch_created failed: #{inspect(error)}")
      :ok
  end

  def on_offline_recovery_created(%WorkspaceUser{} = user, %Block{} = recovery_page) do
    page_title = page_title_or_default(recovery_page, "Recovered offline changes")

    Notifications.notify(%{
      workspace_id: user.workspace_id,
      recipient_id: user.id,
      actor_id: nil,
      allow_self: true,
      kind: "offline_conflict",
      resource_type: "page",
      resource_id: recovery_page.id,
      target_url: "/p/#{recovery_page.id}",
      title: "Offline edits recovered",
      body: "Saved as \"#{page_title}\" in your private space because the original page was removed.",
      metadata: %{
        "pageId" => recovery_page.id
      },
      dedupe_key: "offline-recovery:#{recovery_page.id}"
    })
  rescue
    error ->
      Logger.warning("Notification trigger on_offline_recovery_created failed: #{inspect(error)}")
      :ok
  end

  # -- Explicit resource sharing -----------------------------------------------

  def on_resource_shared(%WorkspaceUser{} = actor, %RoleBinding{scope_type: "resource"} = binding) do
    case Repo.get_by(Block, id: binding.scope_id, workspace_id: binding.workspace_id) do
      %Block{alive: true} = block ->
        recipient_ids =
          case binding.principal_type do
            "user" ->
              [binding.principal_id]

            "group" ->
              Repo.all(
                from m in GroupMembership,
                  where:
                    m.workspace_id == ^binding.workspace_id and
                      m.group_id == ^binding.principal_id,
                  select: m.user_id
              )

            _ ->
              []
          end

        if recipient_ids != [] do
          role = Repo.get(Role, binding.role_id)
          role_name = (role && role.name) || "access"
          actor_name = actor.name || actor.email || "Someone"
          resource_title = page_title_or_default(block, "a resource")

          Notifications.notify_many(recipient_ids, %{
            workspace_id: binding.workspace_id,
            actor_id: actor.id,
            kind: "resource_shared",
            resource_type: "page",
            resource_id: block.id,
            target_url: "/p/#{block.id}",
            title: "#{actor_name} shared #{resource_title} with you",
            body: "Granted #{role_name} permission",
            metadata: %{
              "pageId" => block.id,
              "roleId" => binding.role_id,
              "roleName" => role_name,
              "bindingId" => binding.id
            },
            dedupe_key: "share:#{binding.id}"
          })
        end

      _ ->
        :ok
    end
  rescue
    error ->
      Logger.warning("Notification trigger on_resource_shared failed: #{inspect(error)}")
      :ok
  end

  def on_resource_shared(_actor, _binding), do: :ok

  # -- Agent sessions: finished, failed, or waiting for input ------------------

  def on_agent_session_state_changed(%Session{} = session, old_state, new_state)
      when new_state in ["idle", "failed"] and old_state != new_state do
    recipients = agent_session_recipients(session)

    if recipients != [] do
      agent_name = agent_name_for(session)
      title_part = if is_binary(session.title) and session.title != "", do: session.title, else: "Agent session"

      {title, body} =
        case new_state do
          "failed" ->
            {"#{agent_name} failed on #{title_part}", "The agent run stopped with an error."}

          "idle" ->
            {"#{agent_name} finished #{title_part}", "The agent completed its turn and is ready for review."}
        end

      Notifications.notify_many(recipients, %{
        workspace_id: session.workspace_id,
        actor_id: session.agent_id,
        kind: "agent_session",
        resource_type: "agent_session",
        resource_id: session.id,
        target_url: "/agents/s/#{session.id}",
        title: title,
        body: body,
        metadata: %{
          "sessionId" => session.id,
          "agentId" => session.agent_id,
          "state" => new_state,
          "turn" => session.turn
        },
        dedupe_key: "agent-state:#{session.id}:#{session.turn}:#{new_state}"
      })
    end

    :ok
  rescue
    error ->
      Logger.warning("Notification trigger on_agent_session_state_changed failed: #{inspect(error)}")
      :ok
  end

  def on_agent_session_state_changed(_session, _old_state, _new_state), do: :ok

  def on_agent_activity_waiting(%Session{} = session, %Activity{status: "waiting"} = activity) do
    recipients = agent_session_recipients(session)

    if recipients != [] do
      agent_name = agent_name_for(session)
      title_part = if is_binary(session.title) and session.title != "", do: session.title, else: "Agent session"

      Notifications.notify_many(recipients, %{
        workspace_id: session.workspace_id,
        actor_id: session.agent_id,
        kind: "agent_session",
        resource_type: "agent_session",
        resource_id: session.id,
        target_url: "/agents/s/#{session.id}",
        title: "#{agent_name} needs your input on #{title_part}",
        body: "An action or approval is waiting in this agent session.",
        metadata: %{
          "sessionId" => session.id,
          "agentId" => session.agent_id,
          "activityId" => activity.id
        },
        dedupe_key: "agent-wait:#{activity.id}"
      })
    end

    :ok
  rescue
    error ->
      Logger.warning("Notification trigger on_agent_activity_waiting failed: #{inspect(error)}")
      :ok
  end

  def on_agent_activity_waiting(_session, _activity), do: :ok

  # -- Internal helpers --------------------------------------------------------

  def extract_mentioned_user_ids(spans) when is_list(spans) do
    spans
    |> Enum.reduce(MapSet.new(), fn
      %{"attributes" => %{"mention" => %{"kind" => "user", "id" => id}}}, acc
      when is_binary(id) ->
        MapSet.put(acc, id)

      _, acc ->
        acc
    end)
  end

  def extract_mentioned_user_ids(_), do: MapSet.new()

  defp person_ids_from_value(list) when is_list(list), do: Enum.filter(list, &is_binary/1)
  defp person_ids_from_value(id) when is_binary(id) and id != "", do: [id]
  defp person_ids_from_value(_), do: []

  defp resolve_containing_page(_workspace_id, %Block{type: type} = block)
       when type in [:page, :table, :conversation, :agent, :app],
       do: block

  defp resolve_containing_page(workspace_id, %Block{id: id}) do
    case Blocks.containing_page_ids(workspace_id, [id]) do
      [page_id | _] -> Repo.get_by(Block, id: page_id, workspace_id: workspace_id)
      _ -> nil
    end
  end

  defp filter_viewable_block_recipients(workspace_id, %Block{} = block, user_ids) do
    users =
      Repo.all(
        from u in WorkspaceUser,
          where:
            u.workspace_id == ^workspace_id and
              u.id in ^user_ids and
              u.status == "active" and
              u.account_type in ["owner", "member", "guest"]
      )

    Authz.with_cache(fn ->
      users
      |> Enum.filter(&Authz.can?(&1, :view, block))
      |> Enum.map(& &1.id)
    end)
  end

  defp conversation_label(%Conversation{kind: "message_thread", parent_conversation_id: parent_id})
       when is_binary(parent_id) do
    case Repo.get(Conversation, parent_id) do
      %Conversation{} = parent -> conversation_label(parent)
      nil -> "a conversation"
    end
  end

  defp conversation_label(%Conversation{parent_type: "block", parent_id: page_id})
       when is_binary(page_id) do
    case Repo.get(Block, page_id) do
      %Block{} = block -> page_title_or_default(block, "a channel")
      nil -> "a channel"
    end
  end

  defp conversation_label(%Conversation{id: id}) when is_binary(id) do
    case Repo.get(Block, id) do
      %Block{} = block -> page_title_or_default(block, "a channel")
      nil -> "a conversation"
    end
  end

  defp conversation_label(_), do: "a conversation"

  defp message_target_url(
         %Conversation{
           kind: "message_thread",
           parent_conversation_id: parent_id,
           parent_message_id: root_id
         },
         message_id
       )
       when is_binary(parent_id) do
    base = conversation_route(parent_id)
    params = URI.encode_query(%{"message" => root_id || "", "reply" => message_id})
    "#{base}?#{params}"
  end

  defp message_target_url(%Conversation{} = conversation, message_id) do
    base = conversation_route(conversation)
    "#{base}?message=#{URI.encode_www_form(message_id)}"
  end

  defp conversation_route(conv_id) when is_binary(conv_id) do
    case Repo.get(Conversation, conv_id) do
      %Conversation{} = conv -> conversation_route(conv)
      nil -> "/p/#{conv_id}"
    end
  end

  defp conversation_route(%Conversation{parent_type: "block", parent_id: page_id})
       when is_binary(page_id) do
    "/p/#{page_id}"
  end

  defp conversation_route(%Conversation{id: id}), do: "/p/#{id}"

  defp agent_session_recipients(%Session{} = session) do
    shared = Backend.Agents.share_user_ids(session)
    ([session.started_by | shared] |> Enum.filter(&is_binary/1) |> Enum.uniq())
  end

  defp agent_name_for(%Session{agent_id: agent_id, workspace_id: workspace_id}) do
    case Repo.get_by(WorkspaceUser, id: agent_id, workspace_id: workspace_id) do
      %WorkspaceUser{name: name} when is_binary(name) and name != "" -> name
      _ -> "Agent"
    end
  end

  defp page_title_or_default(%Block{} = block, default \\ "Untitled") do
    case Notifications.extract_block_text(block) do
      "" -> default
      title -> title
    end
  end

  defp truncate(str, max) when is_binary(str) do
    str = String.trim(str)
    if String.length(str) > max, do: String.slice(str, 0, max - 1) <> "…", else: str
  end

  defp truncate(_, _), do: ""
end
