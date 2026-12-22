defmodule Backend.Events do
  import Ecto.Query

  alias Backend.Events.{DeliveryState, Event}
  alias Backend.Repo

  @default_page_limit 100
  @max_page_limit 500
  @pending_delivery_events {__MODULE__, :pending_delivery_events}
  @after_commit {__MODULE__, :after_commit}

  # Events that change who can see what.
  @authorization_prefixes [
    "group.",
    "role.",
    "role_binding.",
    "resource.",
    "space.",
    "workspace.member_"
  ]

  def transaction(fun) when is_function(fun, 0) do
    if Repo.in_transaction?() do
      Repo.transaction(fun)
    else
      previous = Process.get(@pending_delivery_events)
      previous_after_commit = Process.get(@after_commit)
      Process.put(@pending_delivery_events, [])
      Process.put(@after_commit, [])

      try do
        # Each statement keeps its own time limit; a transaction as a whole has none, as one
        # that stores a rollup fills it for every row of its table (`Backend.Tables.Rollups`).
        result = Repo.transaction(fun, timeout: :infinity)
        events = Process.get(@pending_delivery_events, [])
        after_commit = Process.get(@after_commit, [])

        if match?({:ok, _value}, result) do
          deliver_committed(Enum.reverse(events))
          Process.put(@after_commit, nil)
          Enum.each(Enum.reverse(after_commit), & &1.())
        end

        result
      after
        restore_pending_events(previous)
        Process.put(@after_commit, previous_after_commit)
      end
    end
  end

  @doc """
  Runs `fun` once the transaction of `transaction/1` it's in commits (not if it rolls back), or
  now outside one: what others may only learn of once it's committed, such as live updates.
  """
  def after_commit(fun) when is_function(fun, 0) do
    pending = Process.get(@after_commit)

    if is_list(pending) and Repo.in_transaction?(),
      do: Process.put(@after_commit, [fun | pending]),
      else: fun.()

    :ok
  end

  def append!(workspace_id, type, attrs \\ []) when is_binary(workspace_id) and is_binary(type) do
    unless Repo.in_transaction?() do
      raise ArgumentError, "workspace events must be appended inside a database transaction"
    end

    unless is_list(Process.get(@pending_delivery_events)) do
      raise ArgumentError,
            "workspace events must be appended through Backend.Events.transaction/1"
    end

    # No sequence yet: the workspace's dispatcher numbers events once they commit
    # (`Backend.WorkspaceDelivery.Store.number/4`), so writers don't wait for each other.
    event = %Event{
      workspace_id: workspace_id,
      actor_id: Keyword.get(attrs, :actor_id),
      subject_type: Keyword.get(attrs, :subject_type),
      subject_id: Keyword.get(attrs, :subject_id),
      correlation_id: Keyword.get(attrs, :correlation_id),
      causation_id: Keyword.get(attrs, :causation_id)
    }

    event =
      event
      |> Event.changeset(%{
        type: type,
        schema_version: Keyword.get(attrs, :schema_version, 1),
        data: Keyword.get(attrs, :data, %{})
      })
      |> Repo.insert!()

    Process.put(@pending_delivery_events, [event | Process.get(@pending_delivery_events)])
    event
  end

  @doc """
  An event the caller inserted with its own statement (a message and its event in one): sent
  on for numbering once committed, as `append!/3`'s are.
  """
  def inserted(%Event{} = event) do
    cond do
      not Repo.in_transaction?() ->
        deliver_committed([event])

      is_list(Process.get(@pending_delivery_events)) ->
        Process.put(@pending_delivery_events, [event | Process.get(@pending_delivery_events)])

      true ->
        raise ArgumentError,
              "workspace events must be appended through Backend.Events.transaction/1"
    end

    event
  end

  defp deliver_committed(events) do
    if Application.get_env(:backend, :workspace_delivery_direct_events, true),
      do: Enum.each(events, &Backend.WorkspaceDelivery.Coordinator.committed/1)

    for %Event{workspace_id: workspace_id, type: type} <- events,
        access_event?(type),
        uniq: true,
        do: Phoenix.PubSub.broadcast(Backend.PubSub, access_topic(workspace_id), :access_changed)
  end

  @doc """
  Where `:access_changed` is sent once a change to who can see what in the workspace commits
  (`BackendWeb.PageChannel` checks its page again).
  """
  def access_topic(workspace_id), do: "access:" <> workspace_id

  defp access_event?(type) do
    String.starts_with?(type, ["role.", "role_binding.", "group.", "space.", "resource."]) or
      type in ["workspace.member_updated", "workspace.member_removed"]
  end

  def list_after(workspace_id, after_sequence, opts \\ [])
      when is_binary(workspace_id) and is_integer(after_sequence) and after_sequence >= 0 do
    limit = page_limit(opts)

    query =
      Event
      |> where([event], event.workspace_id == ^workspace_id and event.sequence > ^after_sequence)

    query =
      case Keyword.get(opts, :through_sequence) do
        nil -> query
        through_sequence -> where(query, [event], event.sequence <= ^through_sequence)
      end

    query
    |> order_by([event], asc: event.sequence)
    |> limit(^limit)
    |> Repo.all()
  end

  def authorization_event?(type),
    do: Enum.any?(@authorization_prefixes, &String.starts_with?(type, &1))

  @doc """
  The highest sequence numbered so far. Every event at or below it committed before it was read;
  events committed but not numbered yet get higher ones.
  """
  def latest_sequence(workspace_id) when is_binary(workspace_id) do
    case Repo.get(DeliveryState, workspace_id) do
      nil -> 0
      delivery -> delivery.last_sequence
    end
  end

  def serialize(%Event{} = event) do
    %{
      id: event.id,
      workspaceId: event.workspace_id,
      sequence: event.sequence,
      type: event.type,
      schemaVersion: event.schema_version,
      actorId: event.actor_id,
      subjectType: event.subject_type,
      subjectId: event.subject_id,
      correlationId: event.correlation_id,
      causationId: event.causation_id,
      data: event.data,
      occurredAt: event.inserted_at
    }
  end

  defp page_limit(opts) do
    opts
    |> Keyword.get(:limit, @default_page_limit)
    |> min(@max_page_limit)
    |> max(1)
  end

  defp restore_pending_events(nil), do: Process.delete(@pending_delivery_events)
  defp restore_pending_events(events), do: Process.put(@pending_delivery_events, events)
end
