import type { TextSpan } from "protocol-js";
import { baseKeymap, toggleMark } from "prosemirror-commands";
import { InputRule, inputRules } from "prosemirror-inputrules";
import { keymap } from "prosemirror-keymap";
import type { MarkType, Node as ProseMirrorNode } from "prosemirror-model";
import { EditorState, Plugin, TextSelection, type Transaction } from "prosemirror-state";
import { Decoration, DecorationSet, EditorView } from "prosemirror-view";
import React from "react";
import { beginLiveChange, encodeLiveCursor, liveCursorOffset, type LiveText } from "../blockText";
import type { FocusRequest } from "../editorStore";
import { rememberEmoji, searchEmoji, useCustomEmojis, type EmojiSuggestion } from "../emoji";
import { colorAttributes } from "../colors.mjs";
import { firstGrapheme } from "../pageIcon.mjs";
import type { PersonCard } from "../services";
import { ColorPanel } from "./ColorPicker";
import { InlineCustomEmoji } from "./PageIcon";
import { applyLoroDelta, applyTransactionToLoro, docFromSpans, domParser, safeHref, schema, sliceParagraphs } from "../richText.mjs";

/** What block-level key handling can ask of the focused text. */
export type RichTextApi = {
  text(): string;
  /** Caret position as a UTF-16 offset into the text. */
  caretOffset(): number;
  /** Whether the caret is on the first (`up`) or last (`down`) visual line. */
  atEdge(direction: "up" | "down"): boolean;
  /** Whether the selection is a caret (nothing selected). */
  collapsed(): boolean;
  deleteSelection(): void;
  /** Starts a new line within the text, replacing the selection. */
  insertLineBreak(): void;
  clear(): void;
  /** The mentions in the text. */
  mentions(): Array<{ kind: string; id: string; label: string }>;
  /** The text with mentions written as their labels. */
  labelledText(): string;
};

type RichTextEditorProps = {
  spans: TextSpan[];
  className?: string;
  placeholder: string;
  disabled?: boolean;
  focusRequest: FocusRequest | null;
  openLiveText(): Promise<LiveText>;
  /** Persists the live document's edits; called 300 ms after typing pauses and when editing ends. */
  onSave(): void;
  onFocus?(): void;
  onTextChange?(text: string): void;
  /** Block-level keys (Enter, arrows, menus); return `true` when handled. */
  onKeyDown?(event: KeyboardEvent, api: RichTextApi): boolean;
  /** Markdown block prefixes typed at the start (`# `, `- `, …); return `true` to consume them. */
  onBlockShortcut?(shortcut: BlockShortcut): boolean;
  /** Pasted text of several paragraphs, after the selection was deleted; inserted at `offset`. */
  onPasteParagraphs?(paragraphs: TextSpan[][], offset: number): void;
  /** Other users' cursors in this text, drawn while the editor is open. */
  remoteCursors?: RemoteCursor[];
  /** This editor's selection as base64 Loro cursors whenever it moves; `null` when editing ends. */
  onCursor?(cursor: { anchor: string | null; head: string | null } | null): void;
  /** People to offer after `@`; without it, `@` is plain text. */
  onSearchPeople?(query: string, signal: AbortSignal): Promise<PersonCard[]>;
};

/** The formatting toolbar over a selection, and the person or emoji picker after `@` or `:`, positioned in the editor. */
type Menus = {
  toolbar: { left: number; top: number } | null;
  /** `@name` picks a person, `:name` an emoji. */
  mention: { trigger: "@" | ":"; from: number; query: string; left: number; top: number } | null;
};

type Suggestion = { kind: "person"; person: PersonCard } | EmojiSuggestion;

const NO_MENUS: Menus = { toolbar: null, mention: null };
const OBJECT_REPLACEMENT = String.fromCharCode(0xfffc);

/** Another user's caret or selection in this text, as base64 Loro cursors. */
export type RemoteCursor = { presenceId: string; name: string; color: string; anchor: string | null; head: string | null };

export type BlockShortcut = "heading_1" | "heading_2" | "heading_3" | "bullet_list" | "numbered_list" | "todo" | "quote" | "code";

const REMOTE = "remote-text";
const REDRAW = "redraw-remote-cursors";
const SAVE_DELAY_MS = 300;

/**
 * A block's text. Shows the stored spans until clicked or focused; then a ProseMirror editor bound
 * to the block's live Loro document takes over until it loses focus.
 */
