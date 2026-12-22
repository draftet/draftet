import React from "react";
import { createPortal } from "react-dom";
import { appIcons } from "../icons";
import { AppIcon } from "./AppIcon";
import type { TableField, TableFilter, TableOrder } from "../services";

type Condition = { fieldId: string; operator: string; value?: unknown };
type Group = { operator: "and" | "or"; conditions: TableFilter[] };
type Person = { id: string; name: string };

/** What a view saves of its query (`block.properties`). */
export type ViewQueryPatch = {
  filter?: TableFilter | null;
  defaultFilter?: TableFilter | null;
  sort?: TableOrder[];
  sortLocked?: boolean;
  /** Optional reader-filter update applied atomically alongside the saved view properties. */
  readerFilter?: TableFilter | null | undefined;
};

type Props = {
  fields: TableField[];
  people: readonly Person[];
  /** The view's locked presentation filter: applied on top of any reader filter. */
  locked: TableFilter | null;
  /** The view's default filter: where readers start, and what Reset brings back. */
  defaultFilter: TableFilter | null;
  /** The reader's filter shown, on top of the locked one. */
  filter: TableFilter | null;
  /** The order shown, and the view's own. */
  sort: TableOrder[];
  defaultSort: TableOrder[];
  /** Readers can't change the order. */
  sortLocked: boolean;
  /** Who can edit the view: locks and unlocks, and saves the defaults. */
  canSave: boolean;
  onFilterChange: (filter: TableFilter | null) => void;
  onSortChange: (sort: TableOrder[]) => void;
  /** Back to the view's defaults. */
  onReset: () => void;
  onSave: (patch: ViewQueryPatch) => Promise<void>;
  /** At the start of its buttons: what the view shows besides them. */
  extra?: React.ReactNode;
  /** Optional container (e.g. the view tabs bar) to portal the action buttons into. */
  actionsTarget?: HTMLElement | null;
};

/** Fields a view can filter by, and sort by (`Backend.Tables.RowQuery`). */
const filterTypes = new Set<TableField["type"]>([
  "title", "text", "unique_id", "number", "boolean", "datetime", "created_time", "person", "created_by",
  "select", "status", "multi_select",
]);
const sortTypes = new Set<TableField["type"]>([
  "title", "text", "unique_id", "number", "boolean", "datetime", "created_time", "last_edited_time", "select", "status", "created_by",
]);

/**
 * Filtering and sorting a view. Its locked conditions (🔒) and locked order hold for everyone
 * who reads it; the rest are defaults readers change, until they leave. Who can edit the view
 * locks and unlocks each, and saves what they set up as its defaults.
 */
