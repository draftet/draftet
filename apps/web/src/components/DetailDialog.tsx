import React from "react";
import { appIcons } from "../icons";
import { AppIcon } from "./AppIcon";
import { Modal } from "./overlays";

/** A modal with a title, for creating or editing one thing. Escape and a click outside close it. */
export function DetailDialog({ title, copy, onClose, children }: { title: string; copy?: string; onClose: () => void; children: React.ReactNode }) {

  return <Modal backdropClassName="settings-detail-backdrop" className="settings-detail-modal" aria-labelledby="settings-detail-title" onClose={onClose}>
        <div className="settings-detail-header">
          <div><h3 id="settings-detail-title">{title}</h3>{copy && <p>{copy}</p>}</div>
          <button type="button" aria-label="Close" onClick={onClose}><AppIcon icon={appIcons.close} size={17} /></button>
        </div>
        {children}
      </Modal>;
}
