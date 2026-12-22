import { appIcons } from "../icons";
import { AppIcon } from "./AppIcon";

/** Opens the sidebar's screen on a phone. */
export function HomeButton({ onClick }: { onClick: () => void }) {
  return (
    <button className="home-button" type="button" aria-label="Pages" onClick={onClick}>
      <AppIcon icon={appIcons.chevronLeft} size={22} />
    </button>
  );
}
