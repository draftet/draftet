defmodule Backend.WorkspaceDelivery.Coordinator do
  use GenServer

  alias Backend.Events.Event
  alias Backend.WorkspaceDelivery
  alias Backend.WorkspaceDelivery.{Dispatcher, Store}

  @batch_size 100

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  def committed(%Event{} = event) do
    GenServer.cast(__MODULE__, {:committed, event})
  end

  @impl true
  def init(:ok) do
    interval = Application.get_env(:backend, :workspace_delivery_scan_interval, 30_000)
    send(self(), :scan)
    {:ok, %{interval: interval}}
  end

  @impl true
  def handle_cast({:committed, event}, state) do
    deliver_committed(event)
    {:noreply, state}
  end

  @impl true
  def handle_info(:scan, %{interval: interval} = state) do
    @batch_size
    |> Store.recoverable_workspace_ids()
    |> Enum.each(&start_recovery/1)

    schedule_scan(interval)
    {:noreply, state}
  end

  defp schedule_scan(interval) when is_integer(interval) and interval > 0,
    do: Process.send_after(self(), :scan, interval)

  defp schedule_scan(_interval), do: :ok

  defp deliver_committed(event) do
    case WorkspaceDelivery.ensure_dispatcher(event.workspace_id) do
      {:ok, pid} -> Dispatcher.committed(pid, event)
      {:error, _reason} -> :ok
    end
  end

  defp start_recovery(workspace_id) do
    case WorkspaceDelivery.ensure_dispatcher(workspace_id) do
      {:ok, pid} -> Dispatcher.recover(pid)
      {:error, _reason} -> :ok
    end
  end
end