export function ViewQueryBar({
  fields, people, locked, defaultFilter, filter, sort, defaultSort, sortLocked, canSave, onFilterChange, onSortChange, onReset, onSave, extra, actionsTarget,
}: Props) {
  const [open, setOpen] = React.useState<"filter" | "sort" | "locked" | null>(null);
  const [busy, setBusy] = React.useState(false);
  const [error, setError] = React.useState<string | null>(null);
  const filterFields = fields.filter((field) => filterTypes.has(field.type) || (field.type === "rollup" && field.stored));
  const sortFields = fields.filter((field) => sortTypes.has(field.type) || (field.type === "rollup" && field.stored));
  const lockedItems = items(locked);
  const readerItems = items(filter);
  const filterChanged = JSON.stringify(completePart(filter)) !== JSON.stringify(defaultFilter);
  const sortChanged = JSON.stringify(sort) !== JSON.stringify(defaultSort);
  const changed = filterChanged || sortChanged;
  // Conditions any of which shows a row: one alone can't be unlocked without showing more.
  const lockedEither = lockedItems.length > 1 && groupOperator(locked) === "or";
  const describe = (item: TableFilter) => describeFilter(item, fields, people);

  async function run(action: () => Promise<void>) {
    setBusy(true);
    setError(null);
    try {
      await action();
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : "Saving the view failed");
    } finally {
      setBusy(false);
    }
  }

  const lock = (index: number) => run(async () => {
    const item = readerItems[index];
    const nextDefault = without(defaultFilter, item);
    const nextReader = fromItems(readerItems.filter((_, at) => at !== index), groupOperator(filter));
    const matchesDefault = JSON.stringify(completePart(nextReader)) === JSON.stringify(nextDefault);
    await onSave({
      filter: withItem(locked, item),
      defaultFilter: nextDefault,
      readerFilter: matchesDefault ? undefined : nextReader,
    });
  });

  const unlock = (index: number) => run(async () => {
    const item = lockedItems[index];
    const nextLocked = fromItems(lockedItems.filter((_, at) => at !== index), groupOperator(locked));
    const nextDefault = withItem(defaultFilter, item);
    const nextReader = withItem(filter, item);
    const matchesDefault = JSON.stringify(completePart(nextReader)) === JSON.stringify(nextDefault);
    await onSave({
      filter: nextLocked,
      defaultFilter: nextDefault,
      readerFilter: matchesDefault ? undefined : nextReader,
    });
  });

  const hasChips = lockedItems.length > 0 || readerItems.length > 0 || sort.length > 0;

  const actions = (
    <div className="view-query-actions">
      {extra}
      {changed && <button type="button" className="view-query-link" onClick={onReset}>Reset</button>}
      {changed && canSave && (
        <button
          type="button"
          className="view-query-save"
          disabled={busy}
          title="Make these the view's defaults"
          onClick={() => void run(() => onSave({ defaultFilter: completePart(filter), readerFilter: undefined, ...(sortLocked ? {} : { sort }) }))}
        >
          Save to view
        </button>
      )}
      <button type="button" className="view-query-button" aria-expanded={open === "filter"} onClick={() => setOpen(open === "filter" ? null : "filter")}>
        <AppIcon icon={appIcons.filter} size={14} />
        <span>Filter</span>
      </button>
      {(!sortLocked || canSave) && (
        <button type="button" className="view-query-button" aria-expanded={open === "sort"} onClick={() => setOpen(open === "sort" ? null : "sort")}>
          <AppIcon icon={appIcons.sort} size={14} />
          <span>Sort</span>
        </button>
      )}
    </div>
  );

  const chips = (
    <div className="view-query-chips">
      {lockedItems.map((item, index) => (
        <span key={`locked-${index}`} className="view-query-chip view-query-chip-locked">
          {canSave && !lockedEither ? (
            <button type="button" aria-label="Unlock" title="Locked: everyone sees only these rows. Click to make it a default readers can remove." disabled={busy} onClick={() => void unlock(index)}>
              <AppIcon icon={appIcons.lock} size={12} />
            </button>
          ) : (
            <AppIcon icon={appIcons.lock} size={12} />
          )}
          {canSave ? <button type="button" onClick={() => setOpen("locked")}>{describe(item)}</button> : <span>{describe(item)}</span>}
        </span>
      ))}
      {lockedEither && <small className="view-query-join">any of these</small>}
      {readerItems.map((item, index) => (
        <span key={`reader-${index}`} className="view-query-chip">
          {canSave && (
            <button type="button" className="view-query-chip-unlocked" aria-label="Lock" title="Lock: everyone sees only these rows, and can't remove them." disabled={busy || !complete(item)} onClick={() => void lock(index)}>
              <AppIcon icon={appIcons.unlock} size={12} />
            </button>
          )}
          <button type="button" onClick={() => setOpen("filter")}>{describe(item)}</button>
          <button type="button" aria-label="Remove filter" onClick={() => onFilterChange(fromItems(readerItems.filter((_, at) => at !== index), groupOperator(filter)))}>
            <AppIcon icon={appIcons.close} size={12} />
          </button>
        </span>
      ))}
      {sort.length > 0 && (
        <span className={sortLocked ? "view-query-chip view-query-chip-locked" : "view-query-chip"}>
          {canSave ? (
            <button
              type="button"
              className={sortLocked ? undefined : "view-query-chip-unlocked"}
              aria-label={sortLocked ? "Unlock the order" : "Lock the order"}
              title={sortLocked ? "Locked: readers can't change the order. Click to unlock." : "Lock: readers can't change the order."}
              disabled={busy}
              onClick={() => void run(() => onSave({ sort, sortLocked: !sortLocked }))}
            >
              <AppIcon icon={sortLocked ? appIcons.lock : appIcons.unlock} size={12} />
            </button>
          ) : sortLocked && <AppIcon icon={appIcons.lock} size={12} />}
          {!sortLocked || canSave ? (
            <button type="button" onClick={() => setOpen("sort")}>
              <AppIcon icon={appIcons.sort} size={12} />
              <span>{describeSort(sort, fields)}</span>
            </button>
          ) : <span>{describeSort(sort, fields)}</span>}
        </span>
      )}
    </div>
  );

  const showBody = !actionsTarget || hasChips || Boolean(error) || open !== null;

  return (
    <>
      {actionsTarget && createPortal(actions, actionsTarget)}
      {showBody && (
        <div className={actionsTarget && !hasChips && !error ? "view-query view-query-floating" : "view-query"}>
          {(!actionsTarget || hasChips) && (
            <div className="view-query-bar">
              {chips}
              {!actionsTarget && actions}
            </div>
          )}
          {error && <p className="view-settings-error" role="alert">{error}</p>}
          {open === "filter" && (
            <Popover onClose={() => setOpen(null)}>
              <FilterEditor
                title="Filter"
                note={lockedItems.length > 0 ? "On top of the view's locked filter." : undefined}
                fields={filterFields}
                people={people}
                filter={filter}
                onChange={onFilterChange}
              />
            </Popover>
          )}
          {open === "locked" && (
            <Popover onClose={() => setOpen(null)}>
              <LockedEditor
                fields={filterFields}
                people={people}
                locked={locked}
                busy={busy}
                onSave={(next) => void run(async () => {
                  await onSave({ filter: next });
                  setOpen(null);
                })}
                onCancel={() => setOpen(null)}
              />
            </Popover>
          )}
          {open === "sort" && (
            <Popover onClose={() => setOpen(null)}>
              <SortEditor fields={sortFields} sort={sort} onChange={(next) => sortLocked ? void run(() => onSave({ sort: next })) : onSortChange(next)} />
            </Popover>
          )}
        </div>
      )}
    </>
  );
}

