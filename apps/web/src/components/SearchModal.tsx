import React from "react";
import type { StoredBlock } from "db-js";
import { appIcons } from "../icons";
import { parseIcon } from "../pageIcon.mjs";
import { searchService, type SearchKind, type SearchResult } from "../services";
import { AppIcon } from "./AppIcon";
import { PageIcon } from "./PageIcon";
import { Modal } from "./overlays";

type FilterTab = "all" | "pages" | "tables" | "messages";

const FILTER_TABS: readonly { id: FilterTab; label: string; kinds?: readonly SearchKind[] }[] = [
  { id: "all", label: "All" },
  { id: "pages", label: "Pages", kinds: ["page", "app", "agent"] },
  { id: "tables", label: "Tables", kinds: ["table", "row"] },
  { id: "messages", label: "Messages", kinds: ["channel", "message"] },
];

type RemoteSearchState = {
  query: string;
  tab: FilterTab;
  results: readonly SearchResult[];
};

export type SearchSelection = {
  resourceId: string;
  messageId?: string | null;
  replyId?: string | null;
};

type SearchModalProps = {
  workspaceId: string;
  sidebarBlocks: readonly StoredBlock[];
  onClose: () => void;
  onSelect: (selection: SearchSelection) => void;
};

const LISTBOX_ID = "search-results-listbox";

