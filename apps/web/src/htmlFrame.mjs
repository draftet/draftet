// HTML shown inside the app in a sandboxed frame: an HTML block (`HtmlBlock`), an app
// (`AppFrame`) or a page an agent showed (`HtmlPage`). The frame looks like part of the page around it: it gets the app's
// colors, fonts and text size as CSS variables and a base sheet, sits on the page's background,
// fits its content's height, and hands link clicks to the app.
//
// `sandbox="allow-scripts"` gives it an opaque origin (no cookies, storage or access to the
// app), its policy allows no requests, and the app's `frame-src` stops it navigating.

export const FRAME_POLICY =
  "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: blob:; font-src data:; media-src data: blob:; base-uri 'none'; form-action 'none'";

export const FRAME_POLICY_EXTERNAL_IMAGES =
  "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src https: data: blob:; font-src data:; media-src data: blob:; base-uri 'none'; form-action 'none'";

const CAGE_POLICY =
  "default-src 'none'; frame-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: blob:; font-src data:; media-src data: blob:; base-uri 'none'; form-action 'none'";

const CAGE_POLICY_EXTERNAL_IMAGES =
  "default-src 'none'; frame-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src https: data: blob:; font-src data:; media-src data: blob:; base-uri 'none'; form-action 'none'";

export const MIN_FRAME_HEIGHT = 24;
export const MAX_FRAME_HEIGHT = 4000;

// An 8px gutter, so focus rings and shadows aren't cut off; the frame sits 8px out on each side
// (`.html-frame`), so the content lines up with the text around it.
// Native element defaults and tiny `data-*` primitives use `:where(...)` (zero specificity) so
// plain semantic HTML looks native to Draftet out of the box, while any custom CSS overrides cleanly.
const BASE_CSS =
  "html{box-sizing:border-box;padding:8px;color:var(--foreground);font-family:var(--font-sans);font-size:var(--font-size,14px);line-height:var(--line-height,1.5);-webkit-font-smoothing:antialiased;color-scheme:var(--color-scheme,light)}" +
  "*,*::before,*::after{box-sizing:inherit}body{margin:0;display:flow-root}::selection{background:var(--selection)}" +
  ":where(h1){margin:0 0 8px;font-size:20px;font-weight:700;letter-spacing:-.015em;line-height:1.25}" +
  ":where(h2){margin:0 0 6px;font-size:15px;font-weight:600;line-height:1.3}" +
  ":where(h3){margin:0 0 4px;font-size:14px;font-weight:600;line-height:1.35}" +
  ":where(p){margin:0}:where(hr){border:0;border-top:1px solid var(--border-faint);margin:12px 0}" +
  "code,kbd,pre,samp{font-family:var(--font-mono)}" +
  ":where(code){padding:1px 5px;border-radius:var(--radius-xs,4px);background:var(--code-background);font-size:.9em}" +
  ":where(pre){margin:0;padding:10px 12px;border:1px solid var(--border-faint);border-radius:var(--radius-sm,6px);background:var(--code-background);overflow-x:auto;font-size:12px}" +
  ":where(pre code){padding:0;background:transparent;font-size:inherit}" +
  ":where(a){color:var(--link,var(--accent))}:where(button,input,select,textarea){font:inherit;color:inherit}" +
  ":where(button){border:1px solid var(--border);border-radius:var(--radius-sm,6px);background:var(--background);padding:5px 12px;font-size:13px;font-weight:500;line-height:1.35;cursor:pointer;transition:background-color .12s ease,border-color .12s ease,color .12s ease}" +
  ":where(button):hover:not(:disabled){background:var(--hover)}" +
  ":where(button):disabled{opacity:.5;cursor:default}" +
  ":where(button[type=submit],button[data-variant=primary]){border-color:var(--primary);background:var(--primary);color:var(--primary-foreground)}" +
  ":where(button[type=submit],button[data-variant=primary]):hover:not(:disabled){border-color:var(--primary-hover);background:var(--primary-hover)}" +
  ":where(button[data-variant=secondary]){border-color:var(--border);background:var(--background);color:var(--foreground)}" +
  ":where(button[data-variant=secondary]):hover:not(:disabled){background:var(--hover)}" +
  ":where(button[data-variant=ghost]){border-color:transparent;background:transparent;color:var(--muted-foreground)}" +
  ":where(button[data-variant=ghost]):hover:not(:disabled){background:var(--hover);color:var(--foreground)}" +
  ":where(button[data-variant=danger]){border-color:var(--destructive-border);background:var(--destructive-surface);color:var(--destructive)}" +
  ":where(button[data-variant=danger]):hover:not(:disabled){border-color:var(--destructive)}" +
  ":where(input,select,textarea){border:1px solid var(--border);border-radius:var(--radius-sm,6px);background:var(--background);padding:5px 10px;font-size:13px;line-height:1.35;transition:border-color .12s ease,box-shadow .12s ease}" +
  ":where(input,select,textarea)::placeholder{color:var(--muted-foreground)}" +
  ":where(button,input,select,textarea):focus-visible{outline:none;border-color:var(--ring);box-shadow:var(--shadow-focus)}" +
  ":where(table){width:100%;border-collapse:collapse;font-size:13px}" +
  ":where(th){font-size:12px;font-weight:500;color:var(--muted-foreground);text-align:left;padding:6px 8px;border-bottom:1px solid var(--border-subtle)}" +
  ":where(td){padding:8px;border-bottom:1px solid var(--border-faint)}" +
  ":where([data-card]){background:var(--card);border:1px solid var(--border-subtle);border-radius:var(--radius,8px);padding:14px;box-shadow:var(--shadow-sm)}" +
  "*{scrollbar-width:thin;scrollbar-color:var(--border) transparent}" +
  "::-webkit-scrollbar{width:7px;height:7px}::-webkit-scrollbar-track{background:transparent}::-webkit-scrollbar-thumb{background:var(--border);border-radius:999px}" +
  ":where([data-tabs]){display:flex;gap:4px;flex-wrap:wrap;border-bottom:1px solid var(--border-faint)}" +
  ":where([data-tabs] > button){border:0;border-bottom:2px solid transparent;border-radius:0;background:transparent;padding:6px 10px 8px;color:var(--muted-foreground);font-size:13px;font-weight:500}" +
  ":where([data-tabs] > button:hover){background:transparent;color:var(--foreground)}" +
  ":where([data-tabs] > button[aria-selected=true],[data-tabs] > button[data-active=true]){color:var(--foreground);border-bottom-color:var(--foreground)}" +
  ":where([data-badge]){display:inline-flex;align-items:center;gap:4px;padding:1px 8px;border-radius:999px;font-size:11px;font-weight:500;line-height:1.45;background:var(--muted);color:var(--muted-foreground);white-space:nowrap}" +
  ":where([data-badge][data-tone=gray]){background:var(--tone-gray-bg);color:var(--tone-gray)}" +
  ":where([data-badge][data-tone=brown]){background:var(--tone-brown-bg);color:var(--tone-brown)}" +
  ":where([data-badge][data-tone=orange]){background:var(--tone-orange-bg);color:var(--tone-orange)}" +
  ":where([data-badge][data-tone=yellow]){background:var(--tone-yellow-bg);color:var(--tone-yellow)}" +
  ":where([data-badge][data-tone=green]){background:var(--tone-green-bg);color:var(--tone-green)}" +
  ":where([data-badge][data-tone=blue]){background:var(--tone-blue-bg);color:var(--tone-blue)}" +
  ":where([data-badge][data-tone=purple]){background:var(--tone-purple-bg);color:var(--tone-purple)}" +
  ":where([data-badge][data-tone=pink]){background:var(--tone-pink-bg);color:var(--tone-pink)}" +
  ":where([data-badge][data-tone=red]){background:var(--tone-red-bg);color:var(--tone-red)}";

