import React from "react";

/** A link to a page: a click opens it here, a middle or modified click opens it in a new tab. */
export function PageLink({
  pageId,
  onNavigate,
  ...props
}: Omit<React.AnchorHTMLAttributes<HTMLAnchorElement>, "href"> & {
  pageId: string;
  onNavigate: (pageId: string) => void;
}) {
  return (
    <a
      {...props}
      href={`/p/${encodeURIComponent(pageId)}`}
      onClick={(event) => {
        if (event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
        event.preventDefault();
        onNavigate(pageId);
      }}
    />
  );
}
