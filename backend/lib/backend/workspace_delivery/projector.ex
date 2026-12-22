defmodule Backend.WorkspaceDelivery.Projector do
  import Ecto.Query

  alias Backend.Blocks.Block
  alias Backend.Messages.Conversation
  alias Backend.Operations.{Operation, Transaction}
  alias Backend.{Authz, Blocks, Events, Realtime, Repo}

  # Projection runs in each session, in parallel. What is the same for every session (the
  # conversation and what deciding access to it reads) the dispatcher prepares once per event.
  @conversation_events [
    "conversation.created",
    "message.created",
    "message.deleted",
    "message.reactions_changed"
  ]
  @agent_events ["agent_session.updated", "agent_activity.updated"]
  @notification_events ["notification.created", "notification.updated", "notification.read_all"]

  def prepare(%{type: type} = event) when type in @conversation_events do
    with id when is_binary(id) <- conversation_id(event),
         {%Conversation{} = conversation, resources} <- Authz.conversation_resources(id) do
      # Encoded once: sessions, their resume buffers and the sockets share the binary.
      json = event |> Events.serialize() |> Jason.encode!()

      %{
        conversation: conversation,
        authz: resources,
        serialized: Jason.Fragment.new(json),
        bytes: byte_size(json)
      }
    else
      _ -> %{conversation: nil, authz: %{}}
    end
  end

  # The changed pages, their text updates, and what deciding access to them reads.
  def prepare(%{type: "transaction.committed"} = event) do
    page_ids =
      if Map.get(event.data, "contentChanged", true),
        do: Blocks.containing_page_ids(event.workspace_id, Map.get(event.data, "blockIds", [])),
        else: []

    text_updates = if page_ids != [], do: text_updates(event), else: []
    ids = Enum.uniq(page_ids ++ Enum.map(text_updates || [], & &1.blockId))

    blocks =
      if ids == [],
        do: [],
        else:
          Repo.all(from b in Block, where: b.workspace_id == ^event.workspace_id and b.id in ^ids)

    %{
      page_ids: page_ids,
      text_updates: text_updates,
      blocks: blocks,
      authz: Authz.block_resources(blocks)
    }
  end

  # A share's grants change only for whom it is to: they reload their authorization, not every
  # client (`authorization.invalidated`). Others see what changed of the sidebar in its pages.
  def prepare(%{type: "role_binding." <> _} = event) do
    %{notify: notify(event.workspace_id, for(state <- states(event), do: principal(state)))}
  end

  def prepare(%{type: "group.member_" <> _} = event) do
    %{
      notify:
        for(state <- states(event), id = field(state, :userId), id != nil, uniq: true, do: id)
    }
  end

  # The session and its page, read once: who can see it and what they get don't depend on who
  # they are, so it's encoded once too.
  def prepare(%{type: type} = event) when type in @agent_events do
    session_id =
      if type == "agent_session.updated",
        do: event.subject_id,
        else: field(event.data, :sessionId)

    with %Backend.Agents.Session{} = session <- Backend.Agents.get_session(session_id),
         {:ok, data} <- agent_data(event, session) do
      # A team session reaches who sees its page, or, not on a page, who sees the agent.
      team? = session.visibility == "team"
      page = team? && session.page_id && Repo.get(Block, session.page_id)
      agent_page = team? && !session.page_id && Backend.Agents.agent_block(session.agent_id)
      blocks = Enum.filter([page, agent_page], & &1)
      json = Jason.encode!(data)

      %{
        agent_session: session,
        blocks: blocks,
        shared: Backend.Agents.share_user_ids(session),
        authz: if(blocks == [], do: %{}, else: Authz.block_resources(blocks)),
        projected: %{type: type, eventId: event.id, data: Jason.Fragment.new(json)},
        bytes: byte_size(json) + 128
      }
    else
      _ -> %{agent_session: nil, authz: %{}}
    end
  end

  # An agent came online, went offline or changed: those who can view its page hear of it.
  def prepare(%{type: "agent.updated"} = event) do
    case Backend.Agents.get_agent(event.workspace_id, event.subject_id) do
      {:ok, agent} ->
        json = Jason.encode!(%{agent: Backend.Agents.serialize_agent(agent)})

        %{
          agent_block: agent.block,
          authz: Authz.block_resources([agent.block]),
          projected: %{type: event.type, eventId: event.id, data: Jason.Fragment.new(json)},
          bytes: byte_size(json) + 128
        }

      _ ->
        %{}
    end
  end

  def prepare(_event), do: %{}

  defp agent_data(%{type: "agent_session.updated"} = event, session) do
    data = %{session: Backend.Agents.serialize_session(session)}

    {:ok,
     if(field(event.data, :sharingChanged), do: Map.put(data, :sharingChanged, true), else: data)}
  end

  defp agent_data(event, session) do
    case Repo.get(Backend.Agents.Activity, event.subject_id) do
      nil ->
        :error

      activity ->
        {:ok, %{sessionId: session.id, activity: Backend.Agents.serialize_activity(activity)}}
    end
  end

  defp states(event),
    do: for(key <- ["before", "after"], is_map(event.data[key]), do: event.data[key])

  # Events read back from the log have string keys, those in memory atom keys.
  defp field(state, key), do: Map.get(state, key) || Map.get(state, Atom.to_string(key))

  defp principal(state), do: {field(state, :principalType), field(state, :principalId)}

  defp notify(workspace_id, principals) do
    Enum.reduce_while(principals, [], fn
      {"user", id}, ids ->
        {:cont, [id | ids]}

      {"group", id}, ids ->
        members =
          Repo.all(
            from m in Backend.Permissions.GroupMembership,
              where: m.workspace_id == ^workspace_id and m.group_id == ^id,
              select: m.user_id
          )

        {:cont, members ++ ids}

      _principal, _ids ->
        {:halt, :all}
    end)
    |> case do
      :all -> :all
      ids -> Enum.uniq(ids)
    end
  end

  @doc """
  What every recipient of `event` gets, when it doesn't depend on who they are: `{projected,
  bytes}` for conversation events, the size what the buffer counts. `nil` otherwise.
  """
  def shared_projection(%{type: type} = event, %{serialized: serialized, bytes: bytes})
      when type in @conversation_events,
      do: {%{type: type, eventId: event.id, data: %{event: serialized}}, bytes + 128}

  def shared_projection(%{type: type}, %{projected: projected, bytes: bytes})
      when type in @agent_events,
      do: {projected, bytes}

  def shared_projection(%{type: "agent.updated"}, %{projected: projected, bytes: bytes}),
    do: {projected, bytes}

  def shared_projection(_event, _prepared), do: nil

  @doc """
  What a session needs of `prepared` once the dispatcher decided what its user can see
  (`visible`): not what deciding read.
  """
  def for_session(prepared, visible) do
    prepared |> Map.drop([:authz, :blocks]) |> Map.put(:visible, visible)
  end

  @doc """
  Whom `event` can be for: `:all` online users, `{:users, ids}`, `{:conversation,
  conversation}` for those who can see it, or `{:blocks, blocks, page_ids, user_ids}` for
  those who can see one of the pages (`Backend.WorkspaceDelivery.Audience`).
  """
  def audience(%{type: type}, prepared) when type in @conversation_events,
    do: {:conversation, Map.get(prepared, :conversation)}

  def audience(%{type: type, data: data}, _prepared) when type in @notification_events do
    case field(data, :recipientId) do
      id when is_binary(id) -> {:users, [id]}
      _ -> {:users, []}
    end
  end

  def audience(%{type: "conversation.read", actor_id: actor_id}, _prepared),
    do: {:users, [actor_id]}

  # Those who can see a changed page; the actor also for their own sections.
  def audience(%{type: "transaction.committed"} = event, prepared) do
    actor = if Map.get(event.data, "sectionsChanged", false), do: [event.actor_id], else: []
    {:blocks, prepared.blocks, prepared.page_ids, Enum.reject(actor, &is_nil/1)}
  end

  # Who started the session, whom it's shared with, and those who can see its page or, for a team
  # session, the agent's page (`Backend.Agents.visible?/2` decides).
  def audience(%{type: type}, prepared) when type in @agent_events do
    case prepared do
      %{agent_session: nil} ->
        {:users, []}

      %{agent_session: session, blocks: [], shared: shared} ->
        {:users, [session.started_by | shared]}

      %{agent_session: session, blocks: blocks, shared: shared} ->
        {:blocks, blocks, Enum.map(blocks, & &1.id), [session.started_by | shared]}
    end
  end

  def audience(%{type: "agent.updated"}, %{agent_block: block}),
    do: {:blocks, [block], [block.id], []}

  def audience(%{type: "agent.updated"}, _prepared), do: {:users, []}

  def audience(_event, %{notify: user_ids}) when is_list(user_ids), do: {:users, user_ids}
  def audience(_event, _prepared), do: :all

  def project(event, user) do
    context = prepare(event)

    {projection, _user_cache} =
      Authz.with_user_cache(Map.get(context, :authz, %{}), fn -> project(event, user, context) end)

    projection
  end

  # Sessions call this with the dispatcher's answers and their own already in the cache.
  def project(event, user, context) do
    Authz.with_cache(fn -> project_event(event, user, context) end)
  end

  defp project_event(event, user, context) do
    cond do
      Events.authorization_event?(event.type) ->
        {:deliver,
         %{
           type: "authorization.invalidated",
           eventId: event.id,
           data: %{}
         }}

      event.type in @conversation_events ->
        project_conversation_event(event, user, context)

      event.type in @notification_events ->
        if field(event.data, :recipientId) == user.id do
          {:deliver,
           %{
             type: event.type,
             eventId: event.id,
             data: event.data
           }}
        else
          :skip
        end

      event.type == "conversation.read" and event.actor_id == user.id ->
        {:deliver,
         %{
           type: event.type,
           eventId: event.id,
           data: %{event: Events.serialize(event)}
         }}

      event.type == "transaction.committed" ->
        project_transaction(event, user, context)

      event.type in @agent_events ->
        project_agent_event(user, context)

      event.type == "agent.updated" and is_map_key(context, :projected) ->
        {:deliver, context.projected}

      true ->
        :skip
    end
  end

  # `visible` when the dispatcher sent it only to those who can see it.
  defp project_agent_event(user, %{agent_session: session, projected: projected} = context) do
    if Map.get(context, :visible) == true or Backend.Agents.visible?(user, session),
      do: {:deliver, projected},
      else: :skip
  end

  defp project_agent_event(_user, _context), do: :skip

  # `visible` when the dispatcher sent it only to those who can see it.
  defp project_conversation_event(event, user, %{conversation: conversation} = context) do
    if conversation &&
         (Map.get(context, :visible) == true or Authz.can_conversation?(user, :view, conversation)) do
      {:deliver,
       %{
         type: event.type,
         eventId: event.id,
         data: %{event: Map.get_lazy(context, :serialized, fn -> Events.serialize(event) end)}
       }}
    else
      :skip
    end
  end

  defp project_transaction(event, user, context) do
    visible? = visible_fun(user, context)
    page_ids = Enum.filter(context.page_ids, visible?)

    # Only the user's own sections: their other devices show them too.
    sections_changed = Map.get(event.data, "sectionsChanged", false) and event.actor_id == user.id

    if page_ids == [] and not sections_changed do
      :skip
    else
      text_updates =
        cond do
          page_ids == [] -> []
          is_nil(context.text_updates) -> nil
          true -> Enum.filter(context.text_updates, &visible?.(&1.blockId))
        end

      {:deliver,
       %{
         type: "page.changed",
         eventId: event.id,
         data: %{
           pageIds: page_ids,
           actorId: event.actor_id,
           clientTransactionId: Map.get(event.data, "clientTransactionId"),
           sectionsChanged: sections_changed,
           textOnly: Map.get(event.data, "textOnly", false),
           textUpdates: text_updates
         }
       }}
    end
  end

  # Decided by the dispatcher, or here from what was prepared.
  defp visible_fun(_user, %{visible: %MapSet{} = visible}), do: &MapSet.member?(visible, &1)

  defp visible_fun(user, %{blocks: blocks}) do
    blocks = Map.new(blocks, &{&1.id, &1})

    fn id ->
      case Map.fetch(blocks, id) do
        {:ok, block} -> Authz.can?(user, :view, block)
        :error -> false
      end
    end
  end

  # Read from the transaction's operations so the event log doesn't store the updates twice. A
  # transaction trimmed from the log has none left; `nil` makes the client sync instead.
  defp text_updates(%{data: %{"transactionId" => transaction_id}})
       when is_binary(transaction_id) do
    if Repo.exists?(from t in Transaction, where: t.id == ^transaction_id) do
      Repo.all(
        from operation in Operation,
          where:
            operation.transaction_id == ^transaction_id and operation.command == "textUpdate",
          order_by: operation.index
      )
      |> Realtime.text_updates()
    end
  end

  defp text_updates(_event), do: []

  defp conversation_id(%{type: "conversation.created", data: data}),
    do: get_in_string(data, ["conversation", "id"])

  defp conversation_id(%{type: "message.reactions_changed", data: data}),
    do: get_in_string(data, ["conversationId"])

  defp conversation_id(%{data: data}),
    do: get_in_string(data, ["message", "conversationId"])

  defp get_in_string(data, keys) do
    Enum.reduce_while(keys, data, fn key, value ->
      if is_map(value) do
        {:cont, Map.get(value, key) || Map.get(value, safe_atom(key))}
      else
        {:halt, nil}
      end
    end)
  end

  defp safe_atom(key) do
    String.to_existing_atom(key)
  rescue
    ArgumentError -> nil
  end
end
