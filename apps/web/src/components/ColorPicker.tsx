import React from "react";
import { useAppStore } from "../appStore";
import { hasCapability } from "../authorization";
import { COLOR_NAMES, colorAttributes, parseColor } from "../colors.mjs";
import { appIcons } from "../icons";
import { colorService, errorMessage } from "../services";
import { THEME_PRESETS, generateTheme } from "../theme.mjs";
import { colorHex, putWorkspaceColors, useWorkspaceColors } from "../workspaceColors";
import { AppIcon } from "./AppIcon";
import { ColorField } from "./ColorField";
import { Popover, TriggerButton } from "./overlays";

const RECENT_KEY = "draftet-recent-colors";
const MAX_RECENT = 9;

function recentColors(): string[] {
  try {
    const stored = JSON.parse(localStorage.getItem(RECENT_KEY) ?? "[]") as unknown;
    return Array.isArray(stored) ? stored.filter((value) => parseColor(value)?.kind === "custom") : [];
  } catch {
    return [];
  }
}

function rememberColor(hex: string) {
  try {
    localStorage.setItem(RECENT_KEY, JSON.stringify([hex, ...recentColors().filter((other) => other !== hex)].slice(0, MAX_RECENT)));
  } catch {
    // Without storage there's no recent row.
  }
}

const capitalize = (name: string) => name[0].toUpperCase() + name.slice(1);

/** A stored color's name for people. */
export function useColorName(value: string): string {
  const colors = useWorkspaceColors((state) => state.colors);
  const color = parseColor(value);
  if (color?.kind === "named") return capitalize(color.name);
  if (color?.kind === "custom") return color.hex;
  return colors.find((known) => known.id === color?.id)?.name ?? "Unknown color";
}

type ColorPanelProps = {
  /** The stored color (`colors.mjs`), or null. */
  value: string | null;
  onPick(value: string): void;
  /** Shows a button that removes the color. */
  onClear?(): void;
  /** What a color is shown as: a dot, a letter in it or a letter on it. */
  sample?: "dot" | "text" | "highlight";
};

/**
 * The colors to pick from: the built-in ones, the workspace's, recent custom ones, and any other.
 * A press doesn't take the focus, so a text selection it's for stays.
 */
export function ColorPanel({ value, onPick, onClear, sample = "dot" }: ColorPanelProps) {
  const workspaceColors = useWorkspaceColors((state) => state.colors);
  const shown = workspaceColors.filter((color) => !color.archived);
  const [recent] = React.useState(recentColors);
  const [customOpen, setCustomOpen] = React.useState(false);

  const swatch = (color: string, name: string) => <button
    key={color}
    type="button"
    className="color-panel-swatch"
    title={name}
    aria-label={name}
    aria-pressed={value === color}
    onClick={() => onPick(color)}
  >
    <span data-sample={sample} {...colorAttributes(color)}>{sample === "dot" ? "" : "A"}</span>
  </button>;

  return <div
    className="color-panel"
    onMouseDown={(event) => { if (!(event.target as Element).closest("label, input")) event.preventDefault(); }}
  >
    <div className="color-panel-swatches" role="group" aria-label="Colors">
      {COLOR_NAMES.map((name) => swatch(name, capitalize(name)))}
    </div>
    {shown.length > 0 && <>
      <span className="color-panel-heading">Workspace</span>
      <div className="color-panel-swatches" role="group" aria-label="Workspace colors">
        {shown.map((color) => swatch(`ws:${color.id}`, color.name))}
      </div>
    </>}
    {recent.length > 0 && <>
      <span className="color-panel-heading">Recent</span>
      <div className="color-panel-swatches" role="group" aria-label="Recent colors">
        {recent.map((color) => swatch(color, color))}
      </div>
    </>}
    <div className="color-panel-actions">
      <button type="button" aria-expanded={customOpen} onClick={() => setCustomOpen(!customOpen)}>Custom…</button>
      {onClear && <button type="button" onClick={onClear}>Remove color</button>}
    </div>
    {customOpen && <CustomColor initial={(value && colorHex(value, workspaceColors)) || recent[0] || "#e11d48"} onPick={onPick} />}
  </div>;
}

function CustomColor({ initial, onPick }: { initial: string; onPick(value: string): void }) {
  const workspaceId = useWorkspaceColors((state) => state.workspaceId);
  const canManage = useAppStore((state) => hasCapability(state.authorization.access.workspace, "manage_workspace"));
  const [hex, setHex] = React.useState(initial);
  /** The new workspace color's name while it's asked for. */
  const [name, setName] = React.useState<string | null>(null);
  const [pending, setPending] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);

  function use() {
    rememberColor(hex);
    onPick(hex);
  }

  async function save() {
    if (!workspaceId || !name?.trim() || pending) return;
    setPending(true);
    setError(null);
    try {
      const known = new Set(useWorkspaceColors.getState().colors.map((color) => color.id));
      const { colors } = await colorService.add(name.trim(), hex);
      putWorkspaceColors(workspaceId, colors);
      const added = colors.find((color) => !known.has(color.id) && color.color === hex);
      onPick(added ? `ws:${added.id}` : hex);
    } catch (reason) {
      setError(errorMessage(reason));
      setPending(false);
    }
  }

  return <div className="color-panel-custom">
    <ColorField label="Color" value={hex} onChange={setHex} onEnter={use} />
    <ColorPreview color={hex} />
    {name === null
      ? <div className="color-panel-actions">
          <button type="button" className="primary" onClick={use}>Use color</button>
          {canManage && <button type="button" onClick={() => setName("")}>Save to workspace</button>}
        </div>
      : <div className="color-panel-save">
          <input
            autoFocus
            type="text"
            aria-label="Name of the workspace color"
            placeholder="Name, e.g. Brand"
            maxLength={40}
            value={name}
            onChange={(event) => setName(event.currentTarget.value)}
            onKeyDown={(event) => {
              if (event.key !== "Enter") return;
              event.preventDefault();
              void save();
            }}
          />
          <button type="button" className="primary" disabled={pending || !name.trim()} onClick={() => void save()}>Save</button>
        </div>}
    {error && <p className="color-panel-error" role="alert">{error}</p>}
  </div>;
}

const PREVIEWS = ["light", "dark"].map((id) => {
  const preset = THEME_PRESETS.find((theme) => theme.id === id)!;
  return { name: preset.name, style: generateTheme(preset).vars as React.CSSProperties };
});

/** How a color comes out in a light and a dark theme: as text, and as a tag. */
export function ColorPreview({ color }: { color: string }) {
  return <div className="color-preview" aria-hidden="true">
    {PREVIEWS.map(({ name, style }) => <span key={name} className="color-preview-theme" style={style}>
      <span data-sample="text" {...colorAttributes(color)}>{name}</span>
      <span data-sample="highlight" {...colorAttributes(color)}>Tag</span>
    </span>)}
  </div>;
}

/** A button with the current color that opens the picker. */
export function ColorPickerButton({ label, className, onPick, value, ...panel }: ColorPanelProps & { value: string; label: string; className?: string }) {
  const name = useColorName(value);
  return <Popover
    className="color-panel-popover"
    aria-label={label}
    trigger={<TriggerButton className={["color-picker-button", className].filter(Boolean).join(" ")} aria-label={`${label}: ${name}`}>
      <span className="table-option-swatch" {...colorAttributes(value)} />
      <AppIcon icon={appIcons.chevronDown} size={12} />
    </TriggerButton>}
  >
    {(close) => <ColorPanel {...panel} value={value} onPick={(color) => { onPick(color); close(); }} />}
  </Popover>;
}
