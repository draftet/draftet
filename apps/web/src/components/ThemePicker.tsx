import React from "react";
import { errorMessage, themeService, type StoredTheme, type ThemeSettings } from "../services";
import { DEFAULT_CONTRAST, THEME_PRESETS, generateTheme, presetFor, resolveTheme, type ThemeColors } from "../theme.mjs";
import { applyThemeSettings, useThemeSettings } from "../themeRuntime";

type Scope = "user" | "workspace";

/**
 * Picks the workspace's theme or the user's override. A choice shows at once and is stored a
 * moment later, so dragging the contrast doesn't send every step.
 */
export function ThemePicker({ scope, workspaceId }: { scope: Scope; workspaceId: string }) {
  const settings = useThemeSettings();
  const value = scope === "user" ? settings.user : settings.workspace;
  const [error, setError] = React.useState<string | null>(null);
  const [customOpen, setCustomOpen] = React.useState(false);
  const saveTimer = React.useRef<number | undefined>(undefined);
  const prefersDark = window.matchMedia("(prefers-color-scheme: dark)").matches;
  const preset = presetFor(value);
  const custom = value?.kind === "custom" && (customOpen || !preset);
  const shown = resolveTheme(settings.workspace, scope === "user" ? value : null, prefersDark);

  React.useEffect(() => () => window.clearTimeout(saveTimer.current), []);

  function choose(theme: StoredTheme | null) {
    const next: ThemeSettings = scope === "user" ? { ...settings, user: theme } : { ...settings, workspace: theme };
    applyThemeSettings(next);
    window.clearTimeout(saveTimer.current);
    saveTimer.current = window.setTimeout(() => {
      const saved = scope === "user" ? themeService.setUserTheme(theme) : themeService.setWorkspaceTheme(workspaceId, theme);
      saved.then((stored) => { setError(null); applyThemeSettings(stored); }, (reason) => setError(errorMessage(reason)));
    }, 400);
  }

  const chooseColors = (colors: ThemeColors) => choose({ kind: "custom", ...colors });
  const colors: ThemeColors = value?.kind === "custom" ? value : shown;

  return <div className="theme-picker">
    {error && <p className="error">{error}</p>}
    <div className="theme-options" role="radiogroup" aria-label="Theme">
      <ThemeOption
        name={scope === "user" ? "Workspace theme" : "System"}
        colors={scope === "user" ? resolveTheme(settings.workspace, null, prefersDark) : resolveTheme(null, null, prefersDark)}
        selected={value === null}
        onSelect={() => { setCustomOpen(false); choose(null); }}
      />
      {scope === "user" && <ThemeOption
        name="System"
        colors={resolveTheme(null, null, prefersDark)}
        selected={value?.kind === "system"}
        onSelect={() => { setCustomOpen(false); choose({ kind: "system" }); }}
      />}
      {THEME_PRESETS.map((option) => <ThemeOption
        key={option.id}
        name={option.name}
        colors={option}
        selected={!custom && preset?.id === option.id}
        onSelect={() => { setCustomOpen(false); chooseColors(option); }}
      />)}
      <ThemeOption
        name="Custom"
        colors={colors}
        selected={custom}
        onSelect={() => { setCustomOpen(true); chooseColors(colors); }}
      />
    </div>
    {custom && <div className="theme-custom">
      <ColorField label="Background" value={colors.background} onChange={(background) => chooseColors({ ...colors, background })} />
      <ColorField label="Accent" value={colors.accent} onChange={(accent) => chooseColors({ ...colors, accent })} />
      <label className="theme-contrast">
        <span>Contrast</span>
        <input
          type="range"
          min={0}
          max={100}
          value={colors.contrast ?? DEFAULT_CONTRAST}
          onChange={(event) => chooseColors({ ...colors, contrast: Number(event.currentTarget.value) })}
        />
        <output>{colors.contrast}</output>
      </label>
    </div>}
  </div>;
}

function ThemeOption({ name, colors, selected, onSelect }: { name: string; colors: ThemeColors; selected: boolean; onSelect: () => void }) {
  // The preview shows the option's own colors, not the theme the app is in.
  const style = React.useMemo(() => generateTheme(colors).vars as React.CSSProperties, [colors.background, colors.accent, colors.contrast]);
  return <button type="button" className="theme-option" role="radio" aria-checked={selected} data-selected={selected} onClick={onSelect}>
    <span className="theme-preview" style={style} aria-hidden="true">
      <span className="theme-preview-sidebar"><i /><i /><i /></span>
      <span className="theme-preview-main"><b /><i /><i /><em /></span>
    </span>
    <span className="theme-option-name">{name}</span>
  </button>;
}

function ColorField({ label, value, onChange }: { label: string; value: string; onChange: (value: string) => void }) {
  const [draft, setDraft] = React.useState(value);
  React.useEffect(() => setDraft(value), [value]);
  return <label className="theme-color-field">
    <span>{label}</span>
    <input type="color" value={value} onChange={(event) => onChange(event.currentTarget.value)} />
    <input
      type="text"
      value={draft}
      spellCheck={false}
      onChange={(event) => {
        const text = event.currentTarget.value.trim();
        setDraft(text);
        const hex = text.startsWith("#") ? text : `#${text}`;
        if (/^#[0-9a-f]{6}$/i.test(hex)) onChange(hex.toLowerCase());
      }}
    />
  </label>;
}
