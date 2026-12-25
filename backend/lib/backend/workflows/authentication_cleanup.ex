defmodule Backend.Workflows.AuthenticationCleanup do
  @moduledoc false

  use Endurant.Workflow, version: "1"

  workflow do
    queue("maintenance")
    unique_id("authentication-cleanup")
  end

  @impl Endurant.Workflow
  def run(_version, input) do
    task(
      input,
      "delete_expired_authentication_records",
      fn _ ->
        Backend.Monitoring.job("delete_expired_authentication_records", fn ->
          Backend.Accounts.AuthenticationCleanup.run()
        end)
      end,
      retry: [max_attempts: 5, backoff: :exponential, base_ms: 1_000, max_ms: 30_000]
    )
  end
end
