import React from "react";
import { loadCustomEmojis, useCustomEmojis } from "../../emoji";
import { appIcons } from "../../icons";
import {
  emojiService,
  historySettingsService,
  trashService,
  type HistoryLimits,
  type HistorySettings,
  type TrashSettings,
} from "../../services";
import { AppIcon } from "../AppIcon";
import { ThemePicker } from "../ThemePicker";
import { message, SettingsPageHeader } from "./shared";

export function GeneralSettings({ workspaceId, name }: { workspaceId: string; name: string }) {
  return (
    <div className="settings-page">
      <SettingsPageHeader
        title={name}
        description="Default workspace appearance, editing history retention, and automatic trash cleanup."
      />
      <section className="settings-detail-section">
        <h4>Workspace theme</h4>
        <p>Shown to everyone in the workspace unless they set a personal theme in Appearance.</p>
        <ThemePicker scope="workspace" workspaceId={workspaceId} />
      </section>
      <HistorySettingsForm workspaceId={workspaceId} />
      <TrashSettingsForm workspaceId={workspaceId} />
    </div>
  );
}

const HISTORY_FIELDS: { key: keyof HistoryLimits; label: string; unit: string; scale: number; help: string }[] = [
  { key: "historyWindowDays", label: "Page history", unit: "days", scale: 1, help: "How far back page updates, history, and restoring reach." },
  { key: "textHistoryWindowSeconds", label: "Live editing history", unit: "minutes", scale: 60, help: "Kept to merge edits still in flight; older edits merge as text." },
  { key: "textStateMaxBytes", label: "Live editing size", unit: "KB per block", scale: 1024, help: "Larger blocks keep only the last 5 minutes." },
];

function HistorySettingsForm({ workspaceId }: { workspaceId: string }) {
  const [settings, setSettings] = React.useState<HistorySettings | null>(null);
  const [draft, setDraft] = React.useState<Record<string, string>>({});
  const [pending, setPending] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);
  const [savedNote, setSavedNote] = React.useState<string | null>(null);

  const show = React.useCallback((loaded: HistorySettings) => {
    setSettings(loaded);
    setDraft(Object.fromEntries(HISTORY_FIELDS.map((field) => [field.key, String(loaded[field.key] / field.scale)])));
  }, []);

  React.useEffect(() => {
    historySettingsService.get(workspaceId).then(show, (reason) => setError(message(reason)));
  }, [workspaceId, show]);

  async function save(values: { [key in keyof HistoryLimits]?: number | null }) {
    setPending(true);
    setError(null);
    setSavedNote(null);
    try {
      show(await historySettingsService.update(workspaceId, values));
      setSavedNote("History settings saved.");
    } catch (reason) {
      setError(message(reason));
    } finally {
      setPending(false);
    }
  }

  function submit(event: React.FormEvent) {
    event.preventDefault();
    if (!settings) return;
    const values = Object.fromEntries(HISTORY_FIELDS.map((field) => [field.key, Math.round(Number(draft[field.key]) * field.scale)]));
    const tooSmall = HISTORY_FIELDS.find((field) => !(values[field.key] >= settings.minimums[field.key]));
    if (tooSmall) {
      setError(`${tooSmall.label} must be at least ${settings.minimums[tooSmall.key] / tooSmall.scale} ${tooSmall.unit}.`);
      return;
    }
    void save(values);
  }

  return (
    <form className="settings-detail-section" onSubmit={submit}>
      <h4>History</h4>
      <p>How much editing history this workspace retains before older entries are pruned.</p>
      {error && <div className="settings-error">{error}</div>}
      {savedNote && <p className="settings-notice">{savedNote}</p>}
      {settings && (
        <div className="settings-field-stack">
          {HISTORY_FIELDS.map((field) => (
            <div key={field.key} className="settings-field-row">
              <div className="settings-field-copy">
                <label htmlFor={`history-${field.key}`}>
                  {field.label} <span className="settings-unit">({field.unit})</span>
                </label>
                <p>
                  {field.help} Default: {settings.defaults[field.key] / field.scale}.
                  {field.key === "historyWindowDays" && settings.maximums?.historyWindowDays != null && ` Max: ${settings.maximums.historyWindowDays} days.`}
                </p>
              </div>
              <input
                id={`history-${field.key}`}
                className="settings-compact-input"
                type="number"
                min={0}
                step="any"
                value={draft[field.key] ?? ""}
                onChange={(event) => setDraft({ ...draft, [field.key]: event.currentTarget.value })}
              />
            </div>
          ))}
        </div>
      )}
      <div className="settings-footer-actions">
        <button
          type="button"
          disabled={pending || !settings}
          onClick={() => void save(Object.fromEntries(HISTORY_FIELDS.map((field) => [field.key, null])))}
        >
          Use defaults
        </button>
        <button className="primary" type="submit" disabled={pending || !settings}>
          {pending ? "Saving…" : "Save"}
        </button>
      </div>
    </form>
  );
}

