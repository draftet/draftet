defmodule Backend.Workflows.DispatchPush do
  @moduledoc false

  use Endurant.Workflow, version: "1"

  workflow do
    queue("push_notifications")
    unique_id(fn %{"notification_id" => id} -> "push-#{id}" end)
  end

  @impl Endurant.Workflow
  def run(_version, %{"notification_id" => notification_id} = input) do
    exclude_device_ids = Map.get(input, "exclude_device_ids", [])

    task(
      input,
      "deliver_push",
      fn _ ->
        Backend.Monitoring.job("deliver_push", fn ->
          Backend.Notifications.Push.deliver_notification(notification_id,
            exclude_device_ids: exclude_device_ids
          )
        end)
      end,
      retry: [max_attempts: 4, backoff: :exponential, base_ms: 1_000, max_ms: 30_000]
    )
  end
end
