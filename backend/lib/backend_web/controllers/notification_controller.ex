defmodule BackendWeb.NotificationController do
  use BackendWeb, :controller

  alias Backend.Notifications

  def index(conn, params) do
    user = conn.assigns.current_user

    items =
      Notifications.list(user,
        tab: params["tab"] || "inbox",
        kind: params["kind"],
        limit: params["limit"]
      )

    unread_count = Notifications.unread_count(user)

    json(conn, %{
      status: "ok",
      notifications: Enum.map(items, &Notifications.serialize_notification/1),
      unreadCount: unread_count
    })
  end

  def unread_count(conn, _params) do
    user = conn.assigns.current_user
    json(conn, %{status: "ok", unreadCount: Notifications.unread_count(user)})
  end

  def mark_read(conn, %{"id" => id}) do
    user = conn.assigns.current_user

    case Notifications.mark_read(user, id) do
      {:ok, {notification, unread_count}} ->
        json(conn, %{
          status: "ok",
          notification: Notifications.serialize_notification(notification),
          unreadCount: unread_count
        })

      {:error, :not_found} ->
        conn |> put_status(:not_found) |> json(%{status: "error", error: "notification not found"})
    end
  end

  def mark_unread(conn, %{"id" => id}) do
    user = conn.assigns.current_user

    case Notifications.mark_unread(user, id) do
      {:ok, {notification, unread_count}} ->
        json(conn, %{
          status: "ok",
          notification: Notifications.serialize_notification(notification),
          unreadCount: unread_count
        })

      {:error, :not_found} ->
        conn |> put_status(:not_found) |> json(%{status: "error", error: "notification not found"})
    end
  end

  def mark_all_read(conn, _params) do
    user = conn.assigns.current_user
    {:ok, result} = Notifications.mark_all_read(user)
    json(conn, Map.put(result, :status, "ok"))
  end

  def archive(conn, %{"id" => id}) do
    user = conn.assigns.current_user

    case Notifications.archive(user, id) do
      {:ok, {notification, unread_count}} ->
        json(conn, %{
          status: "ok",
          notification: Notifications.serialize_notification(notification),
          unreadCount: unread_count
        })

      {:error, :not_found} ->
        conn |> put_status(:not_found) |> json(%{status: "error", error: "notification not found"})
    end
  end

  def unarchive(conn, %{"id" => id}) do
    user = conn.assigns.current_user

    case Notifications.unarchive(user, id) do
      {:ok, {notification, unread_count}} ->
        json(conn, %{
          status: "ok",
          notification: Notifications.serialize_notification(notification),
          unreadCount: unread_count
        })

      {:error, :not_found} ->
        conn |> put_status(:not_found) |> json(%{status: "error", error: "notification not found"})
    end
  end

  def snooze(conn, %{"id" => id} = params) do
    user = conn.assigns.current_user

    with raw when is_binary(raw) <- params["until"],
         {:ok, dt, _offset} <- DateTime.from_iso8601(raw) do
      case Notifications.snooze(user, id, dt) do
        {:ok, {notification, unread_count}} ->
          json(conn, %{
            status: "ok",
            notification: Notifications.serialize_notification(notification),
            unreadCount: unread_count
          })

        {:error, :not_found} ->
          conn
          |> put_status(:not_found)
          |> json(%{status: "error", error: "notification not found"})
      end
    else
      _ ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{status: "error", error: "valid ISO-8601 `until` timestamp required"})
    end
  end

  def wakeup(conn, %{"id" => id}) do
    user = conn.assigns.current_user

    case Notifications.get_wakeup_payload(user, id) do
      {:ok, payload} ->
        json(conn, Map.put(payload, :status, "ok"))

      {:error, :forbidden} ->
        conn |> put_status(:forbidden) |> json(%{status: "error", error: "forbidden"})

      {:error, :not_found} ->
        conn |> put_status(:not_found) |> json(%{status: "error", error: "notification not found"})
    end
  end

  def show_preferences(conn, _params) do
    user = conn.assigns.current_user
    json(conn, %{status: "ok", preferences: Notifications.get_preferences(user)})
  end

  def update_preferences(conn, params) do
    user = conn.assigns.current_user

    case Notifications.update_preferences(user, params) do
      {:ok, prefs} ->
        json(conn, %{status: "ok", preferences: prefs})

      {:error, %Ecto.Changeset{} = cs} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{status: "error", error: format_errors(cs)})
    end
  end

  def vapid_public_key(conn, _params) do
    json(conn, %{status: "ok", publicKey: Notifications.vapid_public_key()})
  end

  def list_subscriptions(conn, _params) do
    user = conn.assigns.current_user
    json(conn, %{status: "ok", subscriptions: Notifications.list_subscriptions(user)})
  end

  def create_subscription(conn, params) do
    user = conn.assigns.current_user
    session_id = conn.assigns[:current_session_id]
    user_agent = conn |> get_req_header("user-agent") |> List.first()

    case Notifications.upsert_subscription(user, session_id, params, user_agent) do
      {:ok, sub} ->
        conn
        |> put_status(:created)
        |> json(%{status: "ok", subscription: sub})

      {:error, %Ecto.Changeset{} = cs} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{status: "error", error: format_errors(cs)})
    end
  end

  def delete_subscription(conn, %{"id" => id}) do
    user = conn.assigns.current_user

    case Notifications.delete_subscription(user, id) do
      :ok ->
        json(conn, %{status: "ok"})

      {:error, :not_found} ->
        conn
        |> put_status(:not_found)
        |> json(%{status: "error", error: "push subscription not found"})
    end
  end

  def list_table_reminders(conn, %{"table_id" => table_id}) do
    user = conn.assigns.current_user

    case Notifications.list_date_reminders(user, table_id) do
      {:ok, reminders} ->
        json(conn, %{status: "ok", reminders: reminders})

      {:error, :forbidden} ->
        conn |> put_status(:forbidden) |> json(%{status: "error", error: "forbidden"})

      {:error, :not_found} ->
        conn |> put_status(:not_found) |> json(%{status: "error", error: "table not found"})
    end
  end

  def put_date_reminder(conn, %{
        "table_id" => table_id,
        "row_id" => row_id,
        "field_id" => field_id
      } = params) do
    user = conn.assigns.current_user

    case Notifications.set_date_reminder(user, table_id, row_id, field_id, params) do
      {:ok, reminder} ->
        json(conn, %{status: "ok", reminder: reminder})

      {:error, :forbidden} ->
        conn |> put_status(:forbidden) |> json(%{status: "error", error: "forbidden"})

      {:error, :not_found} ->
        conn |> put_status(:not_found) |> json(%{status: "error", error: "row or field not found"})

      {:error, reason} when reason in [:missing_date, :invalid_date, :invalid_offset] ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{status: "error", error: Atom.to_string(reason)})

      {:error, %Ecto.Changeset{} = cs} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{status: "error", error: format_errors(cs)})
    end
  end

  def delete_date_reminder(conn, %{
        "table_id" => table_id,
        "row_id" => row_id,
        "field_id" => field_id
      }) do
    user = conn.assigns.current_user

    case Notifications.delete_date_reminder(user, table_id, row_id, field_id) do
      :ok ->
        json(conn, %{status: "ok"})

      {:error, :not_found} ->
        conn |> put_status(:not_found) |> json(%{status: "error", error: "reminder not found"})
    end
  end

  defp format_errors(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {msg, opts} ->
      Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
    |> Enum.map_join(", ", fn {field, errs} -> "#{field} #{Enum.join(errs, ", ")}" end)
  end
end
