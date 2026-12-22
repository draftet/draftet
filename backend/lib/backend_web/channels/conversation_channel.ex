defmodule BackendWeb.ConversationChannel do
  use Phoenix.Channel

  alias Backend.{Events, Messages}

  # Requests on one conversation and its snapshot. Its live events come with the workspace
  # channel's (`Backend.WorkspaceDelivery`), which checks access once per event for everyone; the
  # client applies those numbered after `eventCursor` to this snapshot.
  @impl true
  def join("conversation:" <> conversation_id, _payload, socket) do
    user = socket.assigns.current_user

    with conversation when not is_nil(conversation) <- Messages.get_conversation(conversation_id),
         true <- Messages.can_read?(user, conversation),
         event_cursor = Events.latest_sequence(conversation.workspace_id),
         {:ok, message_page} <- Messages.list_latest_messages_page(user, conversation.id),
         {:ok, read_summary} <- Messages.read_summary(user, conversation.id) do
      {:ok,
       %{
         conversation: Messages.serialize_conversation(conversation),
         messagePage: serialize_message_page(message_page),
         readState: read_summary,
         eventCursor: event_cursor
       },
       socket
       |> assign(:conversation_id, conversation.id)
       |> assign(:workspace_id, conversation.workspace_id)}
    else
      _ -> {:error, %{reason: "unauthorized"}}
    end
  end

  @impl true
  def handle_in("message:create", payload, socket) do
    case Messages.create_message_with_event(
           socket.assigns.current_user,
           socket.assigns.conversation_id,
           payload
         ) do
      {:ok, {message, event}} ->
        serialized = Messages.serialize_message(message)
        {:reply, {:ok, %{message: serialized, event: Events.serialize(event)}}, socket}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:reply, {:error, %{errors: errors_on(changeset)}}, socket}

      {:error, reason} ->
        {:reply, {:error, %{reason: reason}}, socket}
    end
  end

  def handle_in("thread:create", %{"messageId" => message_id} = payload, socket) do
    case Messages.create_thread_with_event(socket.assigns.current_user, message_id, payload) do
      {:ok, {thread, event}} ->
        serialized = Messages.serialize_conversation(thread)

        {:reply, {:ok, %{conversation: serialized, event: event && Events.serialize(event)}},
         socket}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:reply, {:error, %{errors: errors_on(changeset)}}, socket}

      {:error, reason} ->
        {:reply, {:error, %{reason: reason}}, socket}
    end
  end

  def handle_in("thread:create", _payload, socket) do
    {:reply, {:error, %{reason: "messageId required"}}, socket}
  end

  def handle_in("message:delete", %{"messageId" => message_id}, socket) do
    case Messages.delete_message_with_event(
           socket.assigns.current_user,
           socket.assigns.conversation_id,
           message_id
         ) do
      {:ok, {message, event}} ->
        serialized = Messages.serialize_message(message)
        {:reply, {:ok, %{message: serialized, event: Events.serialize(event)}}, socket}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:reply, {:error, %{errors: errors_on(changeset)}}, socket}

      {:error, reason} ->
        {:reply, {:error, %{reason: reason}}, socket}
    end
  end

  def handle_in("message:delete", _payload, socket) do
    {:reply, {:error, %{reason: "messageId required"}}, socket}
  end

  def handle_in("reaction:" <> change, %{"messageId" => message_id} = payload, socket)
      when change in ["add", "remove"] do
    reaction = Map.take(payload, ["emoji", "customEmojiId"])

    result =
      if change == "add",
        do:
          Messages.add_reaction_with_event(
            socket.assigns.current_user,
            socket.assigns.conversation_id,
            message_id,
            reaction
          ),
        else:
          Messages.remove_reaction_with_event(
            socket.assigns.current_user,
            socket.assigns.conversation_id,
            message_id,
            reaction
          )

    case result do
      {:ok, {reactions, event}} ->
        {:reply,
         {:ok,
          %{messageId: message_id, reactions: reactions, event: event && Events.serialize(event)}},
         socket}

      {:error, reason} ->
        {:reply, {:error, %{reason: reason}}, socket}
    end
  end

  def handle_in("read:mark", %{"messageId" => message_id}, socket) do
    case Messages.mark_read(
           socket.assigns.current_user,
           socket.assigns.conversation_id,
           message_id
         ) do
      {:ok, _read_state} ->
        {:reply, {:ok, %{messageId: message_id}}, socket}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:reply, {:error, %{errors: errors_on(changeset)}}, socket}

      {:error, reason} ->
        {:reply, {:error, %{reason: reason}}, socket}
    end
  end

  def handle_in("read:mark", _payload, socket) do
    {:reply, {:error, %{reason: "messageId required"}}, socket}
  end

  def handle_in("messages:around", %{"messageId" => message_id}, socket) do
    case Messages.list_messages_around(
           socket.assigns.current_user,
           socket.assigns.conversation_id,
           message_id
         ) do
      {:ok, message_page} ->
        {:reply, {:ok, %{messagePage: serialize_message_page(message_page)}}, socket}

      {:error, reason} ->
        {:reply, {:error, %{reason: reason}}, socket}
    end
  end

  def handle_in("messages:around", _payload, socket) do
    {:reply, {:error, %{reason: "messageId required"}}, socket}
  end

  def handle_in("messages:before", %{"messageId" => message_id}, socket) do
    case Messages.list_messages_before(
           socket.assigns.current_user,
           socket.assigns.conversation_id,
           message_id
         ) do
      {:ok, message_page} ->
        {:reply, {:ok, %{messagePage: serialize_message_page(message_page)}}, socket}

      {:error, reason} ->
        {:reply, {:error, %{reason: reason}}, socket}
    end
  end

  def handle_in("messages:before", _payload, socket) do
    {:reply, {:error, %{reason: "messageId required"}}, socket}
  end

  def handle_in("messages:after", %{"messageId" => message_id}, socket) do
    case Messages.list_messages_after(
           socket.assigns.current_user,
           socket.assigns.conversation_id,
           message_id
         ) do
      {:ok, message_page} ->
        {:reply, {:ok, %{messagePage: serialize_message_page(message_page)}}, socket}

      {:error, reason} ->
        {:reply, {:error, %{reason: reason}}, socket}
    end
  end

  def handle_in("messages:after", _payload, socket) do
    {:reply, {:error, %{reason: "messageId required"}}, socket}
  end

  def handle_in("messages:latest", _payload, socket) do
    case Messages.list_latest_messages_page(
           socket.assigns.current_user,
           socket.assigns.conversation_id
         ) do
      {:ok, message_page} ->
        {:reply, {:ok, %{messagePage: serialize_message_page(message_page)}}, socket}

      {:error, reason} ->
        {:reply, {:error, %{reason: reason}}, socket}
    end
  end

  defp errors_on(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {message, opts} ->
      Regex.replace(~r"%{(\w+)}", message, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end

  defp serialize_message_page(message_page) do
    %{
      messages: Enum.map(message_page.messages, &Messages.serialize_message/1),
      hasOlder: message_page.hasOlder,
      hasNewer: message_page.hasNewer
    }
  end
end