export function RichTextEditor(props: RichTextEditorProps) {
  // `offset` is where the caret (selection head) goes; `anchor` extends a selection made in the shown text.
  const [activation, setActivation] = React.useState<{ offset: number | "end"; anchor?: number } | null>(null);
  const propsRef = React.useRef(props);
  propsRef.current = props;
  const hostRef = React.useRef<HTMLDivElement>(null);
  // The shown text stays until the editor is built (its document loads from the local store), then
  // the two swap at once: nothing empty is painted in between.
  const [mounted, setMounted] = React.useState(false);
  const previewRef = React.useRef<HTMLDivElement>(null);
  const wrapRef = React.useRef<HTMLDivElement>(null);
  const viewRef = React.useRef<EditorView | null>(null);
  // While the mouse is down on the shown text; ends a selection drag there (see `onMouseDown`).
  const stopPointerSelectRef = React.useRef<(() => void) | null>(null);
  React.useEffect(() => () => stopPointerSelectRef.current?.(), []);
  const className = editorClassName(props.className);
  const [menus, setMenus] = React.useState<Menus>(NO_MENUS);
  const [suggestions, setSuggestions] = React.useState<Suggestion[]>([]);
  const [activeSuggestion, setActiveSuggestion] = React.useState(0);
  // The picker as key handling sees it; `dismissedFrom` keeps an `@` or `:` closed after Escape.
  const pickerRef = React.useRef({ from: -1, items: [] as Suggestion[], active: 0, dismissedFrom: -1 });
  pickerRef.current = { ...pickerRef.current, from: menus.mention?.from ?? -1, items: menus.mention ? suggestions : [], active: activeSuggestion };

  React.useEffect(() => {
    const request = props.focusRequest;
    if (!request || props.disabled) return;
    const view = viewRef.current;
    if (view) {
      setCaret(view, request.offset);
      view.focus();
    } else {
      setActivation({ offset: request.offset });
    }
  }, [props.focusRequest?.seq]);

  React.useEffect(() => {
    if (!activation) return;

    let view: EditorView | null = null;
    let unsubscribe: (() => void) | undefined;
    let stopRebinding: (() => void) | undefined;
    let saveTimer: number | undefined;
    let cancelled = false;

    const save = () => {
      window.clearTimeout(saveTimer);
      saveTimer = undefined;
      propsRef.current.onSave();
    };
    const scheduleSave = () => {
      window.clearTimeout(saveTimer);
      saveTimer = window.setTimeout(save, SAVE_DELAY_MS);
    };
    let cursorText: LiveText | null = null;
    const reportCursor = (state: EditorState) => {
      if (!cursorText) return;
      propsRef.current.onCursor?.({
        anchor: encodeLiveCursor(cursorText, state.selection.anchor - 1),
        head: encodeLiveCursor(cursorText, state.selection.head - 1),
      });
    };

    void propsRef.current.openLiveText().then((live) => {
      const host = hostRef.current;
      if (cancelled || !host) return;
      cursorText = live;
      const text = live.doc.getText("text");

      const editor = new EditorView(host, {
        domParser,
        nodeViews: { mention: (node) => mentionView(node) },
        state: EditorState.create({
          doc: docFromSpans(text.toDelta()),
          plugins: [
            inputRules({ rules: [...markRules(), ...blockShortcutRules((shortcut) => propsRef.current.onBlockShortcut?.(shortcut) ?? false)] }),
            keymap({
              "Mod-b": toggleMark(schema.marks.bold),
              "Mod-i": toggleMark(schema.marks.italic),
              "Mod-u": toggleMark(schema.marks.underline),
              "Mod-e": toggleMark(schema.marks.code),
              "Mod-Shift-s": toggleMark(schema.marks.strike),
            }),
            keymap(baseKeymap),
            new Plugin({
              props: { decorations: (state) => remoteCursorDecorations(state, live, propsRef.current.remoteCursors ?? []) },
            }),
          ],
        }),
        attributes: (state) => ({
          class: editorClassName(propsRef.current.className),
          "data-placeholder": propsRef.current.placeholder,
          "data-empty": String(state.doc.content.size === 2),
        }),
        dispatchTransaction(tr) {
          const previous = editor.state;
          const state = editor.state.apply(tr);
          if (tr.docChanged && !tr.getMeta(REMOTE)) {
            beginLiveChange(live);
            applyTransactionToLoro(text, tr);
            live.doc.commit({ origin: "editor" });
            scheduleSave();
          }
          editor.updateState(state);
          live.caret = state.selection.from - 1;
          if (wrapRef.current) setMenus(menusFor(editor, wrapRef.current, { people: Boolean(propsRef.current.onSearchPeople), dismissedFrom: pickerRef.current.dismissedFrom }));
          if (tr.docChanged) propsRef.current.onTextChange?.(state.doc.textContent);
          // Cursors stay with their characters, so remote changes don't need a new one.
          if (!tr.getMeta(REMOTE) && (tr.docChanged || !state.selection.eq(previous.selection))) reportCursor(state);
        },
        handleKeyDown: (target, event) => {
          const picker = pickerRef.current;
          if (picker.items.length > 0) {
            // Emoji are a row: left and right move along it too.
            const emojiRow = picker.items[0].kind !== "person";
            if (event.key === "ArrowDown" || event.key === "ArrowUp" || (emojiRow && (event.key === "ArrowRight" || event.key === "ArrowLeft"))) {
              const step = event.key === "ArrowDown" || event.key === "ArrowRight" ? 1 : -1;
              setActiveSuggestion((index) => (index + step + picker.items.length) % picker.items.length);
              return true;
            }
            if (event.key === "Enter" || event.key === "Tab") {
              insertSuggestion(target, picker.from, picker.items[picker.active]);
              return true;
            }
            if (event.key === "Escape") {
              pickerRef.current.dismissedFrom = picker.from;
              setMenus(NO_MENUS);
              return true;
            }
          }
          return propsRef.current.onKeyDown?.(event, apiFor(target)) ?? false;
        },
        handleDOMEvents: {
          focus: () => {
            propsRef.current.onFocus?.();
            return false;
          },
          blur: (_target, event) => {
            // Switching windows or tabs blurs too; the browser restores focus on return, so keep editing.
            if (!document.hasFocus()) return false;
            if (!wrapRef.current?.contains(event.relatedTarget as Node | null)) setActivation(null);
            return false;
          },
        },
        handlePaste: (target, _event, slice) => {
          const paragraphs = sliceParagraphs(slice);
          if (paragraphs.length < 2 || !propsRef.current.onPasteParagraphs) return false;
          if (!target.state.selection.empty) target.dispatch(target.state.tr.deleteSelection());
          propsRef.current.onPasteParagraphs(paragraphs, target.state.selection.from - 1);
          return true;
        },
      });
      view = editor;
      viewRef.current = editor;
      if (previewRef.current) previewRef.current.hidden = true;
      host.hidden = false;
      setMounted(true);

      // Imports and undo/redo change the document outside ProseMirror; replay them into it.
      unsubscribe = live.doc.subscribe((batch) => {
        if (batch.origin === "editor") return;
        for (const event of batch.events) {
          if (event.diff.type === "text") editor.dispatch(applyLoroDelta(editor.state.tr, event.diff.diff).setMeta(REMOTE, true));
        }
        if (batch.by === "local") scheduleSave();
      });

      // A replaced block gets a new document (`replaceLiveText`); bind to it, keeping the caret.
      const rebind = () => setActivation({ offset: editor.state.selection.head - 1 });
      live.replaced.add(rebind);
      stopRebinding = () => live.replaced.delete(rebind);

      setCaret(editor, activation.offset, activation.anchor);
      editor.focus();
      // Opening at the start (always, in an empty block) doesn't move the selection; report it anyway.
      reportCursor(editor.state);
    });

    return () => {
      cancelled = true;
      setMenus(NO_MENUS);
      if (view) propsRef.current.onCursor?.(null);
      unsubscribe?.();
      stopRebinding?.();
      if (saveTimer !== undefined) save();
      view?.destroy();
      viewRef.current = null;
      setMounted(false);
    };
  }, [activation]);

  React.useEffect(() => {
    const view = viewRef.current;
    if (view) view.dispatch(view.state.tr.setMeta(REDRAW, true));
  }, [props.remoteCursors]);

  // Shown text has no editor to decode cursors with; the block's live document does it.
  const [cursorText, setCursorText] = React.useState<LiveText | null>(null);
  const hasRemoteCursors = (props.remoteCursors?.length ?? 0) > 0;
  React.useEffect(() => {
    if (!hasRemoteCursors || cursorText) return;
    let cancelled = false;
    void propsRef.current.openLiveText().then((live) => {
      if (!cancelled) setCursorText(live);
    });
    return () => {
      cancelled = true;
    };
  }, [hasRemoteCursors, cursorText]);

  // A block type change keeps this editor; its class comes from the props on each view update.
  React.useEffect(() => {
    viewRef.current?.setProps({});
  }, [props.className]);

  const mentionQuery = menus.mention?.query ?? null;
  const mentionTrigger = menus.mention?.trigger ?? null;
  React.useEffect(() => {
    setSuggestions([]);
    if (mentionQuery === null) return;
    const controller = new AbortController();
    const found = (items: Suggestion[]) => {
      if (controller.signal.aborted) return;
      setSuggestions(items);
      setActiveSuggestion(0);
    };
    const timer = window.setTimeout(() => {
      if (mentionTrigger === ":") {
        void searchEmoji(mentionQuery).then(found, () => undefined);
      } else {
        void propsRef.current.onSearchPeople?.(mentionQuery, controller.signal).then(
          (people) => found(people.map((person) => ({ kind: "person", person }))),
          () => undefined,
        );
      }
    }, mentionTrigger === ":" ? 0 : 120);
    return () => {
      window.clearTimeout(timer);
      controller.abort();
    };
  }, [mentionQuery, mentionTrigger]);

  if (activation) {
    const view = viewRef.current;
    return (
      <div ref={wrapRef} className="rich-text-host">
        {!mounted && (
          <div ref={previewRef} className={className} data-empty={String(props.spans.length === 0)}>
            <TextSpans spans={props.spans} cursors={[]} />
            {endsWithLineBreak(props.spans) && <br />}
            {props.spans.length === 0 && <span className="rich-placeholder">{props.placeholder}</span>}
          </div>
        )}
        <div ref={hostRef} hidden={!mounted} />
        {view && menus.toolbar && <FormatToolbar view={view} position={menus.toolbar} />}
        {view && menus.mention && suggestions.length > 0 && (
          <SuggestionList
            items={suggestions}
            active={activeSuggestion}
            style={{ left: menus.mention.left, top: menus.mention.top }}
            onPick={(item) => insertSuggestion(view, menus.mention!.from, item)}
          />
        )}
      </div>
    );
  }

  return (
    <div
      className={className}
      data-empty={String(props.spans.length === 0)}
      tabIndex={props.disabled ? -1 : 0}
      onMouseDown={(event) => {
        if (props.disabled || event.button !== 0) return;
        // The browser selects the shown text while the mouse is down; the editor takes over on
        // release with that selection, as it isn't mounted in time to follow the drag itself.
        const root = event.currentTarget;
        const pressed = offsetAtPoint(root, event.clientX, event.clientY);
        stopPointerSelectRef.current?.();
        const release = () => {
          stopPointerSelectRef.current?.();
          const selection = window.getSelection();
          const anchor = selection?.anchorNode && root.contains(selection.anchorNode) ? textOffset(root, selection.anchorNode, selection.anchorOffset) : null;
          const head = selection?.focusNode && root.contains(selection.focusNode) ? textOffset(root, selection.focusNode, selection.focusOffset) : null;
          // A selection dragged into other blocks stays as it is, to copy from.
          if (selection && !selection.isCollapsed && (anchor === null || head === null)) return;
          if (anchor !== null && head !== null && anchor !== head) setActivation({ anchor, offset: head });
          else setActivation({ offset: head ?? pressed });
        };
        window.addEventListener("mouseup", release, true);
        stopPointerSelectRef.current = () => {
          window.removeEventListener("mouseup", release, true);
          stopPointerSelectRef.current = null;
        };
      }}
      // The text is replaced by the editor on release; keep the click from following a link in it.
      onClick={(event) => event.preventDefault()}
      onFocus={() => {
        // A press focuses the text too; the editor opens on release instead.
        if (!props.disabled && !stopPointerSelectRef.current) setActivation({ offset: "end" });
      }}
    >
      <TextSpans spans={props.spans} cursors={cursorText ? cursorOffsets(cursorText, props.remoteCursors ?? [], spansLength(props.spans)) : []} />
      {endsWithLineBreak(props.spans) && <br />}
      {props.spans.length === 0 && <span className="rich-placeholder">{props.placeholder}</span>}
    </div>
  );
}

