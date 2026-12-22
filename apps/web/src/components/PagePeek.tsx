import React from "react";
import { appIcons } from "../icons";
import type { PageOpenMode } from "../pageOpening";
import { AppIcon } from "./AppIcon";
import { Modal } from "./overlays";

type PagePeekProps = {
  children?: React.ReactNode;
  error: string | null;
  loading: boolean;
  mode: Exclude<PageOpenMode, "full">;
  pageTitle: string;
  onClose: () => void;
  onModeChange: (mode: PageOpenMode) => void;
};

export function PagePeek({ children, error, loading, mode, pageTitle, onClose, onModeChange }: PagePeekProps) {


  return <Modal backdropClassName="page-peek-backdrop" className="page-peek" aria-label={pageTitle || "Untitled page"} data-mode={mode} onClose={onClose}>
        <header className="page-peek-header">
          <span className="page-peek-title">{pageTitle || "Untitled"}</span>
          <div className="page-peek-actions">
            <button className="page-peek-action" type="button" aria-label="Open in side peek" aria-pressed={mode === "side"} title="Side peek" onClick={() => onModeChange("side")}>
              <AppIcon icon={appIcons.panel} size={17} />
            </button>
            <button className="page-peek-action" type="button" aria-label="Open in center peek" aria-pressed={mode === "center"} title="Center peek" onClick={() => onModeChange("center")}>
              <AppIcon icon={appIcons.window} size={16} />
            </button>
            <button className="page-peek-action" type="button" aria-label="Open as full page" title="Full page" onClick={() => onModeChange("full")}>
              <AppIcon icon={appIcons.expand} size={17} />
            </button>
            <button autoFocus className="page-peek-action" type="button" aria-label="Close page" title="Close" onClick={onClose}>
              <AppIcon icon={appIcons.close} size={18} />
            </button>
          </div>
        </header>
        <div className="page-peek-content">
          {loading && <div className="page-peek-state">Loading page...</div>}
          {!loading && error && <div className="page-peek-state page-peek-error" role="alert">{error}</div>}
          {!loading && !error && children}
        </div>
      </Modal>;
}
