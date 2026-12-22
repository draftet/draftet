import { Context, Effect, Layer, Schema } from "effect";
import { Api } from "./Api";
import type { ClientError } from "./errors";
import {
  DateReminderResponse,
  DateRemindersResponse,
  NotificationMutationResponse,
  NotificationPreferencesResponse,
  NotificationReadAllResponse,
  NotificationsListResponse,
  NotificationUnreadCountResponse,
  PushSubscriptionResponse,
  PushSubscriptionsResponse,
  VapidPublicKeyResponse,
  type DateReminderItem,
  type NotificationItem,
  type NotificationKind,
  type NotificationPreferences,
  type PushSubscriptionItem,
} from "./schema";

export type NotificationTab = "inbox" | "unread" | "snoozed" | "archived";

export type ListNotificationsOptions = {
  tab?: NotificationTab;
  kind?: NotificationKind | null;
  limit?: number;
};

export type PushSubscriptionInput = {
  platform: "web" | "ios" | "android";
  deviceId: string;
  deviceLabel?: string;
  endpoint?: string;
  p256dh?: string;
  auth?: string;
  token?: string;
};

export type UpdateNotificationPreferencesInput = Partial<NotificationPreferences>;

const StatusResponse = Schema.Struct({ status: Schema.String });
const id = encodeURIComponent;

export class Notifications extends Context.Service<
  Notifications,
  {
    list(options?: ListNotificationsOptions): Effect.Effect<{ notifications: readonly NotificationItem[]; unreadCount: number }, ClientError>;
    unreadCount(): Effect.Effect<number, ClientError>;
    markRead(notificationId: string): Effect.Effect<{ notification: NotificationItem; unreadCount: number }, ClientError>;
    markUnread(notificationId: string): Effect.Effect<{ notification: NotificationItem; unreadCount: number }, ClientError>;
    markAllRead(): Effect.Effect<{ markedCount: number; unreadCount: number }, ClientError>;
    archive(notificationId: string): Effect.Effect<{ notification: NotificationItem; unreadCount: number }, ClientError>;
    unarchive(notificationId: string): Effect.Effect<{ notification: NotificationItem; unreadCount: number }, ClientError>;
    snooze(notificationId: string, untilIso: string): Effect.Effect<{ notification: NotificationItem; unreadCount: number }, ClientError>;
    wakeup(notificationId: string): Effect.Effect<{ notification: NotificationItem; unreadCount: number }, ClientError>;
    getPreferences(): Effect.Effect<NotificationPreferences, ClientError>;
    updatePreferences(input: UpdateNotificationPreferencesInput): Effect.Effect<NotificationPreferences, ClientError>;
    vapidPublicKey(): Effect.Effect<string, ClientError>;
    listSubscriptions(): Effect.Effect<readonly PushSubscriptionItem[], ClientError>;
    createSubscription(input: PushSubscriptionInput): Effect.Effect<PushSubscriptionItem, ClientError>;
    deleteSubscription(subscriptionId: string): Effect.Effect<void, ClientError>;
    listTableReminders(tableId: string): Effect.Effect<readonly DateReminderItem[], ClientError>;
    setDateReminder(
      tableId: string,
      rowId: string,
      fieldId: string,
      input: { offsetMinutes: number; targetAt?: number | string },
    ): Effect.Effect<DateReminderItem, ClientError>;
    deleteDateReminder(tableId: string, rowId: string, fieldId: string): Effect.Effect<void, ClientError>;
  }
