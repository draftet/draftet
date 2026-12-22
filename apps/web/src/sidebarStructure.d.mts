import type { SidebarSection, StoredBlock } from "db-js";

export function patchStructure(current: StoredBlock[], ids: string[], found: StoredBlock[]): StoredBlock[];

export function withSpaceRoots(sections: SidebarSection[], blocks: StoredBlock[]): SidebarSection[];
