/**
 * The page snapshot with the blocks a change touched (`changes`, from the local store's
 * `pageChanges`): changed ones replaced, new ones added, those no longer in the page dropped.
 * Untouched blocks stay the same objects, so what shows them doesn't render again. Returns
 * `snapshot` itself when nothing in it changed.
 */
export function patchPage(snapshot, changes) {
  const changed = new Map(changes.blocks.map((block) => [block.id, block]));
  const removed = new Set(changes.removed);
  const present = new Set(snapshot.blocks.map((block) => block.id));
  const touches = changes.root || changes.blocks.length > 0 || changes.removed.some((id) => present.has(id));
  if (!touches) return snapshot;

  const blocks = snapshot.blocks.filter((block) => !removed.has(block.id)).map((block) => changed.get(block.id) ?? block);
  for (const block of changes.blocks) if (!present.has(block.id)) blocks.push(block);
  return { ...snapshot, root: changes.root ?? snapshot.root, blocks };
}