>()("web/client/Notifications") {
  static readonly layer = Layer.effect(
    Notifications,
    Effect.gen(function* () {
      const api = yield* Api;
      return Notifications.of({
        list: (options = {}) =>
          api.json("GET", "/api/notifications", NotificationsListResponse, {
            query: {
              tab: options.tab ?? "inbox",
              kind: options.kind ?? undefined,
              limit: options.limit !== undefined ? String(options.limit) : undefined,
            },
            failure: "Failed to load notifications",
          }),

        unreadCount: () =>
          api
            .json("GET", "/api/notifications/unread-count", NotificationUnreadCountResponse, {
              failure: "Failed to load unread count",
            })
            .pipe(Effect.map((r) => r.unreadCount)),

        markRead: (notificationId) =>
          api.json("POST", `/api/notifications/${id(notificationId)}/read`, NotificationMutationResponse, {
            failure: "Failed to mark notification read",
          }),

        markUnread: (notificationId) =>
          api.json("POST", `/api/notifications/${id(notificationId)}/unread`, NotificationMutationResponse, {
            failure: "Failed to mark notification unread",
          }),

        markAllRead: () =>
          api.json("POST", "/api/notifications/read-all", NotificationReadAllResponse, {
            failure: "Failed to mark all notifications read",
          }),

        archive: (notificationId) =>
          api.json("POST", `/api/notifications/${id(notificationId)}/archive`, NotificationMutationResponse, {
            failure: "Failed to archive notification",
          }),

        unarchive: (notificationId) =>
          api.json("POST", `/api/notifications/${id(notificationId)}/unarchive`, NotificationMutationResponse, {
            failure: "Failed to unarchive notification",
          }),

        snooze: (notificationId, untilIso) =>
          api.json("POST", `/api/notifications/${id(notificationId)}/snooze`, NotificationMutationResponse, {
            body: { until: untilIso },
            failure: "Failed to snooze notification",
          }),

        wakeup: (notificationId) =>
          api.json("GET", `/api/notifications/wakeup/${id(notificationId)}`, NotificationMutationResponse, {
            failure: "Failed to fetch notification",
          }),

        getPreferences: () =>
          api
            .json("GET", "/api/notifications/preferences", NotificationPreferencesResponse, {
              failure: "Failed to load notification preferences",
            })
            .pipe(Effect.map((r) => r.preferences)),

        updatePreferences: (input) =>
          api
            .json("PATCH", "/api/notifications/preferences", NotificationPreferencesResponse, {
              body: input,
              failure: "Failed to save notification preferences",
            })
            .pipe(Effect.map((r) => r.preferences)),

        vapidPublicKey: () =>
          api
            .json("GET", "/api/push/vapid-public-key", VapidPublicKeyResponse, {
              failure: "Failed to load push public key",
            })
            .pipe(Effect.map((r) => r.publicKey)),

        listSubscriptions: () =>
          api
            .json("GET", "/api/push/subscriptions", PushSubscriptionsResponse, {
              failure: "Failed to load push devices",
            })
            .pipe(Effect.map((r) => r.subscriptions)),

        createSubscription: (input) =>
          api
            .json("POST", "/api/push/subscriptions", PushSubscriptionResponse, {
              body: input,
              failure: "Failed to register push device",
            })
            .pipe(Effect.map((r) => r.subscription)),

        deleteSubscription: (subscriptionId) =>
          api
            .json("DELETE", `/api/push/subscriptions/${id(subscriptionId)}`, StatusResponse, {
              failure: "Failed to remove push device",
            })
            .pipe(Effect.asVoid),

        listTableReminders: (tableId) =>
          api
            .json("GET", `/api/tables/${id(tableId)}/reminders`, DateRemindersResponse, {
              failure: "Failed to load reminders",
            })
            .pipe(Effect.map((r) => r.reminders)),

        setDateReminder: (tableId, rowId, fieldId, input) =>
          api
            .json(
              "PUT",
              `/api/tables/${id(tableId)}/rows/${id(rowId)}/fields/${id(fieldId)}/reminder`,
              DateReminderResponse,
              {
                body: input,
                failure: "Failed to save reminder",
              },
            )
            .pipe(Effect.map((r) => r.reminder)),

        deleteDateReminder: (tableId, rowId, fieldId) =>
          api
            .json(
              "DELETE",
              `/api/tables/${id(tableId)}/rows/${id(rowId)}/fields/${id(fieldId)}/reminder`,
              StatusResponse,
              {
                failure: "Failed to remove reminder",
              },
            )
            .pipe(Effect.asVoid),
      });
    }),
  );
}
