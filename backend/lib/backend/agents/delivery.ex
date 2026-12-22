defmodule Backend.Agents.Delivery do
  @moduledoc """
  An agent's event log (`Backend.Agents.Event`): what happened that it must act on, numbered per
  agent and kept until it acknowledges it. Its socket (`BackendWeb.AgentChannel`) gets what it
  missed when it joins, then each event once its transaction commits.

  One socket per agent handles its events (`connect/1`): a newer one replaces it. While one is
  open the agent is online.
  """

  import Ecto.Query

  alias Backend.Agents.{Agent, Event}
  alias Backend.{Events, Repo}

  @pending {__MODULE__, :pending}
  @replay_batch 500

  @doc """
  Runs `fun` in a transaction (`Backend.Events.transaction/1`) and, once it commits, sends the
  agent events it appended to their agents' sockets.
  """
  def transaction(fun) do
    outer = Process.get(@pending)
    Process.put(@pending, [])

    try do
      result = Events.transaction(fun)
      appended = Process.get(@pending, [])

      if match?({:ok, _}, result) do
        if outer,
          do: Process.put(@pending, outer ++ appended),
          else: Enum.each(Enum.reverse(appended), &broadcast/1)
      end

      result
    after
      if outer == nil, do: Process.delete(@pending)
    end
  end

  @doc "Appends an event to the agent's log; inside `transaction/1`."
  def append!(agent_id, type, session_id, data) do
    {1, [sequence]} =
      Repo.update_all(
        from(a in Agent, where: a.id == ^agent_id, select: a.last_event_sequence),
        inc: [last_event_sequence: 1]
      )

    event =
      Repo.insert!(%Event{
        agent_id: agent_id,
        sequence: sequence,
        type: type,
        session_id: session_id,
        data: data
      })

    Process.put(@pending, [event | Process.get(@pending, [])])
    event
  end

  defp broadcast(%Event{} = event),
    do: Phoenix.PubSub.broadcast(Backend.PubSub, topic(event.agent_id), {:agent_event, event})

  def topic(agent_id), do: "agent_events:#{agent_id}"

  @doc "The agent's events after `sequence`, oldest first, a batch at a time."
  def events_after(agent_id, sequence) do
    Repo.all(
      from e in Event,
        where: e.agent_id == ^agent_id and e.sequence > ^sequence,
        order_by: e.sequence,
        limit: @replay_batch
    )
  end

  @doc "The agent handled its events up to `sequence`: they are deleted."
  def ack(agent_id, sequence) when is_integer(sequence) do
    Repo.transaction(fn ->
      Repo.update_all(
        from(a in Agent,
          where: a.id == ^agent_id and a.acked_event_sequence < ^sequence
        ),
        set: [acked_event_sequence: sequence]
      )

      Repo.delete_all(from e in Event, where: e.agent_id == ^agent_id and e.sequence <= ^sequence)
    end)

    :ok
  end

  def serialize_event(%Event{} = event) do
    %{
      id: event.id,
      sequence: event.sequence,
      type: event.type,
      sessionId: event.session_id,
      data: event.data
    }
  end

  # Connection

  @doc """
  A socket of the agent opened: it handles the agent's events from now on, the agent's other
  socket is told to close (`{:agent_replaced, id}` on `connection_topic/1`).
  """
  def connect(agent_id) do
    connection_id = Ecto.UUID.generate()

    Events.transaction(fn ->
      agent = Repo.get!(Agent, agent_id)

      agent
      |> Ecto.Changeset.change(connection_id: connection_id, connected_at: DateTime.utc_now())
      |> Repo.update!()

      append_agent_event!(agent)
    end)

    Phoenix.PubSub.broadcast(
      Backend.PubSub,
      connection_topic(agent_id),
      {:agent_replaced, connection_id}
    )

    connection_id
  end

  @doc "Whether `connection_id` is the agent's socket."
  def connected?(agent_id, connection_id),
    do:
      Repo.exists?(
        from a in Agent, where: a.id == ^agent_id and a.connection_id == ^connection_id
      )

  @doc "The socket `connection_id` closed: the agent is offline unless another replaced it."
  def disconnect(agent_id, connection_id) do
    Events.transaction(fn ->
      {count, _} =
        Repo.update_all(
          from(a in Agent, where: a.id == ^agent_id and a.connection_id == ^connection_id),
          set: [connection_id: nil, connected_at: nil]
        )

      if count == 1, do: append_agent_event!(Repo.get!(Agent, agent_id))
    end)

    :ok
  end

  def connection_topic(agent_id), do: "agent_connection:#{agent_id}"

  @doc "After a restart no socket is open."
  def clear_connections do
    Repo.update_all(from(a in Agent, where: not is_nil(a.connection_id)),
      set: [connection_id: nil, connected_at: nil]
    )

    :ok
  end

  defp append_agent_event!(agent) do
    Events.append!(agent.workspace_id, "agent.updated",
      actor_id: agent.id,
      subject_type: "agent",
      subject_id: agent.id,
      data: %{"agentId" => agent.id}
    )
  end
end
