import React from "react";
import { appIcons } from "../../icons";
import { colorService, type WorkspaceColor, type WorkspaceColors } from "../../services";
import { loadWorkspaceColors, putWorkspaceColors, useWorkspaceColors } from "../../workspaceColors";
import { AppIcon } from "../AppIcon";
import { ColorField } from "../ColorField";
import { ColorPreview } from "../ColorPicker";
import { message, SettingsPageHeader } from "./shared";

/** The workspace's own colors: adding, renaming, changing, ordering and archiving them. */
export function ColorSettings({ workspaceId }: { workspaceId: string }) {
  const colors = useWorkspaceColors((state) => state.colors);
  const [name, setName] = React.useState("");
  const [hex, setHex] = React.useState("#e11d48");
  const [pending, setPending] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);
  React.useEffect(() => { void loadWorkspaceColors(workspaceId).catch((reason) => setError(message(reason))); }, [workspaceId]);

  const live = colors.filter((color) => !color.archived);
  const archived = colors.filter((color) => color.archived);

  async function change(run: () => Promise<WorkspaceColors>) {
    setPending(true);
    setError(null);
    try {
      putWorkspaceColors(workspaceId, (await run()).colors);
      return true;
    } catch (reason) {
      setError(message(reason));
      return false;
    } finally {
      setPending(false);
    }
  }

  async function add(event: React.FormEvent) {
    event.preventDefault();
    if (await change(() => colorService.add(name, hex))) setName("");
  }

  function move(index: number, by: -1 | 1) {
    const ids = live.map((color) => color.id);
    [ids[index], ids[index + by]] = [ids[index + by], ids[index]];
    void change(() => colorService.reorder(ids));
  }

  return (
    <div className="settings-page">
      <SettingsPageHeader
        title="Colors"
        description="Named colors everyone can use for tags, text, highlights, callouts and icons, next to the built-in ones."
      />
      {error && <div className="settings-error" role="alert">{error}</div>}
      <form className="settings-detail-section custom-emoji-form" onSubmit={(event) => void add(event)}>
        <h4>Add a color</h4>
        <p>Each theme shows it as light or dark as it takes to stay readable.</p>
        <label>
          <span>Name</span>
          <input value={name} required maxLength={40} placeholder="Brand" onChange={(event) => setName(event.currentTarget.value)} />
        </label>
        <ColorField label="Color" value={hex} onChange={setHex} />
        <ColorPreview color={hex} />
        <div className="settings-footer-actions">
          <span />
          <button className="primary" type="submit" disabled={pending || !name.trim()}>Add color</button>
        </div>
      </form>
      <section className="settings-detail-section">
        <h4>{live.length === 1 ? "1 workspace color" : `${live.length} workspace colors`}</h4>
        <p>Renaming or changing a color shows everywhere it's used.</p>
        <ul className="workspace-color-list">
          {live.map((color, index) => (
            <li key={color.id}>
              <ColorRow color={color} onChange={(fields) => change(() => colorService.update(color.id, fields))} />
              <button type="button" className="custom-emoji-delete" aria-label={`Move ${color.name} up`} title="Move up" disabled={pending || index === 0} onClick={() => move(index, -1)}>
                <AppIcon icon={appIcons.arrowUp} size={15} />
              </button>
              <button type="button" className="custom-emoji-delete" aria-label={`Move ${color.name} down`} title="Move down" disabled={pending || index === live.length - 1} onClick={() => move(index, 1)}>
                <AppIcon icon={appIcons.arrowDown} size={15} />
              </button>
              <button type="button" className="custom-emoji-delete" aria-label={`Archive ${color.name}`} title="Archive" disabled={pending} onClick={() => void change(() => colorService.update(color.id, { archived: true }))}>
                <AppIcon icon={appIcons.archive} size={15} />
              </button>
            </li>
          ))}
        </ul>
      </section>
      {archived.length > 0 && (
        <section className="settings-detail-section">
          <h4>Archived</h4>
          <p>Not offered anymore. What already uses them keeps them.</p>
          <ul className="workspace-color-list">
            {archived.map((color) => (
              <li key={color.id}>
                <span style={{ flex: 1 }}>{color.name}</span>
                <ColorPreview color={color.color} />
                <button type="button" className="custom-emoji-delete" aria-label={`Restore ${color.name}`} title="Restore" disabled={pending} onClick={() => void change(() => colorService.update(color.id, { archived: false }))}>
                  <AppIcon icon={appIcons.undo} size={15} />
                </button>
              </li>
            ))}
          </ul>
        </section>
      )}
    </div>
  );
}

/** A color's name and value, saved when left. */
function ColorRow({ color, onChange }: { color: WorkspaceColor; onChange(fields: { name?: string; color?: string }): Promise<boolean> }) {
  const [name, setName] = React.useState(color.name);
  const [hex, setHex] = React.useState(color.color);
  React.useEffect(() => setName(color.name), [color.name]);
  React.useEffect(() => setHex(color.color), [color.color]);

  // The browser's picker reports every step of a drag: only where it ends is saved.
  React.useEffect(() => {
    if (hex === color.color) return;
    const timer = window.setTimeout(() => {
      void onChange({ color: hex }).then((saved) => { if (!saved) setHex(color.color); });
    }, 500);
    return () => window.clearTimeout(timer);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [hex, color.color]);

  return <>
    <input type="color" aria-label={`${color.name} value`} value={hex} onChange={(event) => setHex(event.currentTarget.value)} />
    <input
      type="text"
      aria-label={`${color.name} name`}
      maxLength={40}
      value={name}
      onChange={(event) => setName(event.currentTarget.value)}
      onBlur={() => {
        const next = name.trim();
        if (!next || next === color.name) return setName(color.name);
        void onChange({ name: next }).then((saved) => { if (!saved) setName(color.name); });
      }}
      onKeyDown={(event) => { if (event.key === "Enter") event.currentTarget.blur(); }}
    />
    <ColorPreview color={hex} />
  </>;
}
