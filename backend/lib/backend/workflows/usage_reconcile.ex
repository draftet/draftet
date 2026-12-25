defmodule Backend.Workflows.UsageReconcile do
  @moduledoc false

  use Endurant.Workflow, version: "1"

  workflow do
    queue("maintenance")
    unique_id("usage-reconcile")
  end

  @impl Endurant.Workflow
  def run(_version, input) do
    task(
      input,
      "reconcile_dirty_workspace_usage",
      fn _ ->
        Backend.Monitoring.job("reconcile_dirty_workspace_usage", fn ->
          Backend.Usage.reconcile_dirty_workspaces()
        end)
      end,
      retry: [max_attempts: 5, backoff: :exponential, base_ms: 1_000, max_ms: 30_000]
    )
  end
end
