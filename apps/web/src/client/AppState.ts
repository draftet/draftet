import { Context, Layer } from "effect";
import { useAppStore } from "../appStore";
import { useTableStore } from "../tableStore";

/**
 * The UI's stores, which services read and write: the session, sync status and access
 * (`appStore.ts`), and the tables views show (`tableStore.ts`).
 */
export class AppState extends Context.Service<AppState, {
  readonly app: typeof useAppStore;
  readonly tables: typeof useTableStore;
}>()("web/client/AppState") {
  static readonly layer = Layer.succeed(AppState, AppState.of({ app: useAppStore, tables: useTableStore }));
}
