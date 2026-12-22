import React from "react";

/** Whether this device keeps the sidebar's panel closed and the workspace rail hidden. */
export function useSidebarState(enabled: boolean) {
  const [panelClosed, setPanelClosed] = useStoredFlag("draftet.sidebar.panelClosed");
  const [railHidden, setRailHidden] = useStoredFlag("draftet.sidebar.railHidden");
  const togglePanel = React.useCallback(() => setPanelClosed((value) => !value), [setPanelClosed]);
  const toggleRail = React.useCallback(() => setRailHidden((value) => !value), [setRailHidden]);

  React.useEffect(() => {
    if (!enabled) return;
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key !== "\\" || !(event.ctrlKey || event.metaKey) || event.altKey || event.shiftKey) return;
      event.preventDefault();
      togglePanel();
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [enabled, togglePanel]);

  return { panelClosed: enabled && panelClosed, railHidden: enabled && railHidden, togglePanel, toggleRail };
}

/** The shortcut that closes and opens the panel, as this platform writes it. */
export const panelShortcut = /Mac|iPhone|iPad/.test(globalThis.navigator?.platform ?? "") ? "⌘\\" : "Ctrl+\\";

function useStoredFlag(key: string): [boolean, React.Dispatch<React.SetStateAction<boolean>>] {
  const [value, setValue] = React.useState(() => {
    try {
      return localStorage.getItem(key) === "1";
    } catch {
      return false;
    }
  });
  React.useEffect(() => {
    try {
      if (value) localStorage.setItem(key, "1");
      else localStorage.removeItem(key);
    } catch {
      // Not remembered.
    }
  }, [key, value]);
  return [value, setValue];
}
