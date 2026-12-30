import React from "react";

/** How far outside the scrolled area an element still counts as near. */
const MARGIN = "1000px 0px";

/** Tells elements in one scrolled area when they first come near its visible part. */
export type NearViewport = {
  /** Calls `onNear` once, when the element is near; returns how to stop waiting for it. */
  observe(element: HTMLElement, onNear: () => void): () => void;
};

export function createNearViewport(): NearViewport {
  const waiting = new Map<Element, () => void>();
  let observer: IntersectionObserver | null = null;

  function stop(element: Element) {
    if (!waiting.delete(element)) return;
    observer?.unobserve(element);
    if (waiting.size > 0) return;
    observer?.disconnect();
    observer = null;
  }

  return {
    observe(element, onNear) {
      // The margin only counts for the observer's own root, so that is the element scrolled in.
      observer ??= new IntersectionObserver(
        (entries) => {
          for (const entry of entries) {
            if (!entry.isIntersecting) continue;
            const near = waiting.get(entry.target);
            stop(entry.target);
            near?.();
          }
        },
        { root: scrollParent(element), rootMargin: MARGIN },
      );
      waiting.set(element, onNear);
      observer.observe(element);
      return () => stop(element);
    },
  };
}

export const NearViewportContext = React.createContext<NearViewport | null>(null);

/** Whether the element has been near the visible part of the page since it was mounted. */
export function useSeen(ref: React.RefObject<HTMLElement>): boolean {
  const near = React.useContext(NearViewportContext);
  const [seen, setSeen] = React.useState(near === null);
  React.useEffect(() => {
    if (near && ref.current) return near.observe(ref.current, () => setSeen(true));
  }, [near, ref]);
  return seen;
}

/** The element the page scrolls in. */
export function scrollParent(element: HTMLElement): HTMLElement | null {
  for (let parent = element.parentElement; parent; parent = parent.parentElement) {
    const { overflowY } = getComputedStyle(parent);
    if (overflowY === "auto" || overflowY === "scroll") return parent;
  }
  return null;
}
