import type { PageOpenMode } from "./pageOpening";

export type PageOpeningTarget = {
  pageId: string;
  mode: PageOpenMode;
  requestId: number;
};

export function nextPageOpeningTarget(current: PageOpeningTarget | null, pageId: string, mode?: PageOpenMode): PageOpeningTarget;
export function changePageOpeningMode(current: PageOpeningTarget | null, mode: PageOpenMode): PageOpeningTarget | null;
