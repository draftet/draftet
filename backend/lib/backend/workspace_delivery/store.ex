defmodule Backend.WorkspaceDelivery.Store do
  import Ecto.Query

  alias Backend.Events.{DeliveryState, Event}
  alias Backend.Repo

  def ensure_state!(workspace_id) do
    Repo.insert!(
      %DeliveryState{
        workspace_id: workspace_id,
        last_sequence: 0,
        last_dispatched_sequence: 0,
        owner_epoch: 0
      },
      on_conflict: [set: [updated_at: DateTime.utc_now()]],
      conflict_target: :workspace_id
    )
  end

  def get!(workspace_id), do: Repo.get!(DeliveryState, workspace_id)

  def claim(workspace_id, owner_id, lease_ms) do
    ensure_state!(workspace_id)
    now = DateTime.utc_now()
    lease_expires_at = DateTime.add(now, lease_ms, :millisecond)

    result =
      Repo.query!(
        """
        UPDATE workspace_delivery_states
        SET owner_id = $2,
            owner_epoch = owner_epoch + 1,
            lease_expires_at = $3,
            updated_at = $4
        WHERE workspace_id = $1
          AND (owner_id IS NULL OR lease_expires_at IS NULL OR lease_expires_at <= $4)
        RETURNING owner_epoch, last_sequence, last_dispatched_sequence
        """,
        [Ecto.UUID.dump!(workspace_id), Ecto.UUID.dump!(owner_id), lease_expires_at, now]
      )

    case result.rows do
      [[epoch, last_sequence, checkpoint]] ->
        {:ok, epoch, last_sequence, checkpoint}

      [] ->
        {:error, :owned}
    end
  end

  @doc "Extends the lease."
  def renew(workspace_id, owner_id, owner_epoch, lease_ms) do
    now = DateTime.utc_now()
    lease_expires_at = DateTime.add(now, lease_ms, :millisecond)

    result =
      Repo.query!(
        """
        UPDATE workspace_delivery_states
        SET lease_expires_at = $4,
            updated_at = $5
        WHERE workspace_id = $1
          AND owner_id = $2
          AND owner_epoch = $3
        """,
        [
          Ecto.UUID.dump!(workspace_id),
          Ecto.UUID.dump!(owner_id),
          owner_epoch,
          lease_expires_at,
          now
        ]
      )

    if result.num_rows == 1, do: :ok, else: {:error, :lost_lease}
  end

  @doc """
  Extends the leases `{workspace_id, owner_id, owner_epoch}` still held, in one statement:
  the set of those renewed.
  """
  def renew_all([], _lease_ms), do: MapSet.new()

  def renew_all(leases, lease_ms) do
    now = DateTime.utc_now()
    {workspaces, owners, epochs} = unzip3(leases)

    %{rows: rows} =
      Repo.query!(
        """
        UPDATE workspace_delivery_states AS delivery
        SET lease_expires_at = $4, updated_at = $5
        FROM unnest($1::uuid[], $2::uuid[], $3::bigint[]) AS lease(workspace_id, owner_id, epoch)
        WHERE delivery.workspace_id = lease.workspace_id AND delivery.owner_id = lease.owner_id
          AND delivery.owner_epoch = lease.epoch
        RETURNING delivery.workspace_id, delivery.owner_id, delivery.owner_epoch
        """,
        [
          Enum.map(workspaces, &Ecto.UUID.dump!/1),
          Enum.map(owners, &Ecto.UUID.dump!/1),
          epochs,
          DateTime.add(now, lease_ms, :millisecond),
          now
        ]
      )

    MapSet.new(rows, fn [workspace, owner, epoch] ->
      {Ecto.UUID.load!(workspace), Ecto.UUID.load!(owner), epoch}
    end)
  end

  defp unzip3(tuples) do
    {a, b, c} =
      Enum.reduce(tuples, {[], [], []}, fn {x, y, z}, {a, b, c} -> {[x | a], [y | b], [z | c]} end)

    {Enum.reverse(a), Enum.reverse(b), Enum.reverse(c)}
  end

  @doc "Committed events of the workspace not numbered yet, oldest first."
  def unnumbered_event_ids(workspace_id, limit) do
    Repo.all(
      from event in Event,
        where: event.workspace_id == ^workspace_id and is_nil(event.sequence),
        order_by: [asc: event.inserted_at, asc: event.id],
        limit: ^limit,
        select: event.id
    )
  end

  @doc """
  Gives the events among `ids` that have no sequence yet the next ones, in the order of `ids`.
  Only the owner can, so a dispatcher that lost its lease numbers nothing. Returns the
  `{id, sequence}` numbered and the workspace's last sequence.
  """
  def number(workspace_id, owner_id, owner_epoch, ids) do
    Repo.transaction(fn ->
      base =
        Repo.one(
          from delivery in DeliveryState,
            where:
              delivery.workspace_id == ^workspace_id and delivery.owner_id == ^owner_id and
                delivery.owner_epoch == ^owner_epoch,
            lock: "FOR UPDATE",
            select: delivery.last_sequence
        ) || Repo.rollback(:lost_lease)

      %{rows: rows} =
        Repo.query!(
          """
          UPDATE workspace_events AS event
          SET sequence = numbered.sequence
          FROM (
            SELECT pending.id, $3::bigint + row_number() OVER (ORDER BY pending.position) AS sequence
            FROM unnest($2::uuid[]) WITH ORDINALITY AS pending(id, position)
            JOIN workspace_events AS unnumbered
              ON unnumbered.id = pending.id AND unnumbered.workspace_id = $1
              AND unnumbered.sequence IS NULL
          ) AS numbered
          WHERE event.id = numbered.id
          RETURNING event.id, event.sequence
          """,
          [Ecto.UUID.dump!(workspace_id), Enum.map(ids, &Ecto.UUID.dump!/1), base]
        )

      last_sequence = base + length(rows)

      if rows != [] do
        Repo.update_all(
          from(delivery in DeliveryState, where: delivery.workspace_id == ^workspace_id),
          set: [last_sequence: last_sequence, updated_at: DateTime.utc_now()]
        )
      end

      {Enum.map(rows, fn [id, sequence] -> {Ecto.UUID.load!(id), sequence} end), last_sequence}
    end)
  end

  @doc "Workspaces with events to number or deliver and no live owner."
  def recoverable_workspace_ids(limit) when is_integer(limit) and limit > 0 do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT pending.workspace_id
        FROM (
          SELECT workspace_id FROM workspace_delivery_states
          WHERE last_dispatched_sequence < last_sequence
          UNION
          SELECT DISTINCT workspace_id FROM workspace_events WHERE sequence IS NULL
        ) AS pending
        LEFT JOIN workspace_delivery_states AS delivery USING (workspace_id)
        WHERE delivery.workspace_id IS NULL OR delivery.owner_id IS NULL
          OR delivery.lease_expires_at IS NULL OR delivery.lease_expires_at <= $1
        LIMIT $2
        """,
        [DateTime.utc_now(), limit]
      )

    Enum.map(rows, fn [id] -> Ecto.UUID.load!(id) end)
  end

  def checkpoint(workspace_id, owner_id, owner_epoch, sequence) do
    {count, _} =
      DeliveryState
      |> where(
        [delivery],
        delivery.workspace_id == ^workspace_id and delivery.owner_id == ^owner_id and
          delivery.owner_epoch == ^owner_epoch and
          delivery.last_dispatched_sequence < ^sequence
      )
      |> Repo.update_all(
        set: [last_dispatched_sequence: sequence, updated_at: DateTime.utc_now()]
      )

    if count == 1, do: :ok, else: {:error, :lost_lease}
  end

  @doc "Gives up the lease."
  def release(workspace_id, owner_id, owner_epoch) do
    Repo.query!(
      """
      UPDATE workspace_delivery_states
      SET owner_id = NULL, lease_expires_at = NULL, updated_at = $4
      WHERE workspace_id = $1 AND owner_id = $2 AND owner_epoch = $3
      """,
      [
        Ecto.UUID.dump!(workspace_id),
        Ecto.UUID.dump!(owner_id),
        owner_epoch,
        DateTime.utc_now()
      ]
    )

    :ok
  end
end
