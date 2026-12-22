import { Icon } from "@iconify/react";
import React from "react";
import { ListBox, ListBoxItem, Tab, TabList, TabPanel, Tabs } from "react-aria-components";
import { iconData, pickerIconNames, useIconSet } from "../emoji";
import { appIcons } from "../icons";
import { ICON_COLORS, formatIcon, parseIcon, rememberIcon, type IconColor } from "../pageIcon.mjs";
import { AppIcon } from "./AppIcon";
import { EmojiPicker } from "./EmojiPicker";
import { Menu, MenuItem, Popover, TriggerButton } from "./overlays";

type IconPickerProps = {
  /** The stored icon (`pageIcon.mjs`), or null. */
  value: string | null;
  /** The new icon, or null to remove it. */
  onChange(value: string | null): void;
  /** Uploads an image and gives its stored icon; without it there's no Upload tab. */
  onUpload?(file: File): Promise<string>;
};

/** The button `trigger` opens the icon picker: Emoji, Icons and Upload. */
export function IconPickerPopover({ trigger, label = "Choose an icon", ...props }: IconPickerProps & { trigger: React.ReactElement; label?: string }) {
  return <Popover trigger={trigger} className="icon-picker-panel" aria-label={label}>
    {(close) => <IconPicker {...props} onChange={(value) => { props.onChange(value); close(); }} />}
  </Popover>;
}

const RECENT_KEY = "draftet-recent-icons";

function recentIcons(): string[] {
  try {
    const stored = JSON.parse(localStorage.getItem(RECENT_KEY) ?? "[]") as unknown;
    return Array.isArray(stored) ? stored.filter((value): value is string => typeof value === "string") : [];
  } catch {
    return [];
  }
}

function IconPicker({ value, onChange, onUpload }: IconPickerProps) {
  const current = parseIcon(value);
  const [tab, setTab] = React.useState<string | number>(current?.kind === "icon" ? "icons" : current?.kind === "file" ? "upload" : "emoji");

  function pick(next: string) {
    if (parseIcon(next)?.kind === "icon") {
      try {
        localStorage.setItem(RECENT_KEY, JSON.stringify(rememberIcon(recentIcons(), next)));
      } catch {
        // Without storage there's no recent row.
      }
    }
    onChange(next);
  }

  return <Tabs className="icon-picker" selectedKey={tab} onSelectionChange={(key) => setTab(String(key))}>
    <div className="icon-picker-header">
      <TabList className="icon-picker-tabs" aria-label="Icon kind">
        <Tab id="emoji" className="icon-picker-tab">Emoji</Tab>
        <Tab id="icons" className="icon-picker-tab">Icons</Tab>
        {onUpload && <Tab id="upload" className="icon-picker-tab">Upload</Tab>}
      </TabList>
      {value && <button type="button" className="icon-picker-remove" onClick={() => onChange(null)}>Remove</button>}
    </div>
    <TabPanel id="emoji" className="icon-picker-body">
      <EmojiPanel onPick={pick} />
    </TabPanel>
    <TabPanel id="icons" className="icon-picker-body">
      <IconsPanel current={current?.kind === "icon" ? current.color : null} onPick={pick} />
    </TabPanel>
    {onUpload && <TabPanel id="upload" className="icon-picker-body">
      <UploadPanel onUpload={onUpload} onPick={pick} />
    </TabPanel>}
  </Tabs>;
}

function EmojiPanel({ onPick }: { onPick(value: string): void }) {
  return <EmojiPicker onPick={(picked) => onPick("unicode" in picked ? picked.unicode : formatIcon({ kind: "custom", id: picked.customId }))} />;
}

