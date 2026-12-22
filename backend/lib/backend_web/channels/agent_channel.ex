defmodule BackendWeb.AgentChannel do
  @moduledoc """
  An agent's events and writes. Joining with `after` (the last sequence
  it handled) sends what came after it, then each event as it happens (`event`). The agent
  acknowledges (`ack`), and writes as through the agent API: `activity`, `stream`, `session`.

  While it is joined the agent is online and this socket handles its events; another socket of
  the agent joining replaces it (`replaced`, then it closes).

  The token is checked again each minute, with the connection and the agent: the socket closes
  once it expired or either is gone. The program sends its new token (`token`) as it refreshes.
  """
  use Phoenix.Channel

  alias Backend.Agents
  alias Backend.Agents.{Delivery, OAuth}

  @check_ms 60_000

  @impl true
  def join("agent", payload, socket) do
    agent = socket.assigns.agent

    case Map.get(payload, "after", agent.acked_event_sequence) do
      after_sequence when is_integer(after_sequence) and after_sequence >= 0 ->
        # Subscribed before reading what came before, so nothing falls in between.
        Phoenix.PubSub.subscribe(Backend.PubSub, Delivery.topic(agent.id))
        Phoenix.PubSub.subscribe(Backend.PubSub, Delivery.connection_topic(agent.id))
        connection_id = Delivery.connect(agent.id)
        send(self(), :replay)
        Process.send_after(self(), :check, @check_ms)

        {:ok, %{agentId: agent.id},
         socket
         |> assign(:connection_id, connection_id)
         |> assign(:sent, after_sequence)}

      _ ->
        {:error, %{reason: "invalid_after"}}
    end
  end

  @impl true
  def handle_info(:replay, socket) do
    case Delivery.events_after(socket.assigns.agent.id, socket.assigns.sent) do
      [] ->
        {:noreply, socket}

      events ->
        socket = Enum.reduce(events, socket, &push_event/2)
        send(self(), :replay)
        {:noreply, socket}
    end
  end

  # The next one is sent; after a gap the log has those before it.
  def handle_info({:agent_event, event}, socket) do
    cond do
      event.sequence == socket.assigns.sent + 1 -> {:noreply, push_event(event, socket)}
      event.sequence > socket.assigns.sent -> {:noreply, replay_later(socket)}
      true -> {:noreply, socket}
    end
  end

  # Which socket is the agent's is in its row: two joining at once both hear of the other.
  def handle_info({:agent_replaced, _connection_id}, socket) do
    if Delivery.connected?(socket.assigns.agent.id, socket.assigns.connection_id) do
      {:noreply, socket}
    else
      push(socket, "replaced", %{})
      {:stop, :normal, socket}
    end
  end

  def handle_info(:check, socket) do
    valid? =
      socket.assigns.expires_at > System.system_time(:second) and
        match?({:ok, _}, OAuth.verify_grant(socket.assigns.grant.id))

    if valid? do
      Process.send_after(self(), :check, @check_ms)
      {:noreply, socket}
    else
      send(socket.transport_pid, %Phoenix.Socket.Broadcast{event: "disconnect"})
      {:noreply, socket}
    end
  end

  defp replay_later(socket) do
    send(self(), :replay)
    socket
  end

  defp push_event(event, socket) do
    if event.sequence > socket.assigns.sent do
      push(socket, "event", Delivery.serialize_event(event))
      assign(socket, :sent, event.sequence)
    else
      socket
    end
  end

  @impl true
  # Only what this socket sent can be acknowledged.
  def handle_in("ack", %{"sequence" => sequence}, socket) when is_integer(sequence) do
    Delivery.ack(socket.assigns.agent.id, min(sequence, socket.assigns.sent))
    {:reply, :ok, socket}
  end

  def handle_in("token", %{"token" => token}, socket) do
    case OAuth.verify_access_token(token) do
      {:ok, %{grant: %{id: id}, expires_at: expires_at}} when id == socket.assigns.grant.id ->
        {:reply, :ok, assign(socket, :expires_at, expires_at)}

      _ ->
        {:reply, {:error, %{error: "invalid_token"}}, socket}
    end
  end

  def handle_in(
        "activity",
        %{"sessionId" => session_id, "activity" => %{"id" => id} = activity},
        socket
      ) do
    answer(Agents.put_agent_activity(socket.assigns.agent, session_id, id, activity), socket)
  end

  def handle_in("stream", %{"sessionId" => session_id, "activityId" => id} = payload, socket) do
    answer(Agents.stream_agent_activity(socket.assigns.agent, session_id, id, payload), socket)
  end

  def handle_in("session", %{"sessionId" => session_id} = payload, socket) do
    answer(Agents.update_agent_session(socket.assigns.agent, session_id, payload), socket)
  end

  def handle_in(_event, _payload, socket),
    do: {:reply, {:error, %{error: "unknown_message"}}, socket}

  defp answer(:ok, socket), do: {:reply, :ok, socket}

  defp answer({:ok, %Backend.Agents.Activity{} = activity}, socket),
    do: {:reply, {:ok, %{activity: Agents.serialize_activity(activity)}}, socket}

  defp answer({:ok, %Backend.Agents.Session{} = session}, socket),
    do: {:reply, {:ok, %{session: Agents.serialize_agent_session(session)}}, socket}

  defp answer({:error, reason}, socket) when is_atom(reason),
    do: {:reply, {:error, %{error: Atom.to_string(reason)}}, socket}

  defp answer({:error, _reason}, socket), do: {:reply, {:error, %{error: "invalid"}}, socket}

  @impl true
  def terminate(_reason, socket) do
    if id = socket.assigns[:connection_id],
      do: Delivery.disconnect(socket.assigns.agent.id, id)

    :ok
  end
end
