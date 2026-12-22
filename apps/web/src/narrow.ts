import React from "react";

/** Phones: one screen at a time (the sidebar is its own screen), no hover, touch-sized controls. */
const narrowQuery = "(max-width: 760px)";

export function useNarrow(): boolean {
  const [narrow, setNarrow] = React.useState(() => window.matchMedia(narrowQuery).matches);
  React.useEffect(() => {
    const query = window.matchMedia(narrowQuery);
    const changed = () => setNarrow(query.matches);
    query.addEventListener("change", changed);
    return () => query.removeEventListener("change", changed);
  }, []);
  return narrow;
}