const TRASH_RETENTION_PRESETS: readonly { label: string; days: number | null }[] = [
  { label: "7 days", days: 7 },
  { label: "14 days", days: 14 },
  { label: "30 days", days: 30 },
  { label: "60 days", days: 60 },
  { label: "90 days", days: 90 },
  { label: "Never", days: null },
];

function TrashSettingsForm({ workspaceId }: { workspaceId: string }) {
  const [settings, setSettings] = React.useState<TrashSettings | null>(null);
  const [neverDelete, setNeverDelete] = React.useState(false);
  const [daysDraft, setDaysDraft] = React.useState("30");
  const [pending, setPending] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);
  const [savedNote, setSavedNote] = React.useState<string | null>(null);

  const apply = React.useCallback((loaded: TrashSettings) => {
    setSettings(loaded);
    if (loaded.retentionDays === null) {
      setNeverDelete(true);
      setDaysDraft(String(loaded.defaultRetentionDays));
    } else {
      setNeverDelete(false);
      setDaysDraft(String(loaded.retentionDays));
    }
  }, []);

  React.useEffect(() => {
    void trashService
      .settings(workspaceId)
      .then(apply)
      .catch((reason) => setError(message(reason)));
  }, [workspaceId, apply]);

  async function save(retentionDays: number | null) {
    setPending(true);
    setError(null);
    setSavedNote(null);
    try {
      const updated = await trashService.updateSettings(workspaceId, retentionDays);
      apply(updated);
      setSavedNote(
        updated.retentionDays === null
          ? "Automatic trash cleanup disabled."
          : `Trash items will be permanently deleted after ${updated.retentionDays} ${updated.retentionDays === 1 ? "day" : "days"}.`,
      );
    } catch (reason) {
      setError(message(reason));
    } finally {
      setPending(false);
    }
  }

  function submit(event: React.FormEvent) {
    event.preventDefault();
    if (!settings) return;
    if (neverDelete) {
      void save(null);
      return;
    }
    const parsed = Number.parseInt(daysDraft, 10);
    if (!Number.isInteger(parsed) || parsed < settings.minRetentionDays || parsed > settings.maxRetentionDays) {
      setError(`Retention must be between ${settings.minRetentionDays} and ${settings.maxRetentionDays} days.`);
      return;
    }
    void save(parsed);
  }

  return (
    <form className="settings-detail-section" onSubmit={submit}>
      <h4>Trash retention</h4>
      <p>How long deleted pages, tables, rows, and messages stay in trash before automatic permanent removal.</p>
      {error && <div className="settings-error">{error}</div>}
      {savedNote && <p className="settings-notice">{savedNote}</p>}
      {settings && (
        <>
          <div className="trash-retention-presets" role="group" aria-label="Trash retention presets">
            {TRASH_RETENTION_PRESETS.map((preset) => {
              const active = preset.days === null ? neverDelete : !neverDelete && Number.parseInt(daysDraft, 10) === preset.days;
              return (
                <button
                  key={preset.label}
                  type="button"
                  data-active={active}
                  disabled={pending}
                  onClick={() => {
                    setError(null);
                    setSavedNote(null);
                    if (preset.days === null) {
                      setNeverDelete(true);
                    } else {
                      setNeverDelete(false);
                      setDaysDraft(String(preset.days));
                    }
                  }}
                >
                  {preset.label}
                </button>
              );
            })}
          </div>
          {!neverDelete && (
            <div className="settings-field-row">
              <div className="settings-field-copy">
                <label htmlFor="trash-retention-days">Custom retention <span className="settings-unit">(days)</span></label>
                <p>Range: {settings.minRetentionDays}–{settings.maxRetentionDays} days. Default: {settings.defaultRetentionDays} days.</p>
              </div>
              <input
                id="trash-retention-days"
                className="settings-compact-input"
                type="number"
                min={settings.minRetentionDays}
                max={settings.maxRetentionDays}
                step={1}
                value={daysDraft}
                onChange={(event) => setDaysDraft(event.currentTarget.value)}
              />
            </div>
          )}
        </>
      )}
      <div className="settings-footer-actions">
        <button
          type="button"
          disabled={pending || !settings}
          onClick={() => void save(settings?.defaultRetentionDays ?? 30)}
        >
          Use default
        </button>
        <button className="primary" type="submit" disabled={pending || !settings}>
          {pending ? "Saving…" : "Save"}
        </button>
      </div>
    </form>
  );
}