/**
 * The toolbar over a non-empty selection, the person picker while typing `@name` (with `people`),
 * or the emoji row while typing `:name` (the `:` after a space or at the start, so a time like 10:30 doesn't).
 */
function menusFor(view: EditorView, wrap: HTMLElement, options: { people: boolean; dismissedFrom: number }): Menus {
  const { selection } = view.state;
  const box = wrap.getBoundingClientRect();
  const at = (position: number) => {
    const coords = view.coordsAtPos(position);
    return { left: coords.left - box.left, top: coords.top - box.top };
  };
  if (!selection.empty) return { toolbar: at(selection.from), mention: null };

  const { $from } = selection;
  const before = $from.parent.textBetween(Math.max(0, $from.parentOffset - 40), $from.parentOffset, undefined, OBJECT_REPLACEMENT);
  const match = (options.people ? /(?:^|\s)(@)([^\s@]{0,30})$/.exec(before) : null) ?? /(?:^|\s)(:)([a-z0-9_+-]{1,30})$/i.exec(before);
  if (!match) return NO_MENUS;
  const trigger = match[1] as "@" | ":";
  const from = selection.from - match[2].length - 1;
  return from === options.dismissedFrom ? NO_MENUS : { toolbar: null, mention: { trigger, from, query: match[2], ...at(from) } };
}