export function describeSort(sort: readonly TableOrder[], fields: readonly TableField[]): string {
  return sort.map((order) => `${fieldName(fields, order.fieldId)} ${order.direction === "asc" ? "↑" : "↓"}`).join(", ");
}

/** The filter and one more condition, joined at its top when it joins with "and". */
function withItem(filter: TableFilter | null, item: TableFilter): TableFilter | null {
  if (filter && "conditions" in filter && filter.operator === "and") return { operator: "and", conditions: [...filter.conditions, item] } as Group;
  return bothFilters(filter, item);
}

/** The filter without one of the conditions it joins at its top. */
function without(filter: TableFilter | null, item: TableFilter): TableFilter | null {
  const key = JSON.stringify(item);
  return fromItems(items(filter).filter((entry) => JSON.stringify(entry) !== key), groupOperator(filter));
}

/** The locked filter, edited as a draft and saved at once: it decides who sees which rows. */
function LockedEditor({ fields, people, locked, busy, onSave, onCancel }: {
  fields: TableField[];
  people: readonly Person[];
  locked: TableFilter | null;
  busy: boolean;
  onSave: (filter: TableFilter | null) => void;
  onCancel: () => void;
}) {
  const [draft, setDraft] = React.useState<TableFilter | null>(locked);
  return (
    <>
      <FilterEditor
        title="Locked filter"
        note="Everyone who reads this view sees only these rows, and can't remove them."
        fields={fields}
        people={people}
        filter={draft}
        onChange={setDraft}
      />
      <div className="view-query-popover-footer">
        <button type="button" onClick={onCancel}>Cancel</button>
        <button type="button" className="view-query-save" disabled={busy || !complete(draft)} onClick={() => onSave(draft)}>Save</button>
      </div>
    </>
  );
}

