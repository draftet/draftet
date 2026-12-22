// The order of the sidebar's sections and the hidden ones. Each section has a key: `tasks`,
// `agents`, `favorites`, `private`, `space:<id>`, `shared`, `recent`. The user's layout lists
// keys; sections it doesn't list yet (a new space) take their place in the default order.

/** The section's key, or null for one the layout doesn't arrange. */
export function sectionKey(section) {
  if (section.kind === "space") return section.spaceId ? `space:${section.spaceId}` : null;
  return section.kind;
}

/** The default order: navigation, the user's own sections, spaces, then what others share. */
export function defaultOrder(keys) {
  const rank = (key) =>
    key === "inbox" ? 0
      : key === "tasks" ? 1
      : key === "agents" ? 2
      : key === "favorites" ? 3
      : key === "private" ? 4
      : key.startsWith("space:") ? 5
      : key === "shared" ? 6
      : key === "recent" ? 7
      : 8;
  return keys.map((key, index) => ({ key, index })).sort((a, b) => rank(a.key) - rank(b.key) || a.index - b.index).map(({ key }) => key);
}

/**
 * The keys in the layout's order. A key the layout doesn't have goes right after the key before
 * it in the default order (or first).
 */
export function orderedKeys(keys, layout) {
  const available = new Set(keys);
  const order = (layout?.order ?? []).filter((key, index, all) => available.has(key) && all.indexOf(key) === index);
  const placed = new Set(order);
  const defaults = defaultOrder(keys);
  for (const [index, key] of defaults.entries()) {
    if (placed.has(key)) continue;
    const before = defaults.slice(0, index).reverse().find((candidate) => placed.has(candidate));
    order.splice(before ? order.indexOf(before) + 1 : 0, 0, key);
    placed.add(key);
  }
  return order;
}

/** The keys shown outside editing: in order, without the hidden ones. */
export function visibleKeys(keys, layout) {
  const hidden = new Set(layout?.hidden ?? []);
  return orderedKeys(keys, layout).filter((key) => !hidden.has(key));
}

/** The keys with `moved` placed before or after `target`. */
export function moveKeys(order, moved, target, position) {
  const movedSet = new Set(moved);
  const rest = order.filter((key) => !movedSet.has(key));
  const at = rest.indexOf(target);
  if (at === -1) return order;
  rest.splice(position === "before" ? at : at + 1, 0, ...order.filter((key) => movedSet.has(key)));
  return rest;
}

/** The layout with `key` hidden or shown. Keeps keys of sections not shown now, like a space that comes back. */
export function toggleHidden(layout, key, hide) {
  const hidden = (layout?.hidden ?? []).filter((candidate) => candidate !== key);
  return { order: [...(layout?.order ?? [])], hidden: hide ? [...hidden, key] : hidden };
}

/** The layout with the new order for the keys shown, keeping the rest it knew. */
export function withOrder(layout, order) {
  const shown = new Set(order);
  return { order: [...order, ...(layout?.order ?? []).filter((key) => !shown.has(key))], hidden: [...(layout?.hidden ?? [])] };
}
