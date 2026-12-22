import React from "react";
import type { StoredBlock } from "db-js";
import { useAppStore } from "../appStore";
import { hasCapability } from "../authorization";
import { appIcons } from "../icons";
import { errorMessage, tableService } from "../services";
import { AppFrame, useAppDescription } from "./AppFrame";
import { AppIcon } from "./AppIcon";

/** What the embedded app block edits in place, opened from the block menu. */
export type AppEmbedEditor = "picker" | null;

/**
 * An app (`Backend.Apps`) embedded on a page: picks an app and optional UI entry (e.g. "main",
 * "form", "widget") plus optional props. Settings live in the standard block handle menu.
 */
export function AppEmbed({ block, pageId, editor, pending, onCloseEditor, onUpdateProperties }: {
  block: StoredBlock;
  pageId: string;
  editor: AppEmbedEditor;
  pending: boolean;
  onCloseEditor: () => void;
  onUpdateProperties: (properties: Record<string, unknown>) => Promise<void>;
}) {
  const editable = useAppStore((state) => hasCapability(state.authorization.access.resources[pageId], "edit_content"));
  const appId = typeof block.properties.appId === "string" ? block.properties.appId : null;
  const entry = typeof block.properties.entry === "string" && block.properties.entry ? block.properties.entry : "main";
  const embedProps =
    typeof block.properties.props === "object" && block.properties.props !== null && !Array.isArray(block.properties.props)
      ? (block.properties.props as Record<string, unknown>)
      : {};
  const savedHeight = typeof block.properties.height === "number" ? block.properties.height : null;

  const [choosing, setChoosing] = React.useState(false);
  const [liveHeight, setLiveHeight] = React.useState<number | null>(null);
  const { app, error } = useAppDescription(appId, entry, block.id);

  React.useEffect(() => {
    if (editor === "picker" && editable) setChoosing(true);
  }, [editor, editable]);

  function closePicker() {
    setChoosing(false);
    if (editor === "picker") onCloseEditor();
  }

  if (!appId || choosing || (editor === "picker" && editable)) {
    if (!editable) return null;
    return (
      <AppPicker
        current={appId}
        currentEntry={entry}
        availableEntries={app?.entries ?? []}
        pending={pending}
        onCancel={appId ? closePicker : null}
        onPick={async (id, nextEntry) => {
          await onUpdateProperties({
            appId: id,
            entry: nextEntry,
            props: embedProps,
            ...(savedHeight ? { height: savedHeight } : {}),
          });
          closePicker();
        }}
      />
    );
  }

  const html = app ? (app.ui[entry] ?? (app.canEmbed ? app.ui.main : undefined) ?? "") : "";

  return (
    <div className="html-block app-embed">
      {error ? (
        <p className="app-embed-message">{error}</p>
      ) : app && html === "" ? (
        <p className="app-embed-message">This app has no UI bundle for entry “{entry}”.</p>
      ) : (
        app && (
          <AppFrame
            appId={app.id}
            embedBlockId={block.id}
            html={html}
            entry={entry}
            props={embedProps}
            canEdit={app.canEdit}
            canManage={app.canManage}
            groups={app.groups}
            allowExternalImages={app.allowExternalImages === true}
            fixedHeight={liveHeight ?? savedHeight}
            resizable={editable}
            hasFixedHeight={savedHeight !== null}
            disabled={pending}
            onLiveHeight={setLiveHeight}
            onCommitHeight={(next) => {
              void onUpdateProperties({ appId: app.id, entry, props: embedProps, height: next });
            }}
            onResetHeight={() => {
              void onUpdateProperties({ appId: app.id, entry, props: embedProps, height: null });
            }}
          />
        )
      )}
    </div>
  );
}

function AppPicker({ current, currentEntry, availableEntries, pending, onCancel, onPick }: {
  current: string | null;
  currentEntry: string;
  availableEntries: readonly string[];
  pending: boolean;
  onCancel: (() => void) | null;
  onPick: (appId: string, entry: string) => Promise<void>;
}) {
  const [apps, setApps] = React.useState<readonly { id: string; name: string }[] | null>(null);
  const [selectedId, setSelectedId] = React.useState(current ?? "");
  const [selectedEntry, setSelectedEntry] = React.useState(currentEntry);
  const [error, setError] = React.useState<string | null>(null);

  React.useEffect(() => {
    let active = true;
    tableService.listApps().then(
      (loaded) => active && setApps(loaded),
      (reason) => active && setError(errorMessage(reason)),
    );
    return () => {
      active = false;
    };
  }, []);

  const entries = selectedId === current && availableEntries.length > 0 ? availableEntries : [selectedEntry || "main"];

  return (
    <div
      className="app-picker"
      onKeyDown={(event) => {
        if (event.key === "Escape" && onCancel) {
          event.preventDefault();
          onCancel();
        }
      }}
    >
      <AppIcon icon={appIcons.window} size={16} />
      {apps && apps.length === 0 ? (
        <span>No apps you can embed yet (requires share access on an app).</span>
      ) : (
        <>
          <select
            aria-label="App"
            value={selectedId}
            disabled={pending || apps === null}
            onChange={(event) => {
              const id = event.currentTarget.value;
              setSelectedId(id);
              if (id) onPick(id, "main").catch((reason) => setError(errorMessage(reason)));
            }}
          >
            <option value="">Choose an app</option>
            {(apps ?? []).map((app) => (
              <option key={app.id} value={app.id}>{app.name}</option>
            ))}
          </select>
          {selectedId && entries.length > 1 && (
            <select
              aria-label="UI entry"
              value={selectedEntry}
              disabled={pending}
              onChange={(event) => {
                const nextEntry = event.currentTarget.value;
                setSelectedEntry(nextEntry);
                onPick(selectedId, nextEntry).catch((reason) => setError(errorMessage(reason)));
              }}
            >
              {entries.map((name) => (
                <option key={name} value={name}>{name}</option>
              ))}
            </select>
          )}
        </>
      )}
      {onCancel && (
        <button type="button" disabled={pending} onClick={onCancel}>
          Cancel
        </button>
      )}
      {error && <span className="view-settings-error" role="alert">{error}</span>}
    </div>
  );
}
