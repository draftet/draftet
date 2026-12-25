defmodule Backend.Workflows.ActivateAppDeployment do
  @moduledoc """
  Completes a pending app deployment (`Backend.Apps.complete_pending_deployment!/1`): builds
  every index the deployment depends on, re-verifies external `schemaHash` contracts, and
  atomically activates the new functions/UI before running deferred schema cleanup.
  """

  use Endurant.Workflow, version: "1"

  workflow do
    queue("app_deployments")
    unique_id(fn %{"deployment_id" => id} -> "activate-app-deployment-" <> id end)
  end

  @impl Endurant.Workflow
  def run(_version, %{"deployment_id" => deployment_id} = input) do
    try do
      task(
        input,
        "activate",
        fn _ ->
          Backend.Monitoring.job("activate_app_deployment", fn ->
            try do
              Backend.Apps.complete_pending_deployment!(deployment_id)
            rescue
              # The app's author sees these; they aren't failures of the job.
              error in [
                ArgumentError,
                BackendWeb.ForbiddenError,
                Backend.Apps.SchemaConflictError
              ] ->
                Backend.Apps.fail_pending_deployment!(deployment_id, Exception.message(error))
                :failed
            end
          end)
        end,
        retry: [max_attempts: 5, backoff: :exponential, base_ms: 1_000, max_ms: 60_000]
      )
    rescue
      error ->
        Backend.Apps.fail_pending_deployment!(deployment_id, Exception.message(error))
        reraise error, __STACKTRACE__
    end
  end
end
