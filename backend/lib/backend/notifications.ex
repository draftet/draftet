defmodule Backend.Notifications do
  @moduledoc """
  Workspace inbox notifications, per-user notification preferences, push subscriptions, and
  table date reminders.
  """

  import Ecto.Query

  alias Backend.Accounts.WorkspaceUser
  alias Backend.Agents
  alias Backend.Authz
  alias Backend.Blocks.Block
  alias Backend.Events
  alias Backend.Messages.Conversation
  alias Backend.Notifications.{DateReminder, Notification, Preference, Push, PushSubscription, Vapid}
  alias Backend.Repo
  alias Backend.Tables.{Field, Row}

  @default_limit 50
  @max_limit 100

  # -- Creation & delivery -----------------------------------------------------

  @doc """
  Creates an inbox notification for a single recipient, broadcasts it over `WorkspaceDelivery`,
  and enqueues smart push delivery.

  Returns `{:ok, notification}` or `{:skipped, reason}` (self-action, inactive/agent recipient,
  inbox disabled for kind, or duplicate `dedupe_key`).
  """
  def notify(attrs) when is_map(attrs) do
    workspace_id = fetch_attr(attrs, :workspace_id)
    recipient_id = fetch_attr(attrs, :recipient_id)
    actor_id = fetch_attr(attrs, :actor_id)
    kind = fetch_attr(attrs, :kind)
    allow_self? = fetch_attr(attrs, :allow_self, false) == true

    cond do
      not is_binary(workspace_id) or not is_binary(recipient_id) ->
        {:skipped, :missing_ids}

      not allow_self? and is_binary(actor_id) and actor_id == recipient_id ->
        {:skipped, :self_action}

      kind not in Notification.kinds() ->
        {:skipped, :invalid_kind}

      true ->
        case Repo.get_by(WorkspaceUser, id: recipient_id, workspace_id: workspace_id) do
          %WorkspaceUser{status: "active", account_type: account_type}
          when account_type in ["owner", "member", "guest"] ->
            pref = get_preference_struct(workspace_id, recipient_id)
            channels = Preference.merged_channels(pref)

            if get_in(channels, [kind, "inbox"]) == false do
              {:skipped, :inbox_disabled}
            else
              insert_and_dispatch(workspace_id, recipient_id, actor_id, attrs)
            end

          _ ->
            {:skipped, :inactive_recipient}
        end
    end
  end

  @doc "Creates notifications for multiple recipients, returning created notifications."
  def notify_many(recipient_ids, base_attrs) when is_list(recipient_ids) and is_map(base_attrs) do
    recipient_ids
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
    |> Enum.reduce([], fn recipient_id, acc ->
      case notify(Map.put(base_attrs, :recipient_id, recipient_id)) do
        {:ok, notification} -> [notification | acc]
        _ -> acc
      end
    end)
    |> Enum.reverse()
  end

  defp insert_and_dispatch(workspace_id, recipient_id, actor_id, attrs) do
    normalized = %{
      workspace_id: workspace_id,
      recipient_id: recipient_id,
      actor_id: actor_id,
      kind: fetch_attr(attrs, :kind),
      resource_type: fetch_attr(attrs, :resource_type),
      resource_id: fetch_attr(attrs, :resource_id),
      target_url: fetch_attr(attrs, :target_url),
      title: truncate(fetch_attr(attrs, :title, ""), 240),
      body: truncate(fetch_attr(attrs, :body, ""), 1000),
      metadata: fetch_attr(attrs, :metadata, %{}) || %{},
      dedupe_key: fetch_attr(attrs, :dedupe_key)
    }

    result =
      Events.transaction(fn ->
        changeset = Notification.changeset(%Notification{}, normalized)

        case Repo.insert(changeset,
               on_conflict: :nothing,
               conflict_target: {:unsafe_fragment, "(workspace_id, recipient_id, dedupe_key) WHERE dedupe_key IS NOT NULL"}
             ) do
          {:ok, %Notification{id: nil}} ->
            :duplicate

          {:ok, %Notification{} = notification} ->
            notification = Repo.preload(notification, :actor)
            count = unread_count(workspace_id, recipient_id)

            Events.append!(workspace_id, "notification.created",
              actor_id: actor_id,
              subject_type: "notification",
              subject_id: notification.id,
              data: %{
                "recipientId" => recipient_id,
                "notification" => serialize_notification(notification),
                "unreadCount" => count
              }
            )

            {:created, notification}

          {:error, changeset} ->
            Repo.rollback(changeset)
        end
      end)

    case result do
      {:ok, {:created, notification}} ->
        Events.after_commit(fn ->
          Push.enqueue_for_notification(notification,
            inline: fetch_attr(attrs, :inline_push, false) == true
          )
        end)

        {:ok, notification}

      {:ok, :duplicate} ->
        {:skipped, :duplicate}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # -- Listing & reading -------------------------------------------------------

  @doc """
  Lists notifications for `user` in `user.workspace_id`, filtered by `tab` (`"inbox"`,
  `"unread"`, `"snoozed"`, `"archived"`), optional `kind`, and `Authz` visibility.
  """
  def list(%WorkspaceUser{} = user, opts \\ []) do
    now = DateTime.utc_now()
    tab = normalize_tab(Keyword.get(opts, :tab, "inbox"))
    kind = Keyword.get(opts, :kind)
    limit = opts |> Keyword.get(:limit, @default_limit) |> clamp_limit()

    base =
      from n in Notification,
        where: n.workspace_id == ^user.workspace_id and n.recipient_id == ^user.id

    base =
      if is_binary(kind) and kind in Notification.kinds() do
        where(base, [n], n.kind == ^kind)
      else
        base
      end

    query =
      case tab do
        "unread" ->
          from n in base,
            where:
              is_nil(n.archived_at) and is_nil(n.read_at) and
                (is_nil(n.snoozed_until) or n.snoozed_until <= ^now),
            order_by: [desc: n.inserted_at, desc: n.id]

        "snoozed" ->
          from n in base,
            where: is_nil(n.archived_at) and not is_nil(n.snoozed_until) and n.snoozed_until > ^now,
            order_by: [asc: n.snoozed_until, desc: n.inserted_at]

        "archived" ->
          from n in base,
            where: not is_nil(n.archived_at),
            order_by: [desc: n.archived_at, desc: n.id]

        _ ->
          from n in base,
            where:
              is_nil(n.archived_at) and
                (is_nil(n.snoozed_until) or n.snoozed_until <= ^now),
            order_by: [desc: n.inserted_at, desc: n.id]
      end

    # Overfetch slightly so permission filtering still fills `limit`.
    candidates =
      query
      |> limit(^(limit + 25))
      |> preload(:actor)
      |> Repo.all()

    Authz.with_cache(fn ->
      candidates
      |> Enum.filter(&can_view_notification?(user, &1))
      |> Enum.take(limit)
    end)
  end

  @doc "Fast count of unread, unarchived, non-snoozed notifications for a user."
  def unread_count(workspace_id, user_id) when is_binary(workspace_id) and is_binary(user_id) do
    now = DateTime.utc_now()

    Repo.one(
      from n in Notification,
        where:
          n.workspace_id == ^workspace_id and
            n.recipient_id == ^user_id and
            is_nil(n.read_at) and
            is_nil(n.archived_at) and
            (is_nil(n.snoozed_until) or n.snoozed_until <= ^now),
        select: count(n.id)
    ) || 0
  end

  def unread_count(%WorkspaceUser{workspace_id: workspace_id, id: user_id}) do
    unread_count(workspace_id, user_id)
  end

  def mark_read(%WorkspaceUser{} = user, notification_id) do
    update_notification_state(user, notification_id, %{
      read_at: DateTime.utc_now(),
      snoozed_until: nil
    })
  end

  def mark_unread(%WorkspaceUser{} = user, notification_id) do
    update_notification_state(user, notification_id, %{read_at: nil})
  end

  def archive(%WorkspaceUser{} = user, notification_id) do
    now = DateTime.utc_now()

    update_notification_state(user, notification_id, %{
      archived_at: now,
      read_at: now,
      snoozed_until: nil
    })
  end

  def unarchive(%WorkspaceUser{} = user, notification_id) do
    update_notification_state(user, notification_id, %{archived_at: nil})
  end

  def snooze(%WorkspaceUser{} = user, notification_id, %DateTime{} = until_dt) do
    update_notification_state(user, notification_id, %{
      snoozed_until: until_dt,
      archived_at: nil
    })
  end

  def mark_all_read(%WorkspaceUser{} = user) do
    now = DateTime.utc_now()

    Events.transaction(fn ->
      {count, _} =
        from(n in Notification,
          where:
            n.workspace_id == ^user.workspace_id and
              n.recipient_id == ^user.id and
              is_nil(n.read_at) and
              is_nil(n.archived_at) and
              (is_nil(n.snoozed_until) or n.snoozed_until <= ^now)
        )
        |> Repo.update_all(set: [read_at: now, updated_at: now])

      unread = unread_count(user.workspace_id, user.id)

      Events.append!(user.workspace_id, "notification.read_all",
        actor_id: user.id,
        subject_type: "notification",
        subject_id: user.id,
        data: %{
          "recipientId" => user.id,
          "readAt" => DateTime.to_iso8601(now),
          "markedCount" => count,
          "unreadCount" => unread
        }
      )

      %{markedCount: count, unreadCount: unread}
    end)
  end

  defp update_notification_state(%WorkspaceUser{} = user, notification_id, changes) do
    with {:ok, _uuid} <- Ecto.UUID.cast(notification_id),
         %Notification{} = notification <-
           Repo.get_by(Notification,
             id: notification_id,
             workspace_id: user.workspace_id,
             recipient_id: user.id
           ) do
      Events.transaction(fn ->
        updated =
          notification
          |> Notification.changeset(changes)
          |> Repo.update!()
          |> Repo.preload(:actor)

        unread = unread_count(user.workspace_id, user.id)

        Events.append!(user.workspace_id, "notification.updated",
          actor_id: user.id,
          subject_type: "notification",
          subject_id: updated.id,
          data: %{
            "recipientId" => user.id,
            "notification" => serialize_notification(updated),
            "unreadCount" => unread
          }
        )

        {updated, unread}
      end)
    else
      _ -> {:error, :not_found}
    end
  end

  @doc """
  Direct wakeup fetch endpoint payload for mobile clients woken by the zero-knowledge push relay.
  Verifies ownership and live `Authz` view permission on the target resource.
  """
  def get_wakeup_payload(%WorkspaceUser{} = user, notification_id) do
    with {:ok, _uuid} <- Ecto.UUID.cast(notification_id),
         %Notification{} = notification <-
           Repo.get_by(Notification,
             id: notification_id,
             workspace_id: user.workspace_id,
             recipient_id: user.id
           )
           |> Repo.preload(:actor),
         true <- Authz.with_cache(fn -> can_view_notification?(user, notification) end) do
      {:ok,
       %{
         notification: serialize_notification(notification),
         unreadCount: unread_count(user.workspace_id, user.id)
       }}
    else
      false -> {:error, :forbidden}
      _ -> {:error, :not_found}
    end
  end

  # -- Preferences -------------------------------------------------------------

  def get_preferences(%WorkspaceUser{} = user) do
    pref = get_preference_struct(user.workspace_id, user.id)
    serialize_preference(pref)
  end

  def update_preferences(%WorkspaceUser{} = user, attrs) when is_map(attrs) do
    existing =
      Repo.get_by(Preference, workspace_id: user.workspace_id, user_id: user.id) ||
        %Preference{workspace_id: user.workspace_id, user_id: user.id}

    mapped =
      %{}
      |> maybe_put(:push_mode, attrs["pushMode"] || attrs[:push_mode])
      |> maybe_put(:quiet_hours_enabled, fetch_bool(attrs, ["quietHoursEnabled", :quiet_hours_enabled]))
      |> maybe_put(:quiet_hours_start, attrs["quietHoursStart"] || attrs[:quiet_hours_start])
      |> maybe_put(:quiet_hours_end, attrs["quietHoursEnd"] || attrs[:quiet_hours_end])
      |> maybe_put(:timezone, attrs["timezone"] || attrs[:timezone])
      |> maybe_put(:channels, attrs["channels"] || attrs[:channels])

    changeset = Preference.changeset(existing, mapped)

    case Repo.insert_or_update(changeset) do
      {:ok, pref} -> {:ok, serialize_preference(pref)}
      {:error, changeset} -> {:error, changeset}
    end
  end

  defp get_preference_struct(workspace_id, user_id) do
    Repo.get_by(Preference, workspace_id: workspace_id, user_id: user_id) ||
      %Preference{workspace_id: workspace_id, user_id: user_id}
  end

  # -- Push subscriptions ------------------------------------------------------

  def vapid_public_key do
    Vapid.get_or_create_keys!().public_key
  end

  def list_subscriptions(%WorkspaceUser{} = user) do
    Repo.all(
      from s in PushSubscription,
        where: s.workspace_id == ^user.workspace_id and s.user_id == ^user.id,
        order_by: [desc: s.last_seen_at]
    )
    |> Enum.map(&serialize_subscription/1)
  end

  def upsert_subscription(%WorkspaceUser{} = user, session_id, attrs, user_agent \\ nil)
      when is_map(attrs) do
    now = DateTime.utc_now()
    platform = attrs["platform"] || attrs[:platform] || "web"
    device_id = attrs["deviceId"] || attrs[:device_id] || ""
    device_label = attrs["deviceLabel"] || attrs[:device_label] || default_device_label(platform, user_agent)

    # Support standard browser PushSubscription JSON shape (`keys: { p256dh, auth }`).
    keys = attrs["keys"] || %{}
    endpoint = attrs["endpoint"] || attrs[:endpoint]
    p256dh = attrs["p256dh"] || attrs[:p256dh] || keys["p256dh"]
    auth = attrs["auth"] || attrs[:auth] || keys["auth"]
    token = attrs["token"] || attrs[:token]

    params = %{
      workspace_id: user.workspace_id,
      user_id: user.id,
      session_id: session_id,
      device_id: device_id,
      device_label: String.slice(to_string(device_label), 0, 120),
      platform: platform,
      endpoint: endpoint,
      p256dh: p256dh,
      auth: auth,
      token: token,
      user_agent: user_agent && String.slice(user_agent, 0, 256),
      last_seen_at: now,
      last_error: nil
    }

    changeset = PushSubscription.changeset(%PushSubscription{}, params)

    if changeset.valid? do
      token_hash = Ecto.Changeset.get_field(changeset, :token_hash)

      existing =
        Repo.get_by(PushSubscription,
          workspace_id: user.workspace_id,
          user_id: user.id,
          token_hash: token_hash
        )

      res =
        if existing do
          existing
          |> PushSubscription.changeset(params)
          |> Repo.update()
        else
          Repo.insert(changeset)
        end

      case res do
        {:ok, sub} -> {:ok, serialize_subscription(sub)}
        {:error, cs} -> {:error, cs}
      end
    else
      {:error, changeset}
    end
  end

  def delete_subscription(%WorkspaceUser{} = user, subscription_id) do
    with {:ok, _uuid} <- Ecto.UUID.cast(subscription_id) do
      {deleted, _} =
        from(s in PushSubscription,
          where:
            s.id == ^subscription_id and
              s.workspace_id == ^user.workspace_id and
              s.user_id == ^user.id
        )
        |> Repo.delete_all()

      if deleted > 0, do: :ok, else: {:error, :not_found}
    else
      _ -> {:error, :not_found}
    end
  end

  # -- Date reminders ----------------------------------------------------------

  def list_date_reminders(%WorkspaceUser{} = user, table_id) do
    with {:ok, _uuid} <- Ecto.UUID.cast(table_id),
         %Block{type: :table, alive: true} = table <-
           Repo.get_by(Block, id: table_id, workspace_id: user.workspace_id),
         true <- Authz.can?(user, :view, table) do
      reminders =
        Repo.all(
          from r in DateReminder,
            where:
              r.workspace_id == ^user.workspace_id and
                r.user_id == ^user.id and
                r.table_id == ^table_id and
                is_nil(r.cancelled_at)
        )

      {:ok, Enum.map(reminders, &serialize_reminder/1)}
    else
      false -> {:error, :forbidden}
      _ -> {:error, :not_found}
    end
  end

  def set_date_reminder(%WorkspaceUser{} = user, table_id, row_id, field_id, attrs)
      when is_map(attrs) do
    with {:ok, _} <- Ecto.UUID.cast(table_id),
         {:ok, _} <- Ecto.UUID.cast(row_id),
         {:ok, _} <- Ecto.UUID.cast(field_id),
         %Block{type: :table, alive: true} = table <-
           Repo.get_by(Block, id: table_id, workspace_id: user.workspace_id),
         true <- Authz.can?(user, :view, table),
         %Field{type: :datetime} <-
           Repo.get_by(Field, id: field_id, table_id: table_id, workspace_id: user.workspace_id),
         %Row{alive: true} = row <-
           Repo.get_by(Row, id: row_id, table_id: table_id, workspace_id: user.workspace_id),
         {:ok, target_at} <- resolve_target_datetime(row, field_id, attrs),
         {:ok, offset_minutes} <- parse_offset_minutes(attrs) do
      existing =
        Repo.get_by(DateReminder,
          workspace_id: user.workspace_id,
          user_id: user.id,
          table_id: table_id,
          row_id: row_id,
          field_id: field_id
        ) || %DateReminder{}

      params = %{
        workspace_id: user.workspace_id,
        user_id: user.id,
        table_id: table_id,
        row_id: row_id,
        field_id: field_id,
        target_at: target_at,
        offset_minutes: offset_minutes,
        fired_at: nil,
        cancelled_at: nil
      }

      changeset = DateReminder.changeset(existing, params)

      case Repo.insert_or_update(changeset) do
        {:ok, reminder} -> {:ok, serialize_reminder(reminder)}
        {:error, cs} -> {:error, cs}
      end
    else
      false -> {:error, :forbidden}
      {:error, reason} -> {:error, reason}
      _ -> {:error, :not_found}
    end
  end

  def delete_date_reminder(%WorkspaceUser{} = user, table_id, row_id, field_id) do
    with {:ok, _} <- Ecto.UUID.cast(table_id),
         {:ok, _} <- Ecto.UUID.cast(row_id),
         {:ok, _} <- Ecto.UUID.cast(field_id) do
      now = DateTime.utc_now()

      from(r in DateReminder,
        where:
          r.workspace_id == ^user.workspace_id and
            r.user_id == ^user.id and
            r.table_id == ^table_id and
            r.row_id == ^row_id and
            r.field_id == ^field_id
      )
      |> Repo.update_all(set: [cancelled_at: now, updated_at: now])

      :ok
    else
      _ -> {:error, :not_found}
    end
  end

  @doc """
  Keeps reminders in sync when a datetime cell value is edited or cleared.
  """
  def sync_date_reminders_for_cell(workspace_id, table_id, row_id, field_id, epoch_ms) do
    now = DateTime.utc_now()

    case epoch_ms do
      nil ->
        from(r in DateReminder,
          where:
            r.workspace_id == ^workspace_id and
              r.table_id == ^table_id and
              r.row_id == ^row_id and
              r.field_id == ^field_id and
              is_nil(r.cancelled_at)
        )
        |> Repo.update_all(set: [cancelled_at: now, updated_at: now])

      ms when is_integer(ms) ->
        case DateTime.from_unix(ms * 1_000, :microsecond) do
          {:ok, target_at} ->
            reminders =
              Repo.all(
                from r in DateReminder,
                  where:
                    r.workspace_id == ^workspace_id and
                      r.table_id == ^table_id and
                      r.row_id == ^row_id and
                      r.field_id == ^field_id and
                      is_nil(r.cancelled_at)
              )

            Enum.each(reminders, fn reminder ->
              fire_at = DateTime.add(target_at, -reminder.offset_minutes * 60, :second)
              fired_at = if DateTime.compare(fire_at, now) == :gt, do: nil, else: reminder.fired_at

              reminder
              |> Ecto.Changeset.change(target_at: target_at, fire_at: fire_at, fired_at: fired_at)
              |> Repo.update()
            end)

          _ ->
            :ok
        end

      _ ->
        :ok
    end

    :ok
  end

  @doc "Those of the cells `{table_id, row_id, field_id}` that have an active reminder."
  def cells_with_date_reminders(_workspace_id, []), do: MapSet.new()

  def cells_with_date_reminders(workspace_id, cells) do
    row_ids = cells |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

    Repo.all(
      from r in DateReminder,
        where:
          r.workspace_id == ^workspace_id and r.row_id in ^row_ids and is_nil(r.cancelled_at),
        select: {r.table_id, r.row_id, r.field_id}
    )
    |> MapSet.new()
    |> MapSet.intersection(MapSet.new(cells))
  end

  @doc "Cancels any active reminders on deleted table rows, `{table_id, row_id}`."
  def cancel_date_reminders_for_rows(workspace_id, rows) do
    now = DateTime.utc_now()

    for {table_id, row_ids} <- Enum.group_by(rows, &elem(&1, 0), &elem(&1, 1)) do
      from(r in DateReminder,
        where:
          r.workspace_id == ^workspace_id and
            r.table_id == ^table_id and
            r.row_id in ^row_ids and
            is_nil(r.cancelled_at)
      )
      |> Repo.update_all(set: [cancelled_at: now, updated_at: now])
    end

    :ok
  end

  @doc """
  Claims and fires due date reminders (called every minute by `Backend.Workflows.ReminderDispatch`).
  Returns `%{fired: integer(), skipped: integer()}`.
  """
  def fire_due_reminders(opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    limit = Keyword.get(opts, :limit, 200)

    {:ok, claimed} =
      Repo.transaction(fn ->
        due =
          Repo.all(
            from r in DateReminder,
              where: is_nil(r.fired_at) and is_nil(r.cancelled_at) and r.fire_at <= ^now,
              order_by: [asc: r.fire_at],
              limit: ^limit,
              lock: "FOR UPDATE SKIP LOCKED"
          )

        ids = Enum.map(due, & &1.id)

        if ids != [] do
          from(r in DateReminder, where: r.id in ^ids)
          |> Repo.update_all(set: [fired_at: now, updated_at: now])
        end

        due
      end)

    Enum.reduce(claimed, %{fired: 0, skipped: 0}, fn reminder, acc ->
      case fire_single_reminder(reminder) do
        :fired -> %{acc | fired: acc.fired + 1}
        :skipped -> %{acc | skipped: acc.skipped + 1}
      end
    end)
  end

  defp fire_single_reminder(%DateReminder{} = reminder) do
    with %WorkspaceUser{status: "active"} = user <-
           Repo.get_by(WorkspaceUser, id: reminder.user_id, workspace_id: reminder.workspace_id),
         %Block{type: :table, alive: true} = table <-
           Repo.get_by(Block, id: reminder.table_id, workspace_id: reminder.workspace_id),
         true <- Authz.can?(user, :view, table),
         %Row{alive: true} = row <-
           Repo.get_by(Row,
             id: reminder.row_id,
             table_id: reminder.table_id,
             workspace_id: reminder.workspace_id
           ),
         %Field{} = field <-
           Repo.get_by(Field,
             id: reminder.field_id,
             table_id: reminder.table_id,
             workspace_id: reminder.workspace_id
           ) do
      row_title = row_title_for(table, row)
      offset_label = format_offset(reminder.offset_minutes)

      case notify(%{
             workspace_id: reminder.workspace_id,
             recipient_id: reminder.user_id,
             actor_id: nil,
             allow_self: true,
             kind: "date_reminder",
             resource_type: "table_row",
             resource_id: reminder.row_id,
             target_url: "/p/#{reminder.table_id}?row=#{reminder.row_id}",
             title: "Reminder: #{row_title}",
             body: "#{field.name} (#{offset_label})",
             metadata: %{
               "tableId" => reminder.table_id,
               "rowId" => reminder.row_id,
               "fieldId" => reminder.field_id,
               "reminderId" => reminder.id,
               "targetAt" => DateTime.to_iso8601(reminder.target_at),
               "offsetMinutes" => reminder.offset_minutes
             }
           }) do
        {:ok, _} -> :fired
        _ -> :skipped
      end
    else
      _ -> :skipped
    end
  end

  defp row_title_for(%Block{} = table, %Row{} = row) do
    cell_title = String.trim(row.title || "")

    if cell_title != "" do
      cell_title
    else
      table_title = extract_block_text(table)
      if table_title != "", do: "Item in #{table_title}", else: "Untitled item"
    end
  end

  defp format_offset(0), do: "at time"
  defp format_offset(15), do: "in 15 min"
  defp format_offset(60), do: "in 1 hour"
  defp format_offset(1440), do: "in 1 day"
  defp format_offset(10080), do: "in 1 week"
  defp format_offset(m), do: "in #{m} min"

  defp resolve_target_datetime(%Row{} = row, field_id, attrs) do
    raw =
      case attrs["targetAt"] || attrs[:target_at] do
        val when is_integer(val) -> val
        val when is_binary(val) -> parse_iso_or_int(val)
        _ -> Map.get(row.cell_values || %{}, field_id)
      end

    case raw do
      %DateTime{} = dt ->
        {:ok, dt}

      ms when is_integer(ms) ->
        case DateTime.from_unix(ms * 1_000, :microsecond) do
          {:ok, dt} -> {:ok, dt}
          _ -> {:error, :invalid_date}
        end

      _ ->
        {:error, :missing_date}
    end
  end

  defp parse_iso_or_int(str) do
    case Integer.parse(str) do
      {int, ""} ->
        int

      _ ->
        case DateTime.from_iso8601(str) do
          {:ok, dt, _} -> dt
          _ -> nil
        end
    end
  end

  defp parse_offset_minutes(attrs) do
    raw = attrs["offsetMinutes"] || attrs[:offset_minutes] || 0

    val =
      cond do
        is_integer(raw) -> raw
        is_binary(raw) ->
          case Integer.parse(raw) do
            {i, ""} -> i
            _ -> :invalid
          end
        true -> :invalid
      end

    if val in DateReminder.allowed_offsets() do
      {:ok, val}
    else
      {:error, :invalid_offset}
    end
  end

  # -- Authorization checks on live notifications ------------------------------

  def can_view_notification?(%WorkspaceUser{} = user, %Notification{} = n) do
    meta = n.metadata || %{}

    case n.resource_type do
      type when type in ["page", "branch"] ->
        page_id = meta["pageId"] || meta["page_id"] || n.resource_id

        case Repo.get_by(Block, id: page_id, workspace_id: user.workspace_id) do
          %Block{alive: true} = block -> Authz.can?(user, :view, block)
          _ -> false
        end

      "table_row" ->
        table_id = meta["tableId"] || meta["table_id"]

        cond do
          is_binary(table_id) ->
            case Repo.get_by(Block, id: table_id, workspace_id: user.workspace_id) do
              %Block{alive: true} = table ->
                row_alive? =
                  Repo.exists?(
                    from r in Row,
                      where:
                        r.id == ^n.resource_id and
                          r.table_id == ^table_id and
                          r.workspace_id == ^user.workspace_id and
                          r.alive == true
                  )

                row_alive? and Authz.can?(user, :view, table)

              _ ->
                false
            end

          true ->
            case Repo.get_by(Block, id: n.resource_id, workspace_id: user.workspace_id) do
              %Block{alive: true} = block -> Authz.can?(user, :view, block)
              _ -> false
            end
        end

      type when type in ["message", "conversation"] ->
        conv_id = meta["conversationId"] || meta["conversation_id"] || n.resource_id

        case Repo.get_by(Conversation, id: conv_id, workspace_id: user.workspace_id) do
          %Conversation{} = conv -> Authz.can_conversation?(user, :view, conv)
          _ -> false
        end

      "agent_session" ->
        case Agents.get_session(n.resource_id) do
          %Agents.Session{workspace_id: ws_id} = session when ws_id == user.workspace_id ->
            Agents.visible?(user, session)

          _ ->
            false
        end

      _ ->
        false
    end
  end

  # -- Serialization -----------------------------------------------------------

  def serialize_notification(%Notification{} = n) do
    actor =
      case n.actor do
        %WorkspaceUser{} = a -> %{id: a.id, name: a.name, email: a.email}
        _ -> nil
      end

    %{
      id: n.id,
      kind: n.kind,
      resourceType: n.resource_type,
      resourceId: n.resource_id,
      targetUrl: n.target_url,
      title: n.title,
      body: n.body || "",
      metadata: n.metadata || %{},
      actor: actor,
      readAt: n.read_at && DateTime.to_iso8601(n.read_at),
      archivedAt: n.archived_at && DateTime.to_iso8601(n.archived_at),
      snoozedUntil: n.snoozed_until && DateTime.to_iso8601(n.snoozed_until),
      pushedAt: n.pushed_at && DateTime.to_iso8601(n.pushed_at),
      insertedAt: n.inserted_at && DateTime.to_iso8601(n.inserted_at)
    }
  end

  def serialize_preference(%Preference{} = pref) do
    %{
      pushMode: pref.push_mode,
      quietHoursEnabled: pref.quiet_hours_enabled == true,
      quietHoursStart: pref.quiet_hours_start,
      quietHoursEnd: pref.quiet_hours_end,
      timezone: pref.timezone,
      channels: Preference.merged_channels(pref)
    }
  end

  def serialize_subscription(%PushSubscription{} = sub) do
    %{
      id: sub.id,
      deviceId: sub.device_id,
      deviceLabel: sub.device_label,
      platform: sub.platform,
      lastSeenAt: sub.last_seen_at && DateTime.to_iso8601(sub.last_seen_at),
      lastError: sub.last_error,
      insertedAt: sub.inserted_at && DateTime.to_iso8601(sub.inserted_at)
    }
  end

  def serialize_reminder(%DateReminder{} = r) do
    %{
      id: r.id,
      tableId: r.table_id,
      rowId: r.row_id,
      fieldId: r.field_id,
      targetAt: DateTime.to_iso8601(r.target_at),
      offsetMinutes: r.offset_minutes,
      fireAt: DateTime.to_iso8601(r.fire_at),
      firedAt: r.fired_at && DateTime.to_iso8601(r.fired_at)
    }
  end

  # -- Helpers -----------------------------------------------------------------

  def extract_block_text(%Block{text_spans: spans}) when is_list(spans) do
    spans
    |> Enum.map_join("", fn
      %{"insert" => text} when is_binary(text) -> text
      _ -> ""
    end)
    |> String.trim()
  end

  def extract_block_text(_), do: ""

  defp normalize_tab(t) when t in ["inbox", "unread", "snoozed", "archived"], do: t
  defp normalize_tab(_), do: "inbox"

  defp clamp_limit(limit) when is_integer(limit), do: max(1, min(limit, @max_limit))

  defp clamp_limit(limit) when is_binary(limit) do
    case Integer.parse(limit) do
      {n, ""} -> clamp_limit(n)
      _ -> @default_limit
    end
  end

  defp clamp_limit(_), do: @default_limit

  defp fetch_attr(map, key, default \\ nil) do
    case Map.fetch(map, key) do
      {:ok, val} -> val
      :error -> Map.get(map, Atom.to_string(key), default)
    end
  end

  defp fetch_bool(map, keys) do
    Enum.find_value(keys, fn k ->
      case Map.fetch(map, k) do
        {:ok, v} when is_boolean(v) -> {:found, v}
        _ -> nil
      end
    end)
    |> case do
      {:found, v} -> v
      nil -> nil
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)

  defp truncate(str, max) when is_binary(str) do
    str = String.trim(str)
    if String.length(str) > max, do: String.slice(str, 0, max - 1) <> "…", else: str
  end

  defp truncate(_, _), do: ""

  defp default_device_label("ios", _), do: "iOS Device"
  defp default_device_label("android", _), do: "Android Device"

  defp default_device_label("web", ua) when is_binary(ua) do
    cond do
      String.contains?(ua, "Firefox") -> "Firefox Browser"
      String.contains?(ua, "Edg/") -> "Edge Browser"
      String.contains?(ua, "Chrome") -> "Chrome Browser"
      String.contains?(ua, "Safari") -> "Safari Browser"
      true -> "Web Browser"
    end
  end

  defp default_device_label(_, _), do: "Browser"
end
