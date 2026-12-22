import { create } from "zustand";
import { changePageOpeningMode, nextPageOpeningTarget } from "./pageOpeningState.mjs";

export type PageOpenMode = "side" | "center" | "full";

type PageOpeningTarget = {
  pageId: string;
  mode: PageOpenMode;
  requestId: number;
};

type PageOpeningStore = {
  target: PageOpeningTarget | null;
  closePage(): void;
  openPage(pageId: string, mode?: PageOpenMode): void;
  setMode(mode: PageOpenMode): void;
};

export const usePageOpening = create<PageOpeningStore>((set) => ({
  target: null,
  closePage: () => set({ target: null }),
  openPage: (pageId, mode = "side") =>
    set((state) => ({ target: nextPageOpeningTarget(state.target, pageId, mode) })),
  setMode: (mode) =>
    set((state) => ({ target: changePageOpeningMode(state.target, mode) })),
}));
