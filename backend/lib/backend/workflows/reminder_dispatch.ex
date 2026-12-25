defmodule Backend.Workflows.ReminderDispatch do
  @moduledoc false

  use Endurant.Workflow, version: "1"

  workflow do
    queue("maintenance")
    unique_id("reminder-dispatch")
  end

  @impl Endurant.Workflow
  def run(_version, input) do
    task(
      input,
      "fire_due_reminders",
      fn _ ->
        Backend.Monitoring.job("fire_due_reminders", fn ->
          Backend.Notifications.fire_due_reminders()
        end)
      end,
      retry: [max_attempts: 3, backoff: :exponential, base_ms: 1_000, max_ms: 15_000]
    )
  end
end