// Reports the content's height whenever it changes, hands link clicks to the app, and applies
// live theme updates from the host without reloading the frame (exposing `window.draftetTheme` and
// `window.onThemeChange(cb)` for charts and canvas/SVG widgets).
const BOOTSTRAP = `(function(){var h,tl=new Set();function dm(css){return /--color-scheme\\s*:\\s*dark\\b/.test(css||"")?"dark":"light";}var s0=document.getElementById("draftet-theme");window.draftetTheme=dm(s0?s0.textContent:"");window.onThemeChange=function(cb){if(typeof cb!=="function")return function(){};tl.add(cb);return function(){tl.delete(cb);};};function z(){var r=document.documentElement,b=document.body,v;if(b){var cs=getComputedStyle(r),pad=(parseFloat(cs.paddingTop)||0)+(parseFloat(cs.paddingBottom)||0),bh=Math.max(b.scrollHeight,b.getBoundingClientRect().height);v=Math.ceil(bh+pad);}else{v=Math.ceil(r.scrollHeight>r.clientHeight?r.scrollHeight:r.getBoundingClientRect().height);}if(v===h)return;h=v;parent.postMessage({draftet:"size",height:v},"*");}if(window.ResizeObserver){var o=new ResizeObserver(z);o.observe(document.documentElement);document.addEventListener("DOMContentLoaded",function(){if(document.body)o.observe(document.body);});}document.addEventListener("DOMContentLoaded",z);addEventListener("load",z);addEventListener("message",function(e){if(e.source===parent&&e.data&&e.data.draftet==="theme"&&typeof e.data.css==="string"){var s=document.getElementById("draftet-theme");if(s)s.textContent=e.data.css;var m=e.data.mode==="dark"||e.data.mode==="light"?e.data.mode:dm(e.data.css);if(m!==window.draftetTheme){window.draftetTheme=m;tl.forEach(function(cb){try{cb(m);}catch(x){}});}}});document.addEventListener("click",function(e){var l=e.composedPath().find(function(t){return t&&t.matches&&t.matches("a[href]");}),u;if(!l)return;e.preventDefault();try{u=new URL(l.getAttribute("href"),"https://invalid/");}catch(x){return;}if(e.isTrusted&&/^https?:$/.test(u.protocol)&&u.host!=="invalid")parent.postMessage({draftet:"link",url:u.href},"*");},true);})();`;

