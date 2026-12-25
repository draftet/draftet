import React from "react";
import { normalizeHex } from "../colors.mjs";

/** A color as `#rrggbb`: the browser's picker, or typed. */
export function ColorField({ label, value, onChange, onEnter }: {
  label: string;
  value: string;
  onChange: (value: string) => void;
  onEnter?: () => void;
}) {
  const [draft, setDraft] = React.useState(value);
  React.useEffect(() => setDraft(value), [value]);
  return <label className="theme-color-field">
    <span>{label}</span>
    <input type="color" aria-label={label} value={value} onChange={(event) => onChange(event.currentTarget.value)} />
    <input
      type="text"
      aria-label={`${label} as #rrggbb`}
      value={draft}
      spellCheck={false}
      onChange={(event) => {
        const text = event.currentTarget.value.trim();
        setDraft(text);
        // Three digits may be on their way to six.
        const hex = text.replace("#", "").length === 6 ? normalizeHex(text) : null;
        if (hex) onChange(hex);
      }}
      onBlur={() => {
        const hex = normalizeHex(draft);
        if (hex) onChange(hex);
        else setDraft(value);
      }}
      onKeyDown={(event) => {
        if (event.key !== "Enter" || !onEnter) return;
        event.preventDefault();
        const hex = normalizeHex(draft);
        if (hex === value) onEnter();
        else if (hex) onChange(hex);
      }}
    />
  </label>;
}
