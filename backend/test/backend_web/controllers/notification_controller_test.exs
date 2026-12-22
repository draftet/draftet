defmodule BackendWeb.NotificationControllerTest do
  use BackendWeb.ConnCase, async: false

  import Ecto.Query

  alias Backend.{Messages, Notifications, Operations, Permissions, Repo}
  alias Backend.Accounts.WorkspaceSession
  alias Backend.Blocks.Block
  alias Backend.Notifications.{ClientActivity, DateReminder, Preference, Push, PushSubscription, Vapid}
  alias Backend.Notifications.Push.WebPush
  alias Backend.Tables.{Field, Row}

  setup %{conn: conn} do
    %{user: owner, workspace: workspace, conn: owner_conn, token: owner_token} =
      register_and_log_in_user(conn, %{name: "Owner"})

    %{user: member, conn: member_conn, token: member_token} =
      register_and_log_in_user(build_conn(), %{workspace: workspace, name: "Member"})

    root = Backend.Blocks.create_root_page!(workspace, owner, "Welcome")

    {:ok,
     conn: owner_conn,
     member_conn: member_conn,
     owner: owner,
     member: member,
     workspace: workspace,
     root: root,
     owner_token: owner_token,
     member_token: member_token}
  end

  defp submit_ops!(workspace, user, ops) do
    Operations.submit!(
      %{
        "workspaceId" => workspace.id,
        "requestId" => Ecto.UUID.generate(),
        "deviceId" => "test-device",
        "transactions" => [
          %{
            "clientTransactionId" => Ecto.UUID.generate(),
            "clientCreatedAt" => DateTime.to_iso8601(DateTime.utc_now()),
            "operations" => ops
          }
        ]
      },
      user
    )
  end

  defp create_shared_table!(workspace, owner) do
    space = Permissions.first_shared_space!(workspace.id)
    table_id = Ecto.UUID.generate()

    submit_ops!(workspace, owner, [
      %{
        "command" => "set",
        "pointer" => %{"table" => "block", "id" => table_id, "workspaceId" => workspace.id},
        "path" => [],
        "args" => %{
          "id" => table_id,
          "type" => "table",
          "workspace_id" => workspace.id,
          "space_id" => space.id,
          "parent_id" => nil,
          "alive" => true,
          "children" => [],
          "properties" => %{}
        }
      }
    ])

    person_field_id = Ecto.UUID.generate()
    date_field_id = Ecto.UUID.generate()

    submit_ops!(workspace, owner, [
      %{
        "command" => "createTableField",
        "pointer" => %{"table" => "table_field", "id" => person_field_id, "workspaceId" => workspace.id},
        "path" => [],
        "args" => %{
          "tableId" => table_id,
          "name" => "Assignee",
          "type" => "person",
          "rank" => "b",
          "config" => %{"cardinality" => "many"}
        }
      },
      %{
        "command" => "createTableField",
        "pointer" => %{"table" => "table_field", "id" => date_field_id, "workspaceId" => workspace.id},
        "path" => [],
        "args" => %{
          "tableId" => table_id,
          "name" => "Due",
          "type" => "datetime",
          "rank" => "c",
          "config" => %{"includeTime" => true}
        }
      }
    ])

    row_id = Ecto.UUID.generate()
    title_field = Repo.one!(from f in Field, where: f.table_id == ^table_id and f.type == :title, limit: 1)

    submit_ops!(workspace, owner, [
      %{
        "command" => "createTableRow",
        "pointer" => %{"table" => "table_row", "id" => row_id, "workspaceId" => workspace.id},
        "path" => [],
        "args" => %{"tableId" => table_id, "rank" => 1}
      },
      %{
        "command" => "setTableCell",
        "pointer" => %{"table" => "table_row", "id" => row_id, "workspaceId" => workspace.id},
        "path" => [],
        "args" => %{
          "tableId" => table_id,
          "rowId" => row_id,
          "fieldId" => title_field.id,
          "value" => "Ship push notifications"
        }
      }
    ])

    %{
      table: Repo.get!(Block, table_id),
      row: Repo.get!(Row, row_id),
      person_field: Repo.get!(Field, person_field_id),
      date_field: Repo.get!(Field, date_field_id)
    }
  end

  test "inbox lifecycle: list, unread count, read/unread, snooze, archive, mark-all-read, wakeup", %{
    conn: owner_conn,
    member_conn: member_conn,
    owner: owner,
    member: member,
    workspace: workspace,
    root: root
  } do
    {:ok, n1} =
      Notifications.notify(%{
        workspace_id: workspace.id,
        recipient_id: member.id,
        actor_id: owner.id,
        kind: "page_mention",
        resource_type: "page",
        resource_id: root.id,
        target_url: "/p/#{root.id}",
        title: "Owner mentioned you in Welcome",
        body: "Please review this section",
        metadata: %{"pageId" => root.id}
      })

    {:ok, n2} =
      Notifications.notify(%{
        workspace_id: workspace.id,
        recipient_id: member.id,
        actor_id: owner.id,
        kind: "resource_shared",
        resource_type: "page",
        resource_id: root.id,
        target_url: "/p/#{root.id}",
        title: "Owner shared Welcome with you",
        body: "Granted editor permission",
        metadata: %{"pageId" => root.id}
      })

    # List inbox
    resp = member_conn |> get("/api/notifications?tab=inbox") |> json_response(200)
    assert resp["unreadCount"] == 2
    assert Enum.map(resp["notifications"], & &1["id"]) |> MapSet.new() == MapSet.new([n1.id, n2.id])

    # Kind filter
    filtered = member_conn |> get("/api/notifications?tab=inbox&kind=page_mention") |> json_response(200)
    assert length(filtered["notifications"]) == 1
    assert hd(filtered["notifications"])["id"] == n1.id

    # Mark read & unread
    read_resp = member_conn |> post("/api/notifications/#{n1.id}/read") |> json_response(200)
    assert read_resp["unreadCount"] == 1
    assert read_resp["notification"]["readAt"] != nil

    unread_tab = member_conn |> get("/api/notifications?tab=unread") |> json_response(200)
    assert Enum.map(unread_tab["notifications"], & &1["id"]) == [n2.id]

    unread_resp = member_conn |> post("/api/notifications/#{n1.id}/unread") |> json_response(200)
    assert unread_resp["unreadCount"] == 2

    # Snooze n1
    future_iso = DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.to_iso8601()
    snooze_resp = member_conn |> post("/api/notifications/#{n1.id}/snooze", %{until: future_iso}) |> json_response(200)
    assert snooze_resp["unreadCount"] == 1
    assert snooze_resp["notification"]["snoozedUntil"] != nil

    snoozed_tab = member_conn |> get("/api/notifications?tab=snoozed") |> json_response(200)
    assert Enum.map(snoozed_tab["notifications"], & &1["id"]) == [n1.id]

    # Archive n2
    arch_resp = member_conn |> post("/api/notifications/#{n2.id}/archive") |> json_response(200)
    assert arch_resp["unreadCount"] == 0
    archived_tab = member_conn |> get("/api/notifications?tab=archived") |> json_response(200)
    assert Enum.map(archived_tab["notifications"], & &1["id"]) == [n2.id]

    # Unarchive & mark all read
    member_conn |> post("/api/notifications/#{n2.id}/unarchive") |> json_response(200)
    member_conn |> post("/api/notifications/#{n2.id}/unread") |> json_response(200)
    all_read = member_conn |> post("/api/notifications/read-all") |> json_response(200)
    assert all_read["markedCount"] == 1
    assert all_read["unreadCount"] == 0

    # Wakeup endpoint: member can fetch their own notification, owner cannot
    wakeup_ok = member_conn |> get("/api/notifications/wakeup/#{n2.id}") |> json_response(200)
    assert wakeup_ok["notification"]["id"] == n2.id
    assert wakeup_ok["notification"]["title"] == "Owner shared Welcome with you"

    owner_conn |> get("/api/notifications/wakeup/#{n2.id}") |> json_response(404)
  end

  test "preferences CRUD, quiet hours evaluation, and push subscription cascade on session delete", %{
    member_conn: member_conn,
    member: member,
    member_token: member_token
  } do
    # Default preferences
    pref_resp = member_conn |> get("/api/notifications/preferences") |> json_response(200)
    assert pref_resp["preferences"]["pushMode"] == "smart"
    assert pref_resp["preferences"]["quietHoursEnabled"] == false

    # Update preferences
    updated =
      member_conn
      |> patch("/api/notifications/preferences", %{
        pushMode: "always",
        quietHoursEnabled: true,
        quietHoursStart: "22:00",
        quietHoursEnd: "08:00",
        timezone: "UTC",
        channels: %{"agent_session" => %{"inbox" => true, "push" => false}}
      })
      |> json_response(200)

    assert updated["preferences"]["pushMode"] == "always"
    assert updated["preferences"]["quietHoursEnabled"] == true
    assert updated["preferences"]["channels"]["agent_session"]["push"] == false

    pref_struct = %Preference{
      quiet_hours_enabled: true,
      quiet_hours_start: "22:00",
      quiet_hours_end: "08:00",
      timezone: "UTC"
    }

    assert Push.in_quiet_hours?(pref_struct, ~U[2026-12-21 23:30:00Z])
    assert Push.in_quiet_hours?(pref_struct, ~U[2026-12-22 07:15:00Z])
    refute Push.in_quiet_hours?(pref_struct, ~U[2026-12-22 14:00:00Z])

    # VAPID public key
    vapid_resp = member_conn |> get("/api/push/vapid-public-key") |> json_response(200)
    assert is_binary(vapid_resp["publicKey"])
    assert byte_size(Base.url_decode64!(vapid_resp["publicKey"], padding: false)) == 65

    # Register mobile push subscription tied to session
    sub_resp =
      member_conn
      |> post("/api/push/subscriptions", %{
        platform: "ios",
        deviceId: "iphone-1",
        deviceLabel: "My iPhone",
        token: "apns-token-abcdef123456"
      })
      |> json_response(201)

    sub_id = sub_resp["subscription"]["id"]
    list_resp = member_conn |> get("/api/push/subscriptions") |> json_response(200)
    assert Enum.map(list_resp["subscriptions"], & &1["id"]) == [sub_id]

    # Deleting the session must cascade-delete the push subscription
    {:ok, hashed} = WorkspaceSession.hash(member_token)
    Repo.delete_all(from s in WorkspaceSession, where: s.token == ^hashed)

    refute Repo.exists?(from s in PushSubscription, where: s.id == ^sub_id and s.user_id == ^member.id)
  end

  test "triggers: message mention, thread reply, task assignment, and date reminders", %{
    conn: owner_conn,
    member_conn: member_conn,
    owner: owner,
    member: member,
    workspace: workspace
  } do
    # 1. Message mention + thread reply
    {:ok, conv} = Messages.create_channel(owner, workspace.id)

    body = "Hey @Member check this out"

    {:ok, root_msg} =
      Messages.create_message(owner, conv.id, %{
        "body" => body,
        "mentions" => [%{"userId" => member.id, "start" => 4, "length" => 7}]
      })

    mention_notifs = Notifications.list(member, tab: "inbox", kind: "message_mention")
    assert length(mention_notifs) == 1
    assert hd(mention_notifs).resource_id == root_msg.id

    {:ok, thread} = Messages.create_thread(member, root_msg.id)
    {:ok, reply_msg} = Messages.create_message(member, thread.id, %{"body" => "Looking now!"})

    owner_replies = Notifications.list(owner, tab: "inbox", kind: "thread_reply")
    assert length(owner_replies) == 1
    assert hd(owner_replies).resource_id == reply_msg.id

    # 2. Task assignment via person cell
    %{table: table, row: row, person_field: person_field, date_field: date_field} =
      create_shared_table!(workspace, owner)

    submit_ops!(workspace, owner, [
      %{
        "command" => "setTableCell",
        "pointer" => %{"table" => "table_row", "id" => row.id, "workspaceId" => workspace.id},
        "path" => [],
        "args" => %{
          "tableId" => table.id,
          "rowId" => row.id,
          "fieldId" => person_field.id,
          "value" => [member.id]
        }
      }
    ])

    assigned_notifs = Notifications.list(member, tab: "inbox", kind: "task_assigned")
    assert length(assigned_notifs) == 1
    assert hd(assigned_notifs).title =~ "Ship push notifications"

    # 3. Date reminder creation, cell rescheduling, and cron firing
    due_dt = DateTime.utc_now() |> DateTime.add(10 * 60, :second) |> DateTime.truncate(:millisecond)
    due_ms = DateTime.to_unix(due_dt, :millisecond)

    submit_ops!(workspace, owner, [
      %{
        "command" => "setTableCell",
        "pointer" => %{"table" => "table_row", "id" => row.id, "workspaceId" => workspace.id},
        "path" => [],
        "args" => %{
          "tableId" => table.id,
          "rowId" => row.id,
          "fieldId" => date_field.id,
          "value" => due_ms
        }
      }
    ])

    rem_resp =
      member_conn
      |> put("/api/tables/#{table.id}/rows/#{row.id}/fields/#{date_field.id}/reminder", %{
        offsetMinutes: 15
      })
      |> json_response(200)

    assert rem_resp["reminder"]["offsetMinutes"] == 15

    # Because due_dt is 10m from now and offset is 15m before, fire_at is 5m ago -> due immediately!
    summary = Notifications.fire_due_reminders()
    assert summary.fired == 1

    reminder_notifs = Notifications.list(member, tab: "inbox", kind: "date_reminder")
    assert length(reminder_notifs) == 1
    assert hd(reminder_notifs).title == "Reminder: Ship push notifications"

    # Verify table reminders listing returns the fired reminder and owner has none
    owner_rem = owner_conn |> get("/api/tables/#{table.id}/reminders") |> json_response(200)
    assert owner_rem["reminders"] == []

    # Rescheduling the datetime cell to 2 hours in the future clears fired_at and updates fire_at
    new_due_ms = DateTime.utc_now() |> DateTime.add(7200, :second) |> DateTime.to_unix(:millisecond)

    submit_ops!(workspace, owner, [
      %{
        "command" => "setTableCell",
        "pointer" => %{"table" => "table_row", "id" => row.id, "workspaceId" => workspace.id},
        "path" => [],
        "args" => %{
          "tableId" => table.id,
          "rowId" => row.id,
          "fieldId" => date_field.id,
          "value" => new_due_ms
        }
      }
    ])

    updated_reminder = Repo.get!(DateReminder, rem_resp["reminder"]["id"])
    assert is_nil(updated_reminder.fired_at)
    assert DateTime.compare(updated_reminder.fire_at, DateTime.utc_now()) == :gt
  end

  test "syn ClientActivity smart routing: suppress when viewing target, delay when active elsewhere, immediate when away",
       %{workspace: workspace, member: member, root: root} do
    now = System.system_time(:millisecond)

    # 1. Offline / no clients -> immediate
    assert ClientActivity.decide(workspace.id, member.id, [root.id], now_ms: now, clients: []) ==
             :immediate

    # 2. Actively viewing target resource -> suppress
    viewing = [
      %{
        device_id: "dev-1",
        platform: "web",
        visible: true,
        active_resource_id: root.id,
        last_active_at: now - 5_000
      }
    ]

    assert ClientActivity.decide(workspace.id, member.id, [root.id], now_ms: now, clients: viewing) ==
             :suppress

    # 3. Actively viewing a different page -> 20s grace delay excluding active device
    elsewhere = [
      %{
        device_id: "dev-1",
        platform: "web",
        visible: true,
        active_resource_id: Ecto.UUID.generate(),
        last_active_at: now - 10_000
      }
    ]

    assert ClientActivity.decide(workspace.id, member.id, [root.id], now_ms: now, clients: elsewhere) ==
             {:delay, 20, ["dev-1"]}

    # 4. Tab hidden or idle > 3m -> immediate
    idle = [
      %{
        device_id: "dev-1",
        platform: "web",
        visible: true,
        active_resource_id: root.id,
        last_active_at: now - 200_000
      }
    ]

    assert ClientActivity.decide(workspace.id, member.id, [root.id], now_ms: now, clients: idle) ==
             :immediate
  end

  test "WebPush RFC 8291 encryption, VAPID ES256 signing, and Relay strict wakeup-only payload + 410 pruning",
       %{workspace: workspace, member: member, root: root} do
    # 1. WebPush crypto round-trip check
    {ua_pub, _ua_priv} = :crypto.generate_key(:ecdh, :prime256v1)
    auth = :crypto.strong_rand_bytes(16)
    p256dh_b64 = Base.url_encode64(ua_pub, padding: false)
    auth_b64 = Base.url_encode64(auth, padding: false)

    {:ok, encrypted} = WebPush.encrypt_payload(~s({"title":"Hello"}), p256dh_b64, auth_b64)
    # Header is 16 (salt) + 4 (rs) + 1 (idlen=65) + 65 (as_pub) = 86 bytes + ciphertext + 16-byte GCM tag
    assert byte_size(encrypted) > 102
    <<_salt::binary-size(16), 4096::32-big, 65::8, 4::8, _rest::binary>> = encrypted

    # 2. VAPID authorization header format
    keys = Vapid.get_or_create_keys!()
    header = Vapid.authorization_header("https://fcm.googleapis.com/fcm/send/abc", keys)
    assert String.starts_with?(header, "vapid t=")
    assert String.contains?(header, ", k=#{keys.public_key}")

    # 3. Relay strict wakeup-only payload: NEVER includes title/body/snippet
    {:ok, notif} =
      Notifications.notify(%{
        workspace_id: workspace.id,
        recipient_id: member.id,
        kind: "page_mention",
        resource_type: "page",
        resource_id: root.id,
        target_url: "/p/#{root.id}",
        title: "TOP SECRET TITLE",
        body: "TOP SECRET BODY",
        metadata: %{"pageId" => root.id}
      })

    {:ok, sub} =
      %PushSubscription{}
      |> PushSubscription.changeset(%{
        workspace_id: workspace.id,
        user_id: member.id,
        device_id: "ios-dev-1",
        device_label: "iPhone",
        platform: "ios",
        token: "stale-apns-token-xyz",
        last_seen_at: DateTime.utc_now()
      })
      |> Repo.insert()

    test_pid = self()

    mock_http = fn url, payload, headers ->
      send(test_pid, {:relay_request, url, payload, headers})
      {:ok, %{status: 410, body: %{"error" => "unregistered"}}}
    end

    {:ok, %{sent: 0, total: 1}} =
      Push.deliver_notification(notif.id,
        relay_url: "http://relay.local:4100",
        relay_auth_token: "relay-secret",
        http_client: mock_http
      )

    assert_received {:relay_request, "http://relay.local:4100/v1/push", payload, headers}
    assert payload["mode"] == "wakeup"
    assert payload["platform"] == "ios"
    assert payload["token"] == "stale-apns-token-xyz"
    assert payload["notificationId"] == notif.id
    assert payload["workspaceId"] == workspace.id
    assert Map.has_key?(payload, "serverUrl")
    refute Map.has_key?(payload, "title")
    refute Map.has_key?(payload, "body")
    refute Map.has_key?(payload, "targetUrl")
    assert {"authorization", "Bearer relay-secret"} in headers

    # Stale subscription must have been pruned on HTTP 410!
    refute Repo.get(PushSubscription, sub.id)
  end
end
