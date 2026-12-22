export function createInlineTableRow(options: {
  createRow: () => Promise<string>;
  getDraft: () => string;
  setTitle: (rowId: string, title: string) => Promise<void>;
  reload: () => Promise<void>;
}): Promise<string>;
