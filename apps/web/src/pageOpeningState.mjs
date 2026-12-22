export function nextPageOpeningTarget(current, pageId, mode = "side") {
  return {
    pageId,
    mode,
    requestId: (current?.requestId ?? 0) + 1,
  };
}

export function changePageOpeningMode(current, mode) {
  return current ? { ...current, mode } : null;
}