/** Replaces the typed `@name` or `:name` with the picked person or emoji. */
function insertSuggestion(view: EditorView, from: number, item: Suggestion): void {
  const to = view.state.selection.from;
  if (item.kind === "emoji") {
    rememberEmoji(item.unified);
    view.dispatch(view.state.tr.insertText(item.unicode, from, to));
  } else {
    const mention = item.kind === "person"
      ? schema.nodes.mention.create({ kind: "user", id: item.person.id, label: `@${item.person.name}` })
      : schema.nodes.mention.create({ kind: "emoji", id: item.id, label: `:${item.name}:` });
    if (item.kind === "custom") rememberEmoji(item.id);
    const tr = view.state.tr.replaceWith(from, to, mention);
    view.dispatch(item.kind === "person" ? tr.insertText(" ") : tr);
  }
  view.focus();
}

/** People to pick from while typing `@name`, or a row of emoji while typing `:name`. */
export function SuggestionList({ items, active, style, className = "rich-mention-picker", onPick }: {
  items: Suggestion[];
  active: number;
  style?: React.CSSProperties;
  className?: string;
  onPick(item: Suggestion): void;
}) {
  const emojiRow = items.length > 0 && items[0].kind !== "person";
  return <div className={`mention-picker ${className}`} data-emoji-row={emojiRow || undefined} role="listbox" aria-orientation={emojiRow ? "horizontal" : "vertical"} style={style}>
    {items.map((item, index) => (
      <button
        key={item.kind === "person" ? item.person.id : item.kind === "custom" ? item.id : item.unicode}
        type="button"
        role="option"
        aria-selected={index === active}
        aria-label={item.kind === "person" ? undefined : item.kind === "emoji" ? item.name : `:${item.name}:`}
        title={item.kind === "person" ? undefined : item.kind === "emoji" ? item.name : `:${item.name}:`}
        data-active={index === active}
        onMouseDown={(event) => {
          event.preventDefault();
          onPick(item);
        }}
      >
        {item.kind === "person" ? <>
          <span className="mention-picker-avatar" aria-hidden="true">
            {item.person.avatar ? <img src={item.person.avatar} alt="" /> : firstGrapheme(item.person.name.trim()).toUpperCase()}
          </span>
          <span>{item.person.name}</span>
          {item.person.agent && <span className="mention-picker-tag">Agent</span>}
        </> : <>
          <span className="mention-picker-emoji" aria-hidden="true">
            {item.kind === "emoji" ? item.unicode : <img src={item.url} alt="" />}
          </span>
        </>}
      </button>
    ))}
  </div>;
}

