import { useAppStore } from "../appStore";
import { appIcons } from "../icons";
import { AppIcon } from "./AppIcon";

/** Below the top bar while the page's offline edits are being merged; it can't be edited meanwhile. */
export function OfflineMergeBanner({ pageId }: { pageId: string }) {
  const merging = useAppStore((state) => state.sync.mergingPageIds.includes(pageId));
  if (!merging) return null;

  return (
    <div className="branch-banner" role="status">
      <AppIcon icon={appIcons.gitMerge} size={16} />
      <span className="branch-banner-text">Merging your offline changes…</span>
    </div>
  );
}