export function SearchModal({ workspaceId, sidebarBlocks, onClose, onSelect }: SearchModalProps) {
  const [query, setQuery] = React.useState("");
  const [tab, setTab] = React.useState<FilterTab>("all");
  const [remoteState, setRemoteState] = React.useState<RemoteSearchState | null>(null);
  const [loading, setLoading] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);
  const [selectedIndex, setSelectedIndex] = React.useState(0);
  const inputRef = React.useRef<HTMLInputElement>(null);
  const optionRefs = React.useRef(new Map<number, HTMLButtonElement>());

  const activeFilter = FILTER_TABS.find((item) => item.id === tab) ?? FILTER_TABS[0];
  const trimmed = query.trim();

  // Instant 0ms local matches from already-loaded sidebar resources (works offline too).
  const localResults = React.useMemo<SearchResult[]>(() => {
    const allowedKinds = activeFilter.kinds ? new Set<SearchKind>(activeFilter.kinds) : null;
    const needle = trimmed.toLowerCase();
    const out: SearchResult[] = [];

    for (const block of sidebarBlocks) {
      if (!block.alive) continue;
      const kind = blockKind(block);
      if (!kind) continue;
      if (allowedKinds && !allowedKinds.has(kind)) continue;
      const title = (block.text || "").trim() || fallbackTitle(kind);
      if (needle && !title.toLowerCase().includes(needle)) continue;
      const iconProp = (block.properties as Record<string, unknown> | undefined)?.icon;
      const icon = typeof iconProp === "string" ? iconProp : null;
      out.push({
        id: `${kind}_${block.id}`,
        kind,
        entityId: block.id,
        resourceId: block.id,
        spaceId: block.spaceId ?? "",
        title,
        titleHighlight: needle ? highlightSubstring(title, needle) : title,
        snippet: "",
        icon,
        parentTitle: null,
        tableId: null,
        rowNumber: null,
        conversationId: kind === "channel" ? block.id : null,
        threadId: null,
        parentMessageId: null,
        authorName: null,
        updatedAt: null,
      });
    }

    if (!needle) return out.slice(0, 12);

    out.sort((a, b) => {
      const aStarts = a.title.toLowerCase().startsWith(needle) ? 0 : 1;
      const bStarts = b.title.toLowerCase().startsWith(needle) ? 0 : 1;
      if (aStarts !== bStarts) return aStarts - bStarts;
      return a.title.localeCompare(b.title);
    });
    return out.slice(0, 15);
  }, [sidebarBlocks, trimmed, activeFilter]);

  // Debounced server full-text search for page bodies, table rows/cells, and messages.
  React.useEffect(() => {
    if (!trimmed) {
      setRemoteState(null);
      setLoading(false);
      setError(null);
      return;
    }

    const controller = new AbortController();
    setLoading(true);
    setError(null);

    const timer = window.setTimeout(() => {
      void searchService
        .search(workspaceId, trimmed, { kinds: activeFilter.kinds, limit: 25 }, controller.signal)
        .then((response) => {
          if (controller.signal.aborted) return;
          setRemoteState({ query: trimmed, tab, results: response.results });
          setLoading(false);
        })
        .catch((err) => {
          if (controller.signal.aborted) return;
          setError(err instanceof Error ? err.message : "Search is unavailable");
          setLoading(false);
        });
    }, 150);

    return () => {
      window.clearTimeout(timer);
      controller.abort();
    };
  }, [workspaceId, trimmed, tab, activeFilter]);

  // Only merge remote results that match the current query and tab (never show stale hits while loading).
  const matchingRemoteResults =
    remoteState && remoteState.query === trimmed && remoteState.tab === tab
      ? remoteState.results
      : null;

  const results = React.useMemo<readonly SearchResult[]>(() => {
    if (!trimmed) return localResults;
    if (!matchingRemoteResults) return localResults;

    const seen = new Set(matchingRemoteResults.map((item) => item.id));
    const extras = localResults.filter((item) => !seen.has(item.id));
    return [...matchingRemoteResults, ...extras];
  }, [trimmed, matchingRemoteResults, localResults]);

  React.useEffect(() => {
    setSelectedIndex(0);
  }, [trimmed, tab, results.length]);

  React.useEffect(() => {
    optionRefs.current.get(selectedIndex)?.scrollIntoView({ block: "nearest" });
  }, [selectedIndex]);

  React.useEffect(() => {
    inputRef.current?.focus();
  }, []);

  function activate(item: SearchResult) {
    onClose();
    if (item.kind === "message") {
      const channelId = item.conversationId || item.resourceId;
      if (item.threadId && item.parentMessageId) {
        onSelect({
          resourceId: channelId,
          messageId: item.parentMessageId,
          replyId: item.entityId,
        });
      } else {
        onSelect({ resourceId: channelId, messageId: item.entityId, replyId: null });
      }
    } else {
      onSelect({ resourceId: item.resourceId, messageId: null, replyId: null });
    }
  }

  function handleKeyDown(event: React.KeyboardEvent) {
    if (event.key === "ArrowDown") {
      event.preventDefault();
      if (results.length > 0) setSelectedIndex((idx) => (idx + 1) % results.length);
    } else if (event.key === "ArrowUp") {
      event.preventDefault();
      if (results.length > 0) setSelectedIndex((idx) => (idx - 1 + results.length) % results.length);
    } else if (event.key === "Enter" && results[selectedIndex]) {
      event.preventDefault();
      activate(results[selectedIndex]);
    }
  }

  const activeOptionId = results[selectedIndex] ? `search-option-${selectedIndex}` : undefined;

  return (
    <Modal backdropClassName="search-backdrop" className="search-modal" aria-label="Search workspace" onClose={onClose}>
      <div className="search-modal-header" onKeyDown={handleKeyDown}>
        <span className="search-modal-icon" aria-hidden="true">
          <AppIcon icon={appIcons.search} size={16} />
        </span>
        <input
          ref={inputRef}
          className="search-modal-input"
          type="search"
          role="combobox"
          aria-autocomplete="list"
          aria-expanded={results.length > 0}
          aria-controls={LISTBOX_ID}
          aria-activedescendant={activeOptionId}
          value={query}
          onChange={(event) => setQuery(event.currentTarget.value)}
          placeholder="Search pages, tables, rows, and messages…"
          aria-label="Search workspace"
        />
        {query && (
          <button
            type="button"
            className="search-modal-clear"
            aria-label="Clear search"
            onClick={() => {
              setQuery("");
              inputRef.current?.focus();
            }}
          >
            <AppIcon icon={appIcons.close} size={14} />
          </button>
        )}
      </div>

      <div className="search-modal-tabs" role="tablist" aria-label="Search filter">
        {FILTER_TABS.map((item) => (
          <button
            key={item.id}
            id={`search-tab-${item.id}`}
            type="button"
            role="tab"
            aria-selected={tab === item.id}
            aria-controls={LISTBOX_ID}
            data-active={tab === item.id || undefined}
            onClick={() => {
              setTab(item.id);
              inputRef.current?.focus();
            }}
          >
            {item.label}
          </button>
        ))}
        {loading && <span className="search-modal-status">Searching…</span>}
      </div>

      <div
        id={LISTBOX_ID}
        className="search-modal-results"
        role="listbox"
        aria-label="Search results"
      >
        {error && <div className="search-modal-error">{error}</div>}
        {results.length === 0 ? (
          <div className="search-modal-empty">
            {trimmed
              ? loading
                ? "Searching…"
                : `No results for "${trimmed}"`
              : "Start typing to search across your workspace."}
          </div>
        ) : (
          results.map((item, idx) => {
            const parsedIcon = item.icon ? parseIcon(item.icon) : null;
            const subtitle = buildSubtitle(item);
            const titleText = item.kind === "message"
              ? item.authorName
                ? `${item.authorName} in #${item.parentTitle || "channel"}`
                : `#${item.parentTitle || "channel"}`
              : item.titleHighlight || item.title || fallbackTitle(item.kind);

            return (
              <button
                key={item.id}
                id={`search-option-${idx}`}
                ref={(el) => {
                  if (el) optionRefs.current.set(idx, el);
                  else optionRefs.current.delete(idx);
                }}
                type="button"
                role="option"
                aria-selected={idx === selectedIndex}
                className="search-result-row"
                data-selected={idx === selectedIndex || undefined}
                onMouseEnter={() => setSelectedIndex(idx)}
                onClick={() => activate(item)}
              >
                <span className="search-result-icon" aria-hidden="true">
                  {parsedIcon ? (
                    <PageIcon value={parsedIcon} size={16} />
                  ) : (
                    <AppIcon icon={kindIcon(item.kind)} size={16} />
                  )}
                </span>
                <span className="search-result-main">
                  <span className="search-result-top">
                    <strong className="search-result-title">
                      {item.kind === "message" ? titleText : renderHighlighted(titleText)}
                    </strong>
                    <span className="search-result-kind">
                      {item.kind === "message" && item.threadId ? "Thread reply" : kindLabel(item.kind)}
                    </span>
                  </span>
                  {item.snippet && (
                    <span className="search-result-snippet">{renderHighlighted(item.snippet)}</span>
                  )}
                  {subtitle && <span className="search-result-meta">{subtitle}</span>}
                </span>
              </button>
            );
          })
        )}
      </div>

      <div className="search-modal-footer">
        <span><kbd>↑</kbd><kbd>↓</kbd> navigate</span>
        <span><kbd>↵</kbd> open</span>
        <span><kbd>Esc</kbd> close</span>
      </div>
    </Modal>
  );
}