/** A custom emoji in the editor: its image, or `:name:` while it isn't loaded. */
function mentionView(node: ProseMirrorNode) {
  const dom = document.createElement("span");
  dom.className = "rich-mention";
  dom.dataset.kind = node.attrs.kind;
  dom.dataset.id = node.attrs.id;
  const custom = node.attrs.kind === "emoji" ? useCustomEmojis.getState() : null;
  const emoji = custom?.emojis.find((candidate) => candidate.id === node.attrs.id);
  const url = emoji ? custom?.urls[emoji.fileAssetId] : undefined;
  if (url) {
    const image = document.createElement("img");
    image.className = "inline-custom-emoji";
    image.src = url;
    image.alt = node.attrs.label;
    image.title = node.attrs.label;
    image.draggable = false;
    dom.append(image);
  } else {
    dom.textContent = node.attrs.label;
  }
  return { dom };
}

/** Scrolls an element that just opened into view, e.g. below the last line. */
const showWhole = (element: HTMLElement | null) => element?.scrollIntoView({ block: "nearest" });

/** Formatting for the selected text; each control applies to the whole selection. */
function FormatToolbar({ view, position }: { view: EditorView; position: { left: number; top: number } }) {
  const [palette, setPalette] = React.useState<"color" | "highlight" | null>(null);
  const ref = React.useRef<HTMLDivElement>(null);
  /** Moves the toolbar left as far as it would run off the window's right edge. */
  React.useLayoutEffect(() => {
    const element = ref.current;
    if (!element) return;
    element.style.marginLeft = "";
    const over = element.getBoundingClientRect().right + 8 - document.documentElement.clientWidth;
    if (over > 0) element.style.marginLeft = `${-over}px`;
  }, [position.left, position.top]);
  const { from, to } = view.state.selection;
  const has = (type: MarkType) => view.state.doc.rangeHasMark(from, to, type);
  /** The first color in the selection. */
  const colorAt = (name: "color" | "highlight"): string | null => {
    let color: string | null = null;
    view.state.doc.nodesBetween(from, to, (node) => {
      color ??= (schema.marks[name].isInSet(node.marks)?.attrs.color as string | undefined) ?? null;
    });
    return color;
  };
  const apply = (change: (tr: Transaction) => void) => {
    const tr = view.state.tr;
    change(tr);
    view.dispatch(tr);
    view.focus();
  };
  const setMark = (type: MarkType, attrs: Record<string, unknown> | null) =>
    apply((tr) => {
      tr.removeMark(from, to, type);
      if (attrs) tr.addMark(from, to, type.create(attrs));
    });
  const control = (label: string, title: string, active: boolean, action: () => void) => (
    <button
      type="button"
      title={title}
      data-active={active}
      onMouseDown={(event) => {
        event.preventDefault();
        action();
      }}
    >
      {label}
    </button>
  );
  /** Opens a palette; its "A" shows the selection's color. */
  const colorControl = (name: "color" | "highlight", label: string, title: string) => {
    const color = colorAt(name);
    return (
      <button
        type="button"
        className="format-color"
        title={title}
        aria-expanded={palette === name}
        data-active={palette === name || color !== null}
        onMouseDown={(event) => {
          event.preventDefault();
          setPalette(palette === name ? null : name);
        }}
      >
        <span aria-hidden="true" data-sample={name === "color" ? "text" : "highlight"} {...(color ? colorAttributes(color) : {})}>A</span>
        {label}
      </button>
    );
  };

  return (
    <div ref={ref} className="format-toolbar" style={{ left: position.left, top: position.top }} role="toolbar" aria-label="Formatting">
      {control("B", "Bold (Ctrl+B)", has(schema.marks.bold), () => toggleMark(schema.marks.bold)(view.state, view.dispatch))}
      {control("I", "Italic (Ctrl+I)", has(schema.marks.italic), () => toggleMark(schema.marks.italic)(view.state, view.dispatch))}
      {control("U", "Underline (Ctrl+U)", has(schema.marks.underline), () => toggleMark(schema.marks.underline)(view.state, view.dispatch))}
      {control("S", "Strikethrough (Ctrl+Shift+S)", has(schema.marks.strike), () => toggleMark(schema.marks.strike)(view.state, view.dispatch))}
      {control("</>", "Code (Ctrl+E)", has(schema.marks.code), () => toggleMark(schema.marks.code)(view.state, view.dispatch))}
      {control("Link", "Link", has(schema.marks.link), () => {
        const href = window.prompt("Link address (empty removes the link)", "https://");
        if (href === null) return;
        if (href.trim() && !safeHref(href)) {
          window.alert("Links can point to http(s), mailto or pages in this app.");
          return;
        }
        setMark(schema.marks.link, href.trim() ? { href: safeHref(href) } : null);
      })}
      {colorControl("color", "Color", "Text color")}
      {colorControl("highlight", "Highlight", "Highlight color")}
      {palette && (
        <div className="format-palette" ref={showWhole}>
          <span className="color-panel-heading">{palette === "color" ? "Text color" : "Highlight color"}</span>
          <ColorPanel
            key={palette}
            sample={palette === "color" ? "text" : "highlight"}
            value={colorAt(palette)}
            onPick={(color) => setMark(schema.marks[palette], { color })}
            onClear={() => setMark(schema.marks[palette], null)}
          />
        </div>
      )}
    </div>
  );
}

