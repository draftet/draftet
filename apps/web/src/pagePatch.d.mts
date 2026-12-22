import type { LocalSnapshot } from "db-js";
import type { PageBlockChanges } from "./localStore";

export function patchPage(snapshot: LocalSnapshot, changes: PageBlockChanges): LocalSnapshot;