const TONES = ["gray", "brown", "orange", "yellow", "green", "blue", "purple", "pink", "red"];

/**
 * The theme as CSS variables, mapping standard semantic tokens (`--background`, `--foreground`,
 * `--card`, `--muted`, `--border`, `--primary`, `--accent`, `--destructive`, ...) to Draftet's active
 * theme (`src/theme.mjs`). Primary buttons are monochrome (`--color-text` on `--color-surface`);
 * `--accent` carries the theme's accent hue for links, focus rings, and highlights.
 */
export function themeCss(token, text = {}) {
  const accentText = token("--color-accent-text") || "#ffffff";
  const onColor = token("--color-on-color") || "#ffffff";
  const mode = text.mode === "dark" ? "dark" : "light";
  const tones = Object.fromEntries(
    TONES.flatMap((tone) => [
      [`--tone-${tone}`, token(`--color-${tone}`)],
      [`--tone-${tone}-bg`, token(`--color-${tone}-bg`)],
    ]),
  );
  const variables = {
    "--color-scheme": mode,
    "--background": token("--color-surface"),
    "--foreground": token("--color-text"),
    "--muted": token("--color-panel"),
    "--muted-foreground": token("--color-muted"),
    "--card": token("--color-panel"),
    "--card-foreground": token("--color-text"),
    "--popover": token("--color-surface"),
    "--popover-foreground": token("--color-text"),
    "--secondary": token("--color-panel"),
    "--secondary-foreground": token("--color-text"),
    "--hover": token("--color-hover"),
    "--active": token("--color-active"),
    "--border": token("--color-border"),
    "--border-subtle": token("--color-border-subtle"),
    "--border-faint": token("--color-border-faint"),
    "--input": token("--color-border"),
    "--ring": token("--color-accent") || token("--color-info"),
    "--selection": token("--theme-selection") || token("--color-info-bg"),
    "--primary": token("--color-text"),
    "--primary-hover": token("--color-text-secondary") || token("--color-text"),
    "--primary-foreground": token("--color-surface"),
    "--accent": token("--color-accent") || token("--color-info"),
    "--link": token("--color-accent-ink") || token("--color-accent"),
    "--accent-hover": token("--color-accent-hover") || token("--color-info"),
    "--accent-foreground": accentText,
    "--accent-surface": token("--color-info-bg"),
    "--accent-border": token("--color-info-border"),
    "--info": token("--color-info"),
    "--info-foreground": accentText,
    "--destructive": token("--color-danger"),
    "--destructive-foreground": onColor,
    "--destructive-surface": token("--color-danger-bg"),
    "--destructive-border": token("--color-danger-border"),
    "--success": token("--color-success"),
    "--success-foreground": onColor,
    "--success-surface": token("--color-success-bg"),
    "--success-border": token("--color-success-border"),
    "--warning": token("--color-warning"),
    "--warning-foreground": onColor,
    "--warning-surface": token("--color-warning-bg"),
    "--warning-border": token("--color-warning-border"),
    "--code-background": token("--color-panel"),
    "--shadow-focus": token("--shadow-focus"),
    "--shadow-menu": token("--shadow-menu"),
    "--shadow-sm":
      mode === "dark"
        ? "0 1px 2px rgba(0,0,0,0.32), inset 0 0 0 1px rgba(255,255,255,0.04)"
        : "0 1px 2px rgba(0,0,0,0.04), 0 0 0 1px rgba(0,0,0,0.03)",
    "--shadow-md":
      mode === "dark"
        ? "0 6px 18px rgba(0,0,0,0.42), inset 0 0 0 1px rgba(255,255,255,0.06)"
        : "0 4px 12px rgba(0,0,0,0.07), 0 1px 2px rgba(0,0,0,0.04)",
    "--chart-1": token("--color-blue") || "#1d4ed8",
    "--chart-2": token("--color-green") || "#0d9488",
    "--chart-3": token("--color-orange") || "#d97706",
    "--chart-4": token("--color-purple") || "#9333ea",
    "--chart-5": token("--color-pink") || "#e11d48",
    "--chart-6": token("--color-yellow") || "#65a30d",
    "--radius": token("--radius-md"),
    "--radius-sm": token("--radius-sm"),
    "--radius-xs": token("--radius-xs"),
    "--font-sans": token("--font-sans"),
    "--font-mono": token("--font-mono"),
    ...tones,
    ...(text.fontSize ? { "--font-size": text.fontSize } : {}),
    ...(text.lineHeight && text.lineHeight !== "normal" ? { "--line-height": text.lineHeight } : {}),
  };
  return `:root{${Object.entries(variables)
    .filter(([, value]) => value)
    .map(([name, value]) => `${name}:${value};`)
    .join("")}}`;
}

