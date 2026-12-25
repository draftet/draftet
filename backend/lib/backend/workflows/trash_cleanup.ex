defmodule Backend.Workflows.TrashCleanup do
  @moduledoc false

  use Endurant.Workflow, version: "1"

  workflow do
    queue("maintenance")
    unique_id("trash-cleanup")
  end

  @impl Endurant.Workflow
  def run(_version, input) do
    task(
      input,
      "purge_expired_trash",
      fn _ ->
        Backend.Monitoring.job("purge_expired_trash", fn -> Backend.Trash.Cleanup.run() end)
      end,
      retry: [max_attempts: 5, backoff: :exponential, base_ms: 1_000, max_ms: 30_000]
    )
  end
end
