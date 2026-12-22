import type { SidebarLayout } from "db-js";

export function sectionKey(section: { kind: string; spaceId?: string | null }): string | null;
export function defaultOrder(keys: string[]): string[];
export function orderedKeys(keys: string[], layout: SidebarLayout | null | undefined): string[];
export function visibleKeys(keys: string[], layout: SidebarLayout | null | undefined): string[];
export function moveKeys(order: string[], moved: string[], target: string, position: "before" | "after"): string[];
export function toggleHidden(layout: SidebarLayout | null | undefined, key: string, hide: boolean): SidebarLayout;
export function withOrder(layout: SidebarLayout | null | undefined, order: string[]): SidebarLayout;