/** A list of conditions joined by "and" or "or"; a condition can be a group of its own, one level deep. */
function FilterEditor({ title, note, fields, people, filter, onChange }: {
  title: string;
  note?: string;
  fields: TableField[];
  people: readonly Person[];
  filter: TableFilter | null;
  onChange: (filter: TableFilter | null) => void;
}) {
  const list = items(filter);
  const operator = groupOperator(filter);
  const set = (next: TableFilter[], nextOperator = operator) => onChange(fromItems(next, nextOperator));
  const newCondition = (): Condition => {
    const field = fields[0];
    return { fieldId: field?.id ?? "", operator: operatorsFor(field)[0] ?? "equals" };
  };

  return (
    <div className="view-query-editor">
      <h3>{title}</h3>
      {note && <p className="view-query-note">{note}</p>}
      {list.length === 0 && <p className="view-query-note">No conditions.</p>}
      {list.map((item, index) => (
        <div className="view-query-item" key={index}>
          <JoinLabel index={index} operator={operator} onToggle={() => set(list, operator === "and" ? "or" : "and")} />
          {"conditions" in item ? (
            <div className="view-query-group">
              {item.conditions.map((inner, innerIndex) => (
                <div className="view-query-item" key={innerIndex}>
                  <JoinLabel
                    index={innerIndex}
                    operator={item.operator}
                    onToggle={() => set(list.map((entry, at) => at === index ? { ...item, operator: item.operator === "and" ? "or" : "and" } : entry))}
                  />
                  <ConditionEditor
                    fields={fields}
                    people={people}
                    condition={inner as Condition}
                    onChange={(next) => set(list.map((entry, at) => at === index ? { ...item, conditions: item.conditions.map((c, i) => i === innerIndex ? next : c) } : entry))}
                    onRemove={() => {
                      const rest = item.conditions.filter((_, i) => i !== innerIndex);
                      set(rest.length === 0 ? list.filter((_, at) => at !== index) : list.map((entry, at) => at === index ? (rest.length === 1 ? rest[0] : { ...item, conditions: rest }) : entry));
                    }}
                  />
                </div>
              ))}
              <button type="button" className="view-query-link" onClick={() => set(list.map((entry, at) => at === index ? { ...item, conditions: [...item.conditions, newCondition()] } : entry))}>
                + Condition in this group
              </button>
            </div>
          ) : (
            <ConditionEditor
              fields={fields}
              people={people}
              condition={item}
              onChange={(next) => set(list.map((entry, at) => at === index ? next : entry))}
              onRemove={() => set(list.filter((_, at) => at !== index))}
            />
          )}
        </div>
      ))}
      <div className="view-query-add">
        <button type="button" className="view-query-link" disabled={fields.length === 0} onClick={() => set([...list, newCondition()])}>+ Condition</button>
        <button
          type="button"
          className="view-query-link"
          disabled={fields.length === 0}
          onClick={() => set([...list, { operator: operator === "and" ? "or" : "and", conditions: [newCondition(), newCondition()] }])}
        >
          + Group
        </button>
      </div>
    </div>
  );
}

function JoinLabel({ index, operator, onToggle }: { index: number; operator: "and" | "or"; onToggle: () => void }) {
  if (index === 0) return <span className="view-query-join">Where</span>;
  return (
    <button type="button" className="view-query-join view-query-join-toggle" title="Switch between and / or" onClick={onToggle}>
      {operator}
    </button>
  );
}

