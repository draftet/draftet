import { create } from "zustand";
import type { TableSyncResponse } from "./services";

type TableStore = {
  tables: Record<string, TableSyncResponse>;
  putTable(table: TableSyncResponse): void;
};

export const useTableStore = create<TableStore>((set) => ({
  tables: {},
  putTable: (table) =>
    set((state) => ({ tables: { ...state.tables, [table.tableId]: table } })),
}));
