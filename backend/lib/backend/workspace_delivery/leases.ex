defmodule Backend.WorkspaceDelivery.Leases do
  @moduledoc """
  Renews the leases of this node's dispatchers (`Backend.WorkspaceDelivery.Dispatcher`) together:
  one statement every interval, however many workspaces there are. Each dispatcher whose lease
  was renewed gets `:renewed`, each that lost it `:lost_lease`.
  """

  use GenServer

  alias Backend.WorkspaceDelivery.Store

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc "Renews the lease `{workspace_id, owner_id, owner_epoch}` of `pid` until it stops."
  def hold(pid, workspace_id, owner_id, owner_epoch),
    do: GenServer.cast(__MODULE__, {:hold, pid, {workspace_id, owner_id, owner_epoch}})

  @doc "Stops renewing `pid`'s lease."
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
      renewed = Store.renew_all(Map.keys(leases), lease_ms())

      for {lease, pid} <- leases,
          do: send(pid, if(MapSet.member?(renewed, lease), do: :renewed, else: :lost_lease))
    end

    {:noreply, state}
  rescue
    # Without the database, every lease runs out; their dispatchers stop when they find it.
    DBConnection.ConnectionError -> {:noreply, state}
  end

  def handle_info({:DOWN, _monitor, :process, pid, _reason}, state),
    do: {:noreply, %{state | held: Map.delete(state.held, pid)}}

  defp schedule,
    do:
      Process.send_after(
        self(),
        :renew,
        Application.get_env(:backend, :workspace_delivery_renew_ms, 5_000)
      )

  defp lease_ms, do: Application.get_env(:backend, :workspace_delivery_lease_ms, 15_000)
end
