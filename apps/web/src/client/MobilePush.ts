import { notificationService } from "../services";
import { useAppStore } from "../appStore";

type CapacitorPushPlugin = {
  requestPermissions(): Promise<{ receive: "granted" | "denied" | "prompt" }>;
  register(): Promise<void>;
  addListener(
    eventName: string,
    listenerFunc: (event: Record<string, unknown>) => void,
  ): Promise<{ remove(): Promise<void> }>;
};

type CapacitorWindow = Window & {
  Capacitor?: {
    isNativePlatform?: () => boolean;
    getPlatform?: () => string;
    Plugins?: {
      PushNotifications?: CapacitorPushPlugin;
    };
  };
};

export function getMobilePushPlatform(): "ios" | "android" | null {
  if (typeof window === "undefined") return null;
  const cap = (window as CapacitorWindow).Capacitor;
  if (!cap?.isNativePlatform?.()) return null;
  const platform = cap.getPlatform?.();
  if (platform === "ios" || platform === "android") return platform;
  return null;
}

/**
 * Wires Capacitor's native APNs/FCM push notifications when running inside the mobile shell.
 * Wakeup pushes carry only opaque IDs (`notificationId`, `workspaceId`); when received or
 * tapped, this bridge fetches the real notification directly from `/api/notifications/wakeup/:id`
 * and navigates to its `targetUrl`.
 */
export async function setupMobilePushWakeup(
  onNavigate: (targetUrl: string) => void,
): Promise<() => void> {
  const platform = getMobilePushPlatform();
  const plugin = (window as CapacitorWindow).Capacitor?.Plugins?.PushNotifications;
  if (!platform || !plugin) return () => undefined;

  const handles: Array<{ remove(): Promise<void> }> = [];

  const regHandle = await plugin.addListener("registration", (event) => {
    const token = typeof event.value === "string" ? event.value : null;
    if (!token) return;
    const deviceId = useAppStore.getState().auth.deviceId;
    void notificationService
      .createSubscription({
        platform,
        deviceId,
        deviceLabel: platform === "ios" ? "iPhone / iPad" : "Android Device",
        token,
      })
      .catch(() => undefined);
  });
  handles.push(regHandle);

  const handleWakeupData = async (data: Record<string, unknown>, navigate: boolean) => {
    const notificationId =
      typeof data.notificationId === "string"
        ? data.notificationId
        : typeof (data.draftet as Record<string, unknown> | undefined)?.notificationId === "string"
          ? ((data.draftet as Record<string, unknown>).notificationId as string)
          : null;

    if (!notificationId) return;

    try {
      const payload = await notificationService.wakeup(notificationId);
      useAppStore.getState().setUnreadNotificationsCount(payload.unreadCount);
      useAppStore.getState().bumpNotificationsVersion();
      if (navigate && payload.notification.targetUrl) {
        onNavigate(payload.notification.targetUrl);
      }
    } catch {
      if (navigate) onNavigate("/inbox");
    }
  };

  const recvHandle = await plugin.addListener("pushNotificationReceived", (event) => {
    const data = (event.data as Record<string, unknown> | undefined) ?? event;
    void handleWakeupData(data, false);
  });
  handles.push(recvHandle);

  const actionHandle = await plugin.addListener("pushNotificationActionPerformed", (event) => {
    const notification = (event.notification as Record<string, unknown> | undefined) ?? {};
    const data = (notification.data as Record<string, unknown> | undefined) ?? {};
    void handleWakeupData(data, true);
  });
  handles.push(actionHandle);

  const perm = await plugin.requestPermissions();
  if (perm.receive === "granted") {
    await plugin.register();
  }

  return () => {
    for (const handle of handles) {
      void handle.remove().catch(() => undefined);
    }
  };
}