function remoteCursorDecorations(state: EditorState, live: LiveText, cursors: RemoteCursor[]): DecorationSet {
  const end = state.doc.content.size - 1;
  const position = (encoded: string | null) => {
    const offset = encoded === null ? null : liveCursorOffset(live, encoded);
    return offset === null ? null : Math.min(Math.max(offset + 1, 1), end);
  };

  const decorations: Decoration[] = [];
  for (const cursor of cursors) {
    const head = position(cursor.head);
    if (head === null) continue;
    const anchor = position(cursor.anchor) ?? head;
    if (anchor !== head) {
      decorations.push(
        Decoration.inline(Math.min(anchor, head), Math.max(anchor, head), {
          class: "remote-selection",
          style: `--peer-color: ${cursor.color}`,
        }),
      );
    }
    decorations.push(Decoration.widget(head, () => caretElement(cursor), { key: `${cursor.presenceId}:${cursor.color}:${cursor.name}`, side: -1 }));
  }
  return DecorationSet.create(state.doc, decorations);
}

function caretElement(cursor: RemoteCursor): HTMLElement {
  const caret = document.createElement("span");
  caret.className = "remote-caret";
  // Inside the editable text: keep the browser from putting typed characters into the label.
  caret.contentEditable = "false";
  caret.style.setProperty("--peer-color", cursor.color);
  const label = document.createElement("span");
  label.className = "remote-caret-label";
  label.textContent = cursor.name;
  caret.append(label);
  return caret;
}

function editorClassName(blockClassName: string | undefined): string {
  return ["block-input", "rich-text", blockClassName].filter(Boolean).join(" ");
}

/** Another user's caret and selection as offsets into the shown text. */
type CursorOffsets = { presenceId: string; name: string; color: string; anchor: number; head: number };

function spansLength(spans: TextSpan[]): number {
  return spans.reduce((length, span) => length + span.insert.length, 0);
}

/** Whether the text ends in an empty line, which the browser only shows with a `<br>` after it, as the editor adds. */
function endsWithLineBreak(spans: TextSpan[]): boolean {
  return spans.at(-1)?.insert.endsWith("\n") ?? false;
}

