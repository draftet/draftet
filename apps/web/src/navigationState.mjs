export function pageIdFromRoute(route) {
  const match = route.match(/^\/p\/([^/]+)$/);
  if (!match) return null;

  try {
    return decodeURIComponent(match[1]);
  } catch {
    return null;
  }
}

export function shouldShowPageLoading(route, loadedPageId) {
  const requestedPageId = pageIdFromRoute(route);
  return requestedPageId !== null && requestedPageId !== loadedPageId;
}