export function EmojiSettings({
  workspaceId,
  actorId,
  canManageWorkspace,
}: {
  workspaceId: string;
  actorId: string;
  canManageWorkspace: boolean;
}) {
  const { emojis, urls, canAdd } = useCustomEmojis();
  const [name, setName] = React.useState("");
  const [file, setFile] = React.useState<File | null>(null);
  const [pending, setPending] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);
  const fileInput = React.useRef<HTMLInputElement>(null);
  const preview = React.useMemo(() => (file ? URL.createObjectURL(file) : null), [file]);
  React.useEffect(() => () => { if (preview) URL.revokeObjectURL(preview); }, [preview]);
  React.useEffect(() => { void loadCustomEmojis(workspaceId).catch((reason) => setError(message(reason))); }, [workspaceId]);

  async function change(run: () => Promise<unknown>) {
    setPending(true);
    setError(null);
    try {
      await run();
      await loadCustomEmojis(workspaceId);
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
    if (!file) return;
    if (await change(() => emojiService.add(name, file))) {
      setName("");
      setFile(null);
      if (fileInput.current) fileInput.current.value = "";
    }
  }

  return (
    <div className="settings-page">
      <SettingsPageHeader
        title="Emoji"
        description="Custom emoji available across messages, reactions, and pages in this workspace."
      />
      {canAdd && (
        <form className="settings-detail-section custom-emoji-form" onSubmit={(event) => void add(event)}>
          <h4>Add an emoji</h4>
          <p>Use lowercase letters, digits, underscores, dashes, or plus signs.</p>
          <label>
            <span>Name</span>
            <input
              value={name}
              required
              maxLength={64}
              pattern="[a-z0-9_+\-]+"
              placeholder="party_parrot"
              title="Lowercase letters, digits, _, - and +"
              onChange={(event) => setName(event.currentTarget.value.toLowerCase().replace(/\s+/g, "_"))}
            />
          </label>
          <label>
            <span>Image</span>
            <span className="custom-emoji-file">
              <span className="custom-emoji-preview" aria-hidden="true">
                {preview && <img src={preview} alt="" />}
              </span>
              <input
                ref={fileInput}
                type="file"
                required
                accept="image/png,image/jpeg,image/gif,image/webp"
                onChange={(event) => {
                  const picked = event.currentTarget.files?.[0] ?? null;
                  setFile(picked);
                  if (picked && !name) {
                    setName(picked.name.replace(/\.[^.]+$/, "").toLowerCase().replace(/[^a-z0-9_+-]+/g, "_"));
                  }
                }}
              />
            </span>
          </label>
          {error && <div className="settings-error">{error}</div>}
          <div className="settings-footer-actions">
            <span />
            <button className="primary" type="submit" disabled={pending || !file || !name}>
              {pending ? "Adding…" : "Add emoji"}
            </button>
          </div>
        </form>
      )}
      {!canAdd && error && <div className="settings-error">{error}</div>}
      <section className="settings-detail-section">
        <h4>{emojis.length === 1 ? "1 custom emoji" : `${emojis.length} custom emoji`}</h4>
        {emojis.length === 0 ? (
          <p>This workspace has no custom emoji yet.</p>
        ) : (
          <ul className="custom-emoji-list">
            {emojis.map((emoji) => (
              <li key={emoji.id}>
                <span className="custom-emoji-preview" aria-hidden="true">
                  {urls[emoji.fileAssetId] && <img src={urls[emoji.fileAssetId]} alt="" />}
                </span>
                <code>:{emoji.name}:</code>
                {(emoji.createdBy === actorId || canManageWorkspace) && (
                  <button
                    type="button"
                    className="custom-emoji-delete"
                    aria-label={`Delete :${emoji.name}:`}
                    disabled={pending}
                    onClick={() => void change(() => emojiService.remove(emoji.id))}
                  >
                    <AppIcon icon={appIcons.trash} size={15} />
                  </button>
                )}
              </li>
            ))}
          </ul>
        )}
      </section>
    </div>
  );
}