/** Splits safe `\u0002…\u0003` highlight sentinels into React text and `<mark>` nodes (no innerHTML). */
function renderHighlighted(text: string): React.ReactNode {
  if (!text.includes("\u0002")) return text;
  const parts: React.ReactNode[] = [];
  let cursor = 0;
  let key = 0;

  while (cursor < text.length) {
    const start = text.indexOf("\u0002", cursor);
    if (start === -1) {
      parts.push(text.slice(cursor));
      break;
    }
    if (start > cursor) parts.push(text.slice(cursor, start));
    const end = text.indexOf("\u0003", start + 1);
    if (end === -1) {
      parts.push(text.slice(start + 1));
      break;
    }
    parts.push(<mark key={key++}>{text.slice(start + 1, end)}</mark>);
    cursor = end + 1;
  }

  return parts;
}

function highlightSubstring(text: string, needleLower: string): string {
  const idx = text.toLowerCase().indexOf(needleLower);
  if (idx === -1) return text;
  return `${text.slice(0, idx)}\u0002${text.slice(idx, idx + needleLower.length)}\u0003${text.slice(idx + needleLower.length)}`;
}

function blockKind(block: StoredBlock): SearchKind | null {
  if (block.type === "page") return "page";
  if (block.type === "table") return "table";
  if (block.type === "conversation") return "channel";
  if (block.type === "app") return "app";
  if (block.type === "agent") return "agent";
  return null;
}

function fallbackTitle(kind: SearchKind): string {
  if (kind === "channel") return "Channel";
  if (kind === "table") return "Untitled table";
  if (kind === "row") return "Untitled row";
  if (kind === "app") return "Untitled app";
  if (kind === "agent") return "Untitled agent";
  return "Untitled";
}

function kindLabel(kind: SearchKind): string {
  if (kind === "page") return "Page";
  if (kind === "table") return "Table";
  if (kind === "row") return "Row";
  if (kind === "channel") return "Channel";
  if (kind === "message") return "Message";
  if (kind === "app") return "App";
  return "Agent";
}

function kindIcon(kind: SearchKind) {
  if (kind === "table" || kind === "row") return appIcons.database;
  if (kind === "channel") return appIcons.hashtag;
  if (kind === "message") return appIcons.conversation;
  if (kind === "app") return appIcons.code;
  if (kind === "agent") return appIcons.robot;
  return appIcons.page;
}

function buildSubtitle(item: SearchResult): string | null {
  const parts: string[] = [];
  if (item.kind !== "message" && item.parentTitle) {
    parts.push(`in ${item.parentTitle}`);
  }
  if (item.updatedAt) {
    const date = new Date(item.updatedAt);
    if (!Number.isNaN(date.getTime())) {
      parts.push(date.toLocaleDateString());
    }
  }
  return parts.length > 0 ? parts.join(" · ") : null;
}
