export const BRIDGE_SOURCE: "draftet-app";

export type AppBridgeUserGroup = { id: string; name: string };

export type AppBridgeContext = {
  user?: {
    id: string;
    name: string;
    email?: string;
    avatar?: string | null;
    canEdit: boolean;
    canManage: boolean;
    groups: readonly AppBridgeUserGroup[];
  } | null;
  props?: Record<string, unknown>;
  entry?: string;
  allowExternalImages?: boolean;
};

export function appDocument(html: string, themeCss: string, context?: AppBridgeContext): string;