/**
 * The framed document: the policy, theme, base sheet and bootstrap first, then `head` (scripts
 * of the frame's own, such as a block's bridge), then the HTML, so they hold whatever it holds.
 */
export function frameDocument(html, { theme = "", head = "", allowExternalImages = false } = {}) {
  const policy = allowExternalImages ? FRAME_POLICY_EXTERNAL_IMAGES : FRAME_POLICY;
  return (
    `<!doctype html><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="${policy}">` +
    `<meta name="viewport" content="width=device-width, initial-scale=1"><style id="draftet-theme">${theme}</style><style>${BASE_CSS}</style><script>${BOOTSTRAP}</script>${head}` +
    String(html).replace(/^\s*<!doctype[^>]*>/i, "")
  );
}

/**
 * Wraps a zero-network `srcDoc` document inside an outer `frame-src 'none'` `srcDoc` cage so
 * scripts inside the inner frame cannot exfiltrate data via `location.href = "https://..."` even
 * when the host app permits `https:` frames for external URL Embed blocks. Relays `postMessage`
 * transparently between the host window and the inner frame, and keeps `color-scheme` aligned so
 * the browser keeps both nested frames transparent instead of painting an opaque canvas backdrop.
 */
export function cageFrameDocument(innerDoc, modeOrOptions) {
  const source = String(innerDoc);
  const options = typeof modeOrOptions === "object" && modeOrOptions !== null ? modeOrOptions : { mode: modeOrOptions };
  const mode = options.mode;
  const allowExternalImages = Boolean(options.allowExternalImages);
  const scheme =
    mode === "dark" || mode === "light"
      ? mode
      : /--color-scheme\s*:\s*dark\b/.test(source)
        ? "dark"
        : "light";
  const escaped = source.replace(/&/g, "&amp;").replace(/"/g, "&quot;");
  const cagePolicy = allowExternalImages ? CAGE_POLICY_EXTERNAL_IMAGES : CAGE_POLICY;
  return (
    `<!doctype html><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="${cagePolicy}">` +
    `<style>html{color-scheme:${scheme}}html,body,iframe{margin:0;padding:0;width:100%;height:100%;border:0;display:block;overflow:hidden;background:transparent}iframe{color-scheme:inherit}</style>` +
    `<iframe id="inner" sandbox="allow-scripts allow-forms" srcdoc="${escaped}"></iframe>` +
    `<script>(()=>{const f=document.getElementById("inner");const q=[];let ok=false;` +
    `const flush=()=>{ok=true;while(q.length)f.contentWindow.postMessage(q.shift(),"*");};` +
    `addEventListener("message",(e)=>{if(e.source===f.contentWindow){flush();parent.postMessage(e.data,"*")}else if(e.source===parent){` +
    `if(e.data&&e.data.draftet==="theme"&&typeof e.data.css==="string"){const m=/--color-scheme\\s*:\\s*(dark|light)\\b/.exec(e.data.css);if(m)document.documentElement.style.colorScheme=m[1];}` +
    `if(ok)f.contentWindow.postMessage(e.data,"*");else q.push(e.data)}});` +
    `f.addEventListener("load",flush);})();</script>`
  );
}

/**
 * What a frame's message asks of the app: `{ height }` to fit its content, `{ link }` to open,
 * `null` for anything else.
 */
export function frameRequest(data) {
  if (data?.draftet === "size" && typeof data.height === "number" && Number.isFinite(data.height))
    return { height: Math.min(MAX_FRAME_HEIGHT, Math.max(MIN_FRAME_HEIGHT, Math.ceil(data.height))) };
  if (data?.draftet === "link" && typeof data.url === "string" && /^https?:\/\//i.test(data.url)) return { link: data.url };
  return null;
}
