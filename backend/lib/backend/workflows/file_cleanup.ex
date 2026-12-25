defmodule Backend.Workflows.FileCleanup do
  @moduledoc false

  use Endurant.Workflow, version: "1"

  workflow do
    queue("maintenance")
    unique_id("file-cleanup")
  end

  @impl Endurant.Workflow
  def run(_version, input) do
    file_stats =
      task(
        input,
        "sweep_unreferenced_file_assets",
        fn _ ->
          Backend.Monitoring.job("sweep_unreferenced_file_assets", fn ->
            Backend.Files.Cleanup.run()
          end)
        end,
        retry: [max_attempts: 5, backoff: :exponential, base_ms: 1_000, max_ms: 30_000]
      )

    blob_stats =
      task(
        input,
        "sweep_unreferenced_app_blobs",
        fn _ ->
          Backend.Monitoring.job("sweep_unreferenced_app_blobs", fn ->
            Backend.Apps.Blobs.sweep_orphans()
          end)
        end,
        retry: [max_attempts: 5, backoff: :exponential, base_ms: 1_000, max_ms: 30_000]
      )

    %{files: file_stats, app_blobs: blob_stats}
  end
end
