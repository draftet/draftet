defmodule Backend.Tables.Changes.Pruner do
  @moduledoc "Deletes table change-log entries older than the retention (`Backend.Tables.Changes`)."

  use GenServer

  require Logger

  alias Backend.Tables.Changes

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    schedule()
    {:ok, nil}
  end

  @impl true
  def handle_info(:prune, state) do
    try do
      Changes.prune(Changes.retention_hours())
    rescue
      error -> Logger.warning("table change pruning failed: #{Exception.message(error)}")
    end

    schedule()
    {:noreply, state}
  end

  defp schedule,
    do: Process.send_after(self(), :prune, Changes.config(:prune_interval_ms, 3_600_000))
end
