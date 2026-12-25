defmodule Backend.Notifications.Push do
  @moduledoc """
  Smart push notification routing and delivery across Web Push (VAPID) and mobile (via Push Relay
  wakeup mode).
  """

  import Ecto.Query
  require Logger

  alias Backend.Notifications.{ClientActivity, Notification, Preference, PushSubscription}
  alias Backend.Notifications.Push.{Relay, WebPush}
  alias Backend.Repo

  @doc """
  Enqueues push delivery for `notification` via Endurant, applying smart presence suppression
  and grace-period delay.
  """
  def enqueue_for_notification(%Notification{} = notification, opts \\ []) do
    pref = load_preference(notification.workspace_id, notification.recipient_id)
    channels = Preference.merged_channels(pref)
    kind_push? = get_in(channels, [notification.kind, "push"]) == true

    cond do
      pref.push_mode == "off" or not kind_push? ->
        :skipped

      in_quiet_hours?(pref) and notification.kind != "date_reminder" ->
        :skipped

      not has_subscriptions?(notification.workspace_id, notification.recipient_id) ->
        :skipped

      true ->
        target_ids = target_resource_ids(notification)

        decision =
          if pref.push_mode == "always" or notification.kind == "date_reminder" do
            :immediate
          else
            ClientActivity.decide(notification.workspace_id, notification.recipient_id, target_ids)
          end

        case decision do
          :suppress ->
            :suppressed

          {:delay, seconds, exclude_device_ids} ->
            enqueue_workflow(notification, seconds, exclude_device_ids, opts)

          :immediate ->
            enqueue_workflow(notification, 0, [], opts)
        end
    end
  end

  @doc """
  Executes push delivery for `notification_id`. Called by `Backend.Workflows.DispatchPush`
  (or directly in tests). Re-verifies unread/unarchived state and preferences before sending.
  """
  def deliver_notification(notification_id, opts \\ []) do
    exclude_device_ids = MapSet.new(Keyword.get(opts, :exclude_device_ids, []))

    case Repo.get(Notification, notification_id) do
      nil ->
        {:ok, :missing}

      %Notification{read_at: read_at} when not is_nil(read_at) ->
        {:ok, :already_read}

      %Notification{archived_at: archived_at} when not is_nil(archived_at) ->
        {:ok, :already_archived}

      %Notification{} = notification ->
        pref = load_preference(notification.workspace_id, notification.recipient_id)
        channels = Preference.merged_channels(pref)
        kind_push? = get_in(channels, [notification.kind, "push"]) == true

        cond do
          pref.push_mode == "off" or not kind_push? ->
            {:ok, :disabled}

          in_quiet_hours?(pref) and notification.kind != "date_reminder" ->
            {:ok, :quiet_hours}

          true ->
            subscriptions =
              Repo.all(
                from s in PushSubscription,
                  where:
                    s.workspace_id == ^notification.workspace_id and
                      s.user_id == ^notification.recipient_id
              )
              |> Enum.reject(&MapSet.member?(exclude_device_ids, &1.device_id))

            badge = Backend.Notifications.unread_count(notification.workspace_id, notification.recipient_id)

            results =
              Enum.map(subscriptions, fn sub ->
                deliver_to_subscription(sub, notification, badge, opts)
              end)

            sent_count = Enum.count(results, &(&1 == :ok))

            if sent_count > 0 do
              now = DateTime.utc_now()

              from(n in Notification, where: n.id == ^notification.id)
              |> Repo.update_all(set: [pushed_at: now])
            end

            {:ok, %{sent: sent_count, total: length(subscriptions)}}
        end
    end
  end

  @doc "Checks whether `now` falls inside the user's configured quiet hours."
  def in_quiet_hours?(pref, now \\ DateTime.utc_now())
  def in_quiet_hours?(%Preference{quiet_hours_enabled: false}, _now), do: false

  def in_quiet_hours?(%Preference{} = pref, now) do
    local = shift_to_timezone(now, pref.timezone)
    current_minutes = local.hour * 60 + local.minute
    start_minutes = parse_hhmm(pref.quiet_hours_start, 22 * 60)
    end_minutes = parse_hhmm(pref.quiet_hours_end, 8 * 60)

    cond do
      start_minutes == end_minutes ->
        false

      start_minutes < end_minutes ->
        current_minutes >= start_minutes and current_minutes < end_minutes

      true ->
        # Overnight window (e.g. 22:00 -> 08:00)
        current_minutes >= start_minutes or current_minutes < end_minutes
    end
  end

  defp deliver_to_subscription(%PushSubscription{platform: "web"} = sub, notification, badge, opts) do
    web_payload = %{
      "notificationId" => notification.id,
      "kind" => notification.kind,
      "title" => notification.title,
      "body" => notification.body,
      "targetUrl" => notification.target_url,
      "badge" => badge,
      "tag" => "n:#{notification.workspace_id}:#{notification.resource_id}"
    }

    urgency = if notification.kind == "date_reminder", do: "high", else: "normal"
    result = WebPush.send(sub, web_payload, Keyword.put(opts, :urgency, urgency))
    handle_delivery_result(sub, result)
  end

  defp deliver_to_subscription(%PushSubscription{platform: platform} = sub, notification, badge, opts)
       when platform in ["ios", "android"] do
    result = Relay.send_wakeup(sub, notification, badge, opts)
    handle_delivery_result(sub, result)
  end

  defp delivered(sub, result) do
    :telemetry.execute([:backend, :push, :delivery], %{count: 1}, %{
      platform: sub.platform,
      result: result
    })
  end

  defp handle_delivery_result(sub, :ok) do
    delivered(sub, "ok")

    if sub.last_error do
      from(s in PushSubscription, where: s.id == ^sub.id)
      |> Repo.update_all(set: [last_error: nil])
    end

    :ok
  end

  defp handle_delivery_result(sub, {:error, :gone}) do
    delivered(sub, "gone")
    Repo.delete_all(from s in PushSubscription, where: s.id == ^sub.id)
    :gone
  end

  defp handle_delivery_result(_sub, {:error, :relay_unconfigured}) do
    :skipped
  end

  defp handle_delivery_result(sub, {:error, reason}) do
    delivered(sub, "failed")
    msg = reason |> inspect() |> String.slice(0, 240)

    from(s in PushSubscription, where: s.id == ^sub.id)
    |> Repo.update_all(set: [last_error: msg])

    Logger.warning("Push delivery failed for subscription #{sub.id} (#{sub.platform}): #{msg}")
    {:error, reason}
  end

  defp enqueue_workflow(notification, delay_seconds, exclude_device_ids, opts) do
    input = %{
      "notification_id" => notification.id,
      "exclude_device_ids" => exclude_device_ids
    }

    if Keyword.get(opts, :inline, false) do
      deliver_notification(notification.id, exclude_device_ids: exclude_device_ids)
    else
      if Application.get_env(:backend, :endurant_enabled, true) do
        try do
          if delay_seconds > 0 do
            scheduled_at = DateTime.add(DateTime.utc_now(), delay_seconds, :second)
            Endurant.schedule(Backend.Workflows.DispatchPush, input, scheduled_at)
          else
            Endurant.insert(Backend.Workflows.DispatchPush, input)
          end

          :enqueued
        rescue
          error ->
            Logger.warning("Failed to enqueue push workflow: #{inspect(error)}")
            :error
        end
      else
        :enqueued
      end
    end
  end

  defp load_preference(workspace_id, user_id) do
    Repo.get_by(Preference, workspace_id: workspace_id, user_id: user_id) ||
      %Preference{workspace_id: workspace_id, user_id: user_id}
  end

  defp has_subscriptions?(workspace_id, user_id) do
    Repo.exists?(
      from s in PushSubscription,
        where: s.workspace_id == ^workspace_id and s.user_id == ^user_id
    )
  end

  defp target_resource_ids(%Notification{} = n) do
    meta = n.metadata || %{}

    [
      n.resource_id,
      meta["conversationId"],
      meta["conversation_id"],
      meta["pageId"],
      meta["page_id"],
      meta["tableId"],
      meta["table_id"],
      meta["sessionId"],
      meta["session_id"]
    ]
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
  end

  defp shift_to_timezone(dt, tz) when is_binary(tz) and tz != "" do
    case DateTime.shift_zone(dt, tz) do
      {:ok, shifted} -> shifted
      _ -> dt
    end
  end

  defp shift_to_timezone(dt, _), do: dt

  defp parse_hhmm(str, fallback) when is_binary(str) do
    case String.split(str, ":") do
      [h, m] ->
        with {hh, ""} <- Integer.parse(h),
             {mm, ""} <- Integer.parse(m),
             true <- hh in 0..23 and mm in 0..59 do
          hh * 60 + mm
        else
          _ -> fallback
        end

      _ ->
        fallback
    end
  end

  defp parse_hhmm(_, fallback), do: fallback
end
