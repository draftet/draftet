/**
 * The sidebar's tree after the pages `ids` changed: `found` are those of them still structure
 * pages, as stored. Keeps `current` itself when nothing the sidebar shows changed.
 */
export function patchStructure(current, ids, found) {
  const changed = new Set(ids);
  const foundById = new Map(found.map((block) => [block.id, block]));
  const currentById = new Map(current.map((block) => [block.id, block]));
  const different = [...changed].some((id) => {
    const before = currentById.get(id);
    const after = foundById.get(id);
    return before || after ? !before || !after || !sameInSidebar(before, after) : false;
  });
  if (!different) return current;

  const blocks = current.filter((block) => !changed.has(block.id) || foundById.has(block.id)).map((block) => foundById.get(block.id) ?? block);
  for (const block of found) if (!currentById.has(block.id)) blocks.push(block);
  return blocks;
}

/**
 * The sections with each space's items being its top-level pages in the structure: in the
 * order the server listed them, those it doesn't know yet after them.
 */
export function withSpaceRoots(sections, blocks) {
  const rootsBySpace = new Map();
  for (const block of blocks) {
    if (block.parentId !== null) continue;
    const roots = rootsBySpace.get(block.spaceId) ?? [];
    roots.push(block);
    rootsBySpace.set(block.spaceId, roots);
  }

  return sections.map((section) => {
    if (section.kind !== "space" || !section.spaceId) return section;
    const roots = rootsBySpace.get(section.spaceId) ?? [];
    const rootIds = new Set(roots.map((block) => block.id));
    const listed = section.items.filter((item) => rootIds.has(item.pageBlockId));
    const listedIds = new Set(listed.map((item) => item.pageBlockId));
    const added = roots
      .filter((block) => !listedIds.has(block.id))
      .map((block, index) => ({
        id: `space:${section.spaceId}:${block.id}`,
        sectionId: section.id,
        pageBlockId: block.id,
        rank: `z${index}`,
        addedAt: block.updatedAt ?? "",
        updatedAt: block.updatedAt ?? "",
        page: block,
      }));
    return added.length === 0 && listed.length === section.items.length ? section : { ...section, items: [...listed, ...added] };
  });
}

function sameInSidebar(a, b) {
  return (
    a.text === b.text &&
    a.type === b.type &&
    a.parentId === b.parentId &&
    a.spaceId === b.spaceId &&
    a.permissionMode === b.permissionMode &&
    a.children.length === b.children.length &&
    a.children.every((id, index) => id === b.children[index]) &&
    JSON.stringify(a.properties) === JSON.stringify(b.properties)
  );
}