function ConditionEditor({ fields, people, condition, onChange, onRemove }: {
  fields: TableField[];
  people: readonly Person[];
  condition: Condition;
  onChange: (condition: Condition) => void;
  onRemove: () => void;
}) {
  const field = fields.find((item) => item.id === condition.fieldId);
  const operators = operatorsFor(field);
  const isBoolean = field?.type === "boolean";
  const needsValue = condition.operator !== "is_empty" && condition.operator !== "is_not_empty";
  const value = condition.value;
  const lower = Array.isArray(value) ? value[0] : value;
  const booleanChoice = isBoolean
    ? ((condition.operator === "equals" && value === true) || (condition.operator === "not_equals" && value === false)
        ? "checked"
        : (condition.operator === "not_equals" && value === true) || (condition.operator === "equals" && value === false)
          ? "unchecked"
          : "")
    : "";

  return (
    <div className="view-query-condition">
      <select aria-label="Field" value={condition.fieldId} onChange={(event) => {
        const next = fields.find((item) => item.id === event.currentTarget.value);
        onChange({ fieldId: event.currentTarget.value, operator: operatorsFor(next)[0] ?? "equals" });
      }}>
        {fields.map((item) => <option key={item.id} value={item.id}>{item.name}</option>)}
      </select>
      <select aria-label="Condition" value={isBoolean ? "equals" : condition.operator} onChange={(event) => {
        const operator = event.currentTarget.value;
        onChange(operator === "is_empty" || operator === "is_not_empty" ? { fieldId: condition.fieldId, operator } : { ...condition, operator, value: operator === "between" ? [lower ?? "", ""] : lower });
      }}>
        {operators.map((item) => <option key={item} value={item}>{operatorLabel(item, field)}</option>)}
      </select>
      {field && needsValue && (
        isBoolean ? (
          <select
            aria-label="Value"
            value={booleanChoice}
            onChange={(event) => {
              const choice = event.currentTarget.value;
              if (choice === "checked") onChange({ fieldId: condition.fieldId, operator: "equals", value: true });
              else if (choice === "unchecked") onChange({ fieldId: condition.fieldId, operator: "equals", value: false });
              else onChange({ fieldId: condition.fieldId, operator: "equals", value: undefined });
            }}
          >
            <option value="">Choose</option>
            <option value="checked">Checked</option>
            <option value="unchecked">Not checked</option>
          </select>
        ) : condition.operator === "between" ? (
          <span className="view-query-between">
            <ValueInput field={field} people={people} value={Array.isArray(value) ? value[0] : undefined} onChange={(next) => onChange({ ...condition, value: [next, Array.isArray(value) ? value[1] : ""] })} />
            <span>and</span>
            <ValueInput field={field} people={people} value={Array.isArray(value) ? value[1] : undefined} onChange={(next) => onChange({ ...condition, value: [Array.isArray(value) ? value[0] : "", next] })} />
          </span>
        ) : (
          <ValueInput field={field} people={people} value={value} onChange={(next) => onChange({ ...condition, value: next })} />
        )
      )}
      <button type="button" className="view-query-remove" aria-label="Remove condition" onClick={onRemove}>
        <AppIcon icon={appIcons.close} size={13} />
      </button>
    </div>
  );
}

function ValueInput({ field, people, value, onChange }: {
  field: TableField;
  people: readonly Person[];
  value: unknown;
  onChange: (value: unknown) => void;
}) {
  if (field.type === "person" || field.type === "created_by") {
    const current = value && typeof value === "object" && "dynamic" in value ? "__me__" : typeof value === "string" ? value : "";
    return (
      <select aria-label="Value" value={current} onChange={(event) => onChange(event.currentTarget.value === "__me__" ? { dynamic: "current_user" } : event.currentTarget.value || undefined)}>
        <option value="">Choose a person</option>
        <option value="__me__">Me (whoever is looking)</option>
        {people.map((person) => <option key={person.id} value={person.id}>{person.name}</option>)}
      </select>
    );
  }
  if (field.type === "select" || field.type === "status" || field.type === "multi_select") {
    return (
      <select aria-label="Value" value={typeof value === "string" ? value : ""} onChange={(event) => onChange(event.currentTarget.value || undefined)}>
        <option value="">Choose an option</option>
        {field.options.map((option) => <option key={option.id} value={option.id}>{option.name}</option>)}
      </select>
    );
  }
  if (field.type === "boolean") {
    return (
      <select aria-label="Value" value={value === true ? "true" : value === false ? "false" : ""} onChange={(event) => onChange(event.currentTarget.value === "" ? undefined : event.currentTarget.value === "true")}>
        <option value="">Choose</option>
        <option value="true">Checked</option>
        <option value="false">Not checked</option>
      </select>
    );
  }
  const type = field.type === "datetime" || field.type === "created_time" || field.type === "last_edited_time" ? "date" : field.type === "title" || field.type === "text" ? "text" : "number";
  return (
    <input
      aria-label="Value"
      type={type}
      step={type === "number" ? "any" : undefined}
      value={typeof value === "string" ? value : ""}
      onChange={(event) => onChange(event.currentTarget.value === "" ? undefined : event.currentTarget.value)}
    />
  );
}