/** Decodes remote cursors in the live document, clamped to the shown text; unknown positions are left out. */
function cursorOffsets(live: LiveText, cursors: RemoteCursor[], length: number): CursorOffsets[] {
  return cursors.flatMap((cursor) => {
    const decode = (encoded: string | null) => (encoded === null ? 0 : liveCursorOffset(live, encoded));
    const head = decode(cursor.head);
    if (head === null) return [];
    const anchor = decode(cursor.anchor) ?? head;
    return [{ ...cursor, anchor: Math.min(anchor, length), head: Math.min(head, length) }];
  });
}

/**
 * Formatted text spans as static HTML, matching the editor's rendering, with other users' carets
 * and selections drawn in. Spans are cut at every cursor boundary, so each piece is either inside
 * or outside each selection.
 */
export function TextSpans({ spans, cursors = [] }: { spans: TextSpan[]; cursors?: CursorOffsets[] }) {
  if (cursors.length === 0) return <>{spans.map((span, index) => <FormattedSpan key={index} span={span} />)}</>;

  const cuts = new Set(cursors.flatMap((cursor) => [cursor.anchor, cursor.head]));
  const pieces: Array<{ start: number; span: TextSpan }> = [];
  let offset = 0;
  for (const span of spans) {
    const end = offset + span.insert.length;
    const bounds = [offset, ...[...cuts].filter((cut) => cut > offset && cut < end).sort((a, b) => a - b), end];
    for (let index = 0; index < bounds.length - 1; index += 1) {
      pieces.push({ start: bounds[index], span: { ...span, insert: span.insert.slice(bounds[index] - offset, bounds[index + 1] - offset) } });
    }
    offset = end;
  }

  const caretsAt = (position: number) =>
    cursors.filter((cursor) => cursor.head === position).map((cursor) => <RemoteCaret key={`caret-${cursor.presenceId}`} cursor={cursor} />);

  return (
    <>
      {pieces.map(({ start, span }, index) => {
        const end = start + span.insert.length;
        let content: React.ReactNode = <FormattedSpan span={span} />;
        for (const cursor of cursors) {
          if (Math.min(cursor.anchor, cursor.head) <= start && end <= Math.max(cursor.anchor, cursor.head) && cursor.anchor !== cursor.head) {
            content = <span className="remote-selection" style={{ "--peer-color": cursor.color } as React.CSSProperties}>{content}</span>;
          }
        }
        return <React.Fragment key={index}>{caretsAt(start)}{content}</React.Fragment>;
      })}
      {caretsAt(offset)}
    </>
  );
}

function RemoteCaret({ cursor }: { cursor: { name: string; color: string } }) {
  return (
    <span className="remote-caret" data-remote="" style={{ "--peer-color": cursor.color } as React.CSSProperties}>
      <span className="remote-caret-label">{cursor.name}</span>
    </span>
  );
}

function FormattedSpan({ span }: { span: TextSpan }) {
  const attributes = span.attributes ?? {};
  const mention = attributes.mention as { kind?: string; id?: string; label?: string } | undefined;
  let content: React.ReactNode = mention
    ? Array.from(span.insert, (_, index) => <span key={index} className="rich-mention" data-kind={mention.kind} data-mention="">
        {mention.kind === "emoji" && mention.id ? <InlineCustomEmoji id={mention.id} label={mention.label ?? ""} /> : mention.label}
      </span>)
    : span.insert;

  if (attributes.code) content = <code>{content}</code>;
  if (attributes.strike) content = <s>{content}</s>;
  if (attributes.underline) content = <u>{content}</u>;
  if (attributes.italic) content = <em>{content}</em>;
  if (attributes.bold) content = <strong>{content}</strong>;
  if (typeof attributes.color === "string") content = <span className="rich-color" {...colorAttributes(attributes.color)}>{content}</span>;
  if (typeof attributes.highlight === "string") content = <mark {...colorAttributes(attributes.highlight)}>{content}</mark>;
  const href = safeHref((attributes.link as { href?: unknown } | undefined)?.href);
  if (href) content = <a href={href} rel="noopener noreferrer" target="_blank">{content}</a>;
  return <>{content}</>;
}

function apiFor(view: EditorView): RichTextApi {
  return {
    text: () => view.state.doc.textContent,
    caretOffset: () => view.state.selection.from - 1,
    atEdge: (direction) => view.state.selection.empty && view.endOfTextblock(direction),
    collapsed: () => view.state.selection.empty,
    deleteSelection: () => view.dispatch(view.state.tr.deleteSelection()),
    insertLineBreak: () => view.dispatch(view.state.tr.insertText("\n").scrollIntoView()),
    clear: () => view.dispatch(view.state.tr.delete(1, view.state.doc.content.size - 1)),
    mentions: () => {
      const found: Array<{ kind: string; id: string; label: string }> = [];
      view.state.doc.descendants((node) => {
        if (node.type.name === "mention") found.push({ kind: node.attrs.kind, id: node.attrs.id, label: node.attrs.label });
      });
      return found;
    },
    labelledText: () => {
      let text = "";
      view.state.doc.descendants((node) => {
        if (node.type.name === "mention") text += node.attrs.label;
        else if (node.isText) text += node.text;
      });
      return text;
    },
  };
}

