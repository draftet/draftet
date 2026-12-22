import type { AccessSnapshot } from "db-js";

export const capabilities = [
  "view",
  "comment",
  "post",
  "create_child",
  "edit_content",
  "delete_content",
  "edit_own_message",
  "delete_own_message",
  "manage_messages",
  "manage_resource",
  "manage_resource_permissions",
  "create_resource",
  "manage_space",
  "manage_space_members",
  "manage_space_roles",
  "invite_members",
  "manage_groups",
  "manage_roles",
  "manage_apps",
  "manage_workspace",
  "recover_content",
  "share_resource",
  "browse_member_directory",
] as const;

export type Capability = (typeof capabilities)[number];
export type AccessScopeType = "workspace" | "space" | "resource";

const capabilityBits = new Map<Capability, bigint>(
  capabilities.map((capability, index) => [capability, 1n << BigInt(index)]),
);

export function hasCapability(mask: string | undefined, capability: Capability): boolean {
  if (!mask) return false;
  const bit = capabilityBits.get(capability);
  if (bit === undefined) return false;

  try {
    return (BigInt(mask) & bit) !== 0n;
  } catch {
    return false;
  }
}

export function emptyAccessSnapshot(): AccessSnapshot {
  return { capabilitySchema: 1, workspace: "0x0", spaces: {}, resources: {} };
}
