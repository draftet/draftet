export async function createInlineTableRow({ createRow, getDraft, setTitle, reload }) {
  const rowId = await createRow();
  let persistedTitle = "";

  while (true) {
    const title = getDraft();
    if (title !== persistedTitle) {
      await setTitle(rowId, title);
      persistedTitle = title;
    }

    await reload();
    if (getDraft() === persistedTitle) break;
  }

  return rowId;
}