/** Puts the caret at `offset`, selecting from `anchor` when given. */
function setCaret(view: EditorView, offset: number | "end", anchor?: number): void {
  const end = view.state.doc.content.size - 1;
  const position = (value: number | "end") => (value === "end" ? end : Math.min(Math.max(value + 1, 1), end));
  const head = position(offset);
  view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, anchor === undefined ? head : position(anchor), head)));
}

/** The text offset under a click in the static rendering. */
function offsetAtPoint(root: HTMLElement, x: number, y: number): number | "end" {
  const caret = caretAtPoint(x, y);
  if (!caret || !root.contains(caret.node)) return "end";
  return textOffset(root, caret.node, caret.offset) ?? "end";
}

/** The text offset of a DOM position in the static rendering; a mention counts as one character. */
function textOffset(root: HTMLElement, target: Node, targetOffset: number): number | null {
  const caret = { node: target, offset: targetOffset };
  let offset = 0;
  const visit = (node: Node): boolean => {
    // Remote carets are drawn into the text but aren't part of it.
    if (node instanceof HTMLElement && node.dataset.remote !== undefined) return node.contains(caret.node);
    if (node instanceof HTMLElement && node.dataset.mention !== undefined) {
      if (node.contains(caret.node)) return true;
      offset += 1;
      return false;
    }
    if (node === caret.node) {
      if (node.nodeType === Node.TEXT_NODE) offset += caret.offset;
      else Array.from(node.childNodes).slice(0, caret.offset).forEach((child) => (offset += textLength(child)));
      return true;
    }
    if (node.nodeType === Node.TEXT_NODE) {
      offset += node.textContent?.length ?? 0;
      return false;
    }
    return Array.from(node.childNodes).some(visit);
  };

  return visit(root) ? offset : null;
}

function textLength(node: Node): number {
  if (node instanceof HTMLElement && node.dataset.remote !== undefined) return 0;
  if (node instanceof HTMLElement && node.dataset.mention !== undefined) return 1;
  if (node.nodeType === Node.TEXT_NODE) return node.textContent?.length ?? 0;
  return Array.from(node.childNodes).reduce((length, child) => length + textLength(child), 0);
}

function caretAtPoint(x: number, y: number): { node: Node; offset: number } | null {
  const position = document.caretPositionFromPoint?.(x, y);
  if (position) return { node: position.offsetNode, offset: position.offset };
  const range = document.caretRangeFromPoint?.(x, y);
  return range ? { node: range.startContainer, offset: range.startOffset } : null;
}

/** `**bold**`, `*italic*`, `_italic_`, `` `code` `` and `~~strike~~` turn into marks as they're closed. */
function markRules(): InputRule[] {
  const rule = (pattern: RegExp, type: MarkType, delimiter: number) =>
    new InputRule(pattern, (state, match, start, end) => {
      const content = match[0].slice(delimiter, match[0].length - delimiter);
      if (!content) return null;
      const marks = [...state.doc.resolve(start).marks(), type.create()];
      // `end` excludes the closing delimiter's last character, which is being typed.
      return state.tr.replaceWith(start, end, schema.text(content, marks)).removeStoredMark(type);
    });

  return [
    rule(/\*\*([^*]+)\*\*$/, schema.marks.bold, 2),
    rule(/(?<![*\w])\*([^*\s][^*]*)\*$/, schema.marks.italic, 1),
    rule(/(?<![_\w])_([^_\s][^_]*)_$/, schema.marks.italic, 1),
    rule(/`([^`]+)`$/, schema.marks.code, 1),
    rule(/~~([^~]+)~~$/, schema.marks.strike, 2),
  ];
}

function blockShortcutRules(apply: (shortcut: BlockShortcut) => boolean): InputRule[] {
  const shortcuts: Array<[RegExp, BlockShortcut]> = [
    [/^#\s$/, "heading_1"],
    [/^##\s$/, "heading_2"],
    [/^###\s$/, "heading_3"],
    [/^[-*]\s$/, "bullet_list"],
    [/^1[.)]\s$/, "numbered_list"],
    [/^\[\]\s$/, "todo"],
    [/^>\s$/, "quote"],
    [/^```$/, "code"],
  ];
  return shortcuts.map(
    ([pattern, shortcut]) => new InputRule(pattern, (state, _match, start, end) => (apply(shortcut) ? state.tr.delete(start, end) : null)),
  );
}