function IconsPanel({ current, onPick }: { current: IconColor | null; onPick(value: string): void }) {
  const set = useIconSet();
  const [filter, setFilter] = React.useState("");
  const [color, setColor] = React.useState<IconColor>(current ?? "gray");
  const names = React.useMemo(() => (set ? pickerIconNames(set) : []), [set]);
  const query = filter.trim().toLowerCase().replace(/\s+/g, "-");
  const shown = query ? names.filter((name) => name.includes(query)) : names;
  const recent = React.useMemo(
    () => recentIcons().flatMap((value) => {
      const icon = parseIcon(value);
      return icon?.kind === "icon" ? [{ name: icon.name, color: icon.color }] : [];
    }).slice(0, 12),
    [],
  );

  const pickName = (name: string, iconColor: IconColor | null = color) =>
    onPick(formatIcon({ kind: "icon", name, color: iconColor }));

  return <>
    <div className="icon-picker-toolbar">
      <input
        className="icon-picker-filter"
        type="search"
        autoFocus
        placeholder="Filter…"
        aria-label="Filter icons"
        value={filter}
        onChange={(event) => setFilter(event.currentTarget.value)}
      />
      <button
        type="button"
        className="icon-picker-tool"
        aria-label="Random icon"
        title="Random icon"
        disabled={names.length === 0}
        onClick={() => pickName(names[Math.floor(Math.random() * names.length)])}
      >
        <AppIcon icon={appIcons.sparkles} size={16} />
      </button>
      <Menu
        aria-label="Icon color"
        placement="bottom end"
        trigger={<TriggerButton className="icon-picker-tool" aria-label={`Color: ${color}`}>
          <span className="icon-picker-swatch" data-color={color} />
        </TriggerButton>}
      >
        {ICON_COLORS.map((option) => <MenuItem key={option} id={option} textValue={option} onAction={() => setColor(option)}>
          <span className="icon-picker-swatch" data-color={option} />
          <span>{option[0].toUpperCase() + option.slice(1)}</span>
        </MenuItem>)}
      </Menu>
    </div>
    {!set && <p className="icon-picker-note">Loading icons…</p>}
    {set && !query && recent.length > 0 && <>
      <h3 className="icon-picker-heading">Recent</h3>
      <IconGrid label="Recent icons" names={recent.map((icon) => icon.name)} set={set} color={null} colors={recent.map((icon) => icon.color)} onPick={(name, index) => pickName(name, recent[index].color)} />
    </>}
    {set && <>
      {!query && <h3 className="icon-picker-heading">Icons</h3>}
      {shown.length === 0 ? <p className="icon-picker-note">No icons match.</p> : <IconGrid label="Icons" names={shown} set={set} color={color} onPick={(name) => pickName(name)} />}
    </>}
  </>;
}

function IconGrid({ label, names, set, color, colors, onPick }: {
  label: string;
  names: string[];
  set: NonNullable<ReturnType<typeof useIconSet>>;
  color: IconColor | null;
  /** Per icon, instead of `color`. */
  colors?: Array<IconColor | null>;
  onPick(name: string, index: number): void;
}) {
  return <ListBox
    aria-label={label}
    className="icon-picker-grid"
    layout="grid"
    selectionMode="none"
    onAction={(key) => {
      const index = Number(key);
      onPick(names[index], index);
    }}
  >
    {names.map((name, index) => {
      const data = iconData(set, name);
      return <ListBoxItem key={`${name}-${index}`} id={index} className="icon-picker-cell" textValue={name.replace(/-/g, " ")} data-color={(colors ? colors[index] : color) ?? undefined}>
        {data && <Icon icon={data} width={22} height={22} />}
      </ListBoxItem>;
    })}
  </ListBox>;
}

function UploadPanel({ onUpload, onPick }: { onUpload(file: File): Promise<string>; onPick(value: string): void }) {
  const [busy, setBusy] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);
  const input = React.useRef<HTMLInputElement>(null);

  async function upload(file: File | undefined) {
    if (!file) return;
    setBusy(true);
    setError(null);
    try {
      onPick(await onUpload(file));
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : "Upload failed");
    } finally {
      setBusy(false);
    }
  }

  return <div
    className="icon-picker-upload"
    onDragOver={(event) => event.preventDefault()}
    onDrop={(event) => {
      event.preventDefault();
      void upload(event.dataTransfer.files[0]);
    }}
  >
    <button type="button" className="icon-picker-upload-button" disabled={busy} onClick={() => input.current?.click()}>
      {busy ? "Uploading…" : "Upload an image"}
    </button>
    <p className="icon-picker-note">Or drop one here. PNG, JPEG, GIF or WebP; square images look best.</p>
    {error && <p className="icon-picker-error" role="alert">{error}</p>}
    <input ref={input} type="file" accept="image/png,image/jpeg,image/gif,image/webp" hidden onChange={(event) => void upload(event.currentTarget.files?.[0])} />
  </div>;
}
