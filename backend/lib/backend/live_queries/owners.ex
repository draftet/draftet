defmodule Backend.LiveQueries.Owners do
  @moduledoc """
  The leases of workspaces' live query servers (`Backend.LiveQueries.Server`): at most one
  serves a workspace at a time, cluster-wide, as the update dispatchers' leases do
  (`Backend.WorkspaceDelivery.Leases`). `:syn` finds a server; it's eventually consistent, the
  lease decides. A server claims it when it starts and gives it up when it stops or moves;
  one whose node is gone loses it once it runs out. Expiry is the database's clock, so the
  nodes' clocks don't matter.

  This process renews the leases of its node's servers together, one statement every
  interval; each server whose lease was renewed gets `:renewed`, each that lost it
  `:lost_lease`.
  """

  use GenServer

  alias Backend.Repo

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc "Claims the workspace's lease for `owner_id`: `{:ok, epoch}`, or `{:error, :owned}`."
  def claim(workspace_id, owner_id) do
    result =
      Repo.query!(
        """
        INSERT INTO live_query_owners (workspace_id, owner_id, owner_epoch, lease_expires_at, node)
        VALUES ($1, $2, 1, now() + $3 * interval '1 millisecond', $4)
        ON CONFLICT (workspace_id) DO UPDATE
        SET owner_id = EXCLUDED.owner_id, owner_epoch = live_query_owners.owner_epoch + 1,
            lease_expires_at = EXCLUDED.lease_expires_at, node = EXCLUDED.node
        WHERE live_query_owners.owner_id IS NULL OR live_query_owners.lease_expires_at <= now()
        RETURNING owner_epoch
        """,
        [Ecto.UUID.dump!(workspace_id), Ecto.UUID.dump!(owner_id), lease_ms(), to_string(node())]
      )

    case result.rows do
      [[epoch]] -> {:ok, epoch}
      [] -> {:error, :owned}
    end
  end

  @doc "Gives up the lease, if it's still `owner_id`'s at `epoch`."
  def release(workspace_id, owner_id, epoch) do
    Repo.query!(
      """
      UPDATE live_query_owners SET owner_id = NULL, lease_expires_at = NULL
      WHERE workspace_id = $1 AND owner_id = $2 AND owner_epoch = $3
      """,
      [Ecto.UUID.dump!(workspace_id), Ecto.UUID.dump!(owner_id), epoch]
    )

    :ok
  rescue
    # Without the database it runs out instead.
    DBConnection.ConnectionError -> :ok
  catch
    :exit, _reason -> :ok
  end

  @doc "Renews `pid`'s lease until it stops or `drop/1`."
  def hold(pid, workspace_id, owner_id, epoch),
    do: GenServer.cast(__MODULE__, {:hold, pid, {workspace_id, owner_id, epoch}})

  def drop(pid), do: GenServer.cast(__MODULE__, {:drop, pid})

  @impl true
  def init(:ok) do
    schedule()
    {:ok, %{held: %{}}}
  end

  @impl true
  def handle_cast({:hold, pid, lease}, state) do
    if Map.has_key?(state.held, pid), do: Process.demonitor(elem(state.held[pid], 1), [:flush])
    {:noreply, %{state | held: Map.put(state.held, pid, {lease, Process.monitor(pid)})}}
  end

  def handle_cast({:drop, pid}, state) do
    case Map.pop(state.held, pid) do
      {nil, _held} ->
        {:noreply, state}

      {{_lease, monitor}, held} ->
        Process.demonitor(monitor, [:flush])
        {:noreply, %{state | held: held}}
    end
  end

  @impl true
  def handle_info(:renew, state) do
    schedule()

    if map_size(state.held) > 0 do
      leases = Map.new(state.held, fn {pid, {lease, _monitor}} -> {lease, pid} end)
      renewed = renew_all(Map.keys(leases))

      for {lease, pid} <- leases,
          do: send(pid, if(MapSet.member?(renewed, lease), do: :renewed, else: :lost_lease))
    end

    {:noreply, state}
  rescue
    # Without the database, every lease runs out; their servers stop when they hear of it.
    DBConnection.ConnectionError -> {:noreply, state}
  end

  def handle_info({:DOWN, _monitor, :process, pid, _reason}, state),
    do: {:noreply, %{state | held: Map.delete(state.held, pid)}}

  defp renew_all(leases) do
    {workspaces, owners, epochs} =
      Enum.reduce(leases, {[], [], []}, fn {workspace, owner, epoch}, {ws, os, es} ->
        {[Ecto.UUID.dump!(workspace) | ws], [Ecto.UUID.dump!(owner) | os], [epoch | es]}
      end)

    Repo.query!(
      """
      UPDATE live_query_owners AS owner
      SET lease_expires_at = now() + $4 * interval '1 millisecond'
      FROM unnest($1::uuid[], $2::uuid[], $3::bigint[]) AS lease(workspace_id, owner_id, epoch)
      WHERE owner.workspace_id = lease.workspace_id AND owner.owner_id = lease.owner_id
        AND owner.owner_epoch = lease.epoch
      RETURNING owner.workspace_id, owner.owner_id, owner.owner_epoch
      """,
      [workspaces, owners, epochs, lease_ms()]
    ).rows
    |> MapSet.new(fn [workspace, owner, epoch] ->
      {Ecto.UUID.load!(workspace), Ecto.UUID.load!(owner), epoch}
    end)
  end

  defp schedule,
    do:
      Process.send_after(
        self(),
        :renew,
        Application.get_env(:backend, :live_query_renew_ms, 5_000)
      )

  defp lease_ms, do: Application.get_env(:backend, :live_query_lease_ms, 15_000)
end