/** Sort rules in order: the first decides, the next breaks its ties. */
function SortEditor({ fields, sort, onChange }: { fields: TableField[]; sort: TableOrder[]; onChange: (sort: TableOrder[]) => void }) {
  const unused = fields.filter((field) => !sort.some((order) => order.fieldId === field.id));
  const move = (index: number, by: number) => {
    const next = [...sort];
    const [item] = next.splice(index, 1);
    next.splice(index + by, 0, item);
    onChange(next);
  };
  return (
    <div className="view-query-editor">
      <h3>Sort</h3>
      {sort.length === 0 && <p className="view-query-note">The table's manual order.</p>}
      {sort.map((order, index) => (
        <div className="view-query-condition" key={order.fieldId}>
          <span className="view-query-join">{index === 0 ? "By" : "then"}</span>
          <select aria-label="Sort field" value={order.fieldId} onChange={(event) => onChange(sort.map((item, at) => at === index ? { ...item, fieldId: event.currentTarget.value } : item))}>
            {fields.filter((field) => field.id === order.fieldId || !sort.some((item) => item.fieldId === field.id)).map((field) => <option key={field.id} value={field.id}>{field.name}</option>)}
          </select>
          <select aria-label="Direction" value={order.direction} onChange={(event) => onChange(sort.map((item, at) => at === index ? { ...item, direction: event.currentTarget.value === "desc" ? "desc" : "asc" } : item))}>
            <option value="asc">Ascending</option>
            <option value="desc">Descending</option>
          </select>
          <button type="button" className="view-query-remove" aria-label="Move up" disabled={index === 0} onClick={() => move(index, -1)}>↑</button>
          <button type="button" className="view-query-remove" aria-label="Move down" disabled={index === sort.length - 1} onClick={() => move(index, 1)}>↓</button>
          <button type="button" className="view-query-remove" aria-label="Remove sort" onClick={() => onChange(sort.filter((_, at) => at !== index))}>
            <AppIcon icon={appIcons.close} size={13} />
          </button>
        </div>
      ))}
      <div className="view-query-add">
        <button type="button" className="view-query-link" disabled={unused.length === 0 || sort.length >= 3} onClick={() => onChange([...sort, { fieldId: unused[0].id, direction: "asc", nulls: "last" }])}>
          + Sort
        </button>
      </div>
    </div>
  );
}

function Popover({ onClose, children }: { onClose: () => void; children: React.ReactNode }) {
  const ref = React.useRef<HTMLDivElement>(null);
  React.useEffect(() => {
    function onKeyDown(event: KeyboardEvent) {
      if (event.key === "Escape") onClose();
    }
    function onPointerDown(event: PointerEvent) {
      if (ref.current && !ref.current.contains(event.target as Node) && !(event.target as Element).closest?.(".view-query-bar, .view-query-actions")) onClose();
    }
    window.addEventListener("keydown", onKeyDown);
    window.addEventListener("pointerdown", onPointerDown);
    return () => {
      window.removeEventListener("keydown", onKeyDown);
      window.removeEventListener("pointerdown", onPointerDown);
    };
  }, [onClose]);
  return <div className="view-query-popover" ref={ref}>{children}</div>;
}

/** The conditions a filter joins at its top. */
function items(filter: TableFilter | null): TableFilter[] {
  if (!filter) return [];
  if ("conditions" in filter) return filter.conditions;
  return [filter];
}

function groupOperator(filter: TableFilter | null): "and" | "or" {
  return filter && "conditions" in filter ? filter.operator : "and";
}

function fromItems(list: TableFilter[], operator: "and" | "or"): TableFilter | null {
  if (list.length === 0) return null;
  if (list.length === 1 && !("conditions" in list[0])) return list[0];
  return { operator, conditions: list } as Group;
}

/** A filter whose every condition has what it needs; incomplete ones are left out of queries. */
export function complete(filter: TableFilter | null): boolean {
  if (!filter) return true;
  if ("conditions" in filter) return filter.conditions.every(complete);
  if (filter.operator === "is_empty" || filter.operator === "is_not_empty") return true;
  if (Array.isArray(filter.value)) return filter.value.every((item) => item !== undefined && item !== "");
  return filter.value !== undefined && filter.value !== "";
}

/** The conditions of a filter that are complete; `null` when none is. */
export function completePart(filter: TableFilter | null): TableFilter | null {
  if (!filter) return null;
  if (!("conditions" in filter)) return complete(filter) ? filter : null;
  const kept = filter.conditions.map(completePart).filter((item): item is TableFilter => item !== null);
  return fromItems(kept, filter.operator);
}

/** Both filters: rows must match each. */
export function bothFilters(first: TableFilter | null, second: TableFilter | null): TableFilter | null {
  if (!first) return second;
  if (!second) return first;
  return { operator: "and", conditions: [first, second] } as Group;
}

export function describeFilter(filter: TableFilter, fields: readonly TableField[], people: readonly Person[]): string {
  if ("conditions" in filter) return `(${filter.conditions.map((item) => describeFilter(item, fields, people)).join(` ${filter.operator} `)})`;
  const field = fields.find((item) => item.id === filter.fieldId);
  const name = field?.name ?? "deleted field";
  if (filter.operator === "is_empty" || filter.operator === "is_not_empty") return `${name} ${operatorLabel(filter.operator, field)}`;
  if (field?.type === "boolean") {
    const checked = (filter.operator === "equals" && filter.value === true) || (filter.operator === "not_equals" && filter.value === false);
    const unchecked = (filter.operator === "not_equals" && filter.value === true) || (filter.operator === "equals" && filter.value === false);
    if (checked) return `${name} is checked`;
    if (unchecked) return `${name} is not checked`;
  }
  const show = (value: unknown): string => {
    if (value && typeof value === "object" && "dynamic" in value) return "me";
    if (typeof value === "boolean") return value ? "checked" : "not checked";
    if (typeof value !== "string") return "…";
    const option = field?.options.find((item) => item.id === value);
    if (option) return option.name;
    const person = people.find((item) => item.id === value);
    return person?.name ?? value;
  };
  const value = Array.isArray(filter.value) ? `${show(filter.value[0])} and ${show(filter.value[1])}` : show(filter.value);
  return `${name} ${operatorLabel(filter.operator, field)} ${value}`;
}

function fieldName(fields: readonly TableField[], id: string): string {
  return fields.find((field) => field.id === id)?.name ?? "deleted field";
}

function operatorsFor(field: TableField | undefined): string[] {
  switch (field?.type) {
    case "unique_id":
    case "number":
    case "rollup":
    case "datetime":
    case "created_time":
    case "last_edited_time":
      return ["equals", "not_equals", "greater_than", "less_than", "greater_than_or_equal", "less_than_or_equal", "between", "is_empty", "is_not_empty"];
    case "person":
    case "multi_select":
      return ["contains", "is_empty", "is_not_empty"];
    case "file":
      return ["is_empty", "is_not_empty"];
    case "title":
    case "text":
      return ["contains", "equals", "not_equals", "starts_with", "is_empty", "is_not_empty"];
    case "created_by":
      return ["equals"];
    case "boolean":
      return ["equals"];
    case "select":
    case "status":
      return ["equals", "not_equals", "is_empty", "is_not_empty"];
    default:
      return [];
  }
}

function operatorLabel(value: string, field: TableField | undefined): string {
  const time = field?.type === "datetime" || field?.type === "created_time" || field?.type === "last_edited_time";
  const labels: Record<string, string> = time
    ? {
        equals: "is on",
        not_equals: "is not on",
        greater_than: "is after",
        less_than: "is before",
        greater_than_or_equal: "is on or after",
        less_than_or_equal: "is on or before",
      }
    : {
        greater_than: ">",
        less_than: "<",
        greater_than_or_equal: "≥",
        less_than_or_equal: "≤",
      };
  return labels[value] ?? {
    equals: "is",
    not_equals: "is not",
    between: "is between",
    contains: "contains",
    starts_with: "starts with",
    is_empty: "is empty",
    is_not_empty: "is not empty",
  }[value] ?? value;
}
