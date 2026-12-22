/**
 * Views of a table kept on this device (`kept_table_rows`, see `Backend.TableSync`): a view's
 * filter and order compiled to SQL with the server's semantics (`Backend.Tables.RowQuery`), so
 * the device shows the rows the server would, in the same order.
 *
 * - Text compares case-insensitively (`n_lower`) and sorts in the server's collation (`en`),
 *   by its first 200 characters.
 * - Dates compare as UTC timestamps; a date without time is its midnight (`n_time`).
 * - `not_equals` and `is_empty` match empty cells, `not_in` doesn't; empty values sort last
 *   unless asked otherwise; ties go by the manual order, then row id (a unique id never ties).
 * - Without an order, rows follow the table's order, or the view's where rows were moved by hand.
 *
 * The functions and the collation are registered on the database (`registerTableQueryFunctions`).
 */

const titleTypes = ["title"];
const systemColumns = {
  created_time: "n_time(r.created_at)",
  last_edited_time: "n_time(r.updated_at)",
  created_by: "r.created_by",
  unique_id: "r.unique_number",
};

/** The server's kinds of fields (`RowQuery.field_kind/1`). */
export function fieldKind(field) {
  switch (field.type) {
    case "title":
    case "text":
      return "text";
    case "number":
    case "unique_id":
      return "number";
    case "boolean":
      return "boolean";
    case "datetime":
    case "created_time":
    case "last_edited_time":
      return "datetime";
    case "select":
    case "status":
    case "created_by":
      return "option";
    case "multi_select":
    case "person":
    case "file":
    case "relation":
      return field.type;
    case "rollup":
      return rollupKind(field.config?.aggregation);
    default:
      throw new Error(`Unknown field type ${field.type}`);
  }
}

function rollupKind(aggregation) {
  const numbers = ["count", "count_values", "count_unique", "count_empty", "count_not_empty", "percent_empty", "percent_not_empty", "sum", "avg", "median", "min", "max", "range"];
  if (numbers.includes(aggregation)) return "rollup_number";
  if (["earliest", "latest", "date_range"].includes(aggregation)) return "rollup_datetime";
  return "rollup_text";
}

function cellPath(field, suffix = "") {
  if (typeof field.n !== "number") throw new Error(`Field ${field.id} has no number`);
  return `'$."${field.n}"${suffix}'`;
}

/** The SQL value of `field` in row `r` that filters and orders compare. */
function valueExpression(field) {
  if (titleTypes.includes(field.type)) return "NULLIF(r.title, '')";
  if (field.type in systemColumns) return systemColumns[field.type];
  const cell = (suffix = "") => `json_extract(r.cells_json, ${cellPath(field, suffix)})`;
  switch (fieldKind(field)) {
    case "text":
    case "option":
      return cell();
    case "number":
      return `CAST(${cell()} AS REAL)`;
    case "boolean":
      return `coalesce(${cell()}, 0)`;
    case "datetime":
      return `n_time(${cell()})`;
    case "rollup_number":
      return `CASE WHEN ${cell(".t")} = 'number' THEN CAST(${cell(".v")} AS REAL) END`;
    case "rollup_datetime":
      return `CASE WHEN ${cell(".t")} = 'datetime' THEN n_time(${cell(".v")}) END`;
    case "rollup_text":
      return `CASE WHEN json_type(r.cells_json, ${cellPath(field, ".v")}) = 'text' THEN ${cell(".v")} END`;
    default:
      throw new Error(`Field ${field.id} has no single value`);
  }
}

/**
 * What a view of a kept table shows besides rows, as the server would say it
 * (`Backend.Tables.serialize_table_metadata_for_user/3`): the table's fields in the view's order,
 * the view's default filter and sort, and its locked presentation filter. `properties` are the
 * view block's; `taskSource` comes with the copy (`Backend.TableSync`).
 */
export function viewMetadata({ tableId, viewId, fields, properties, taskSource, schemaOwnedByApp = false, pagesEnabled = true }) {
  const byId = new Map(fields.map((field) => [field.id, field]));
  const ordered = [...new Set(viewId && Array.isArray(properties?.fieldOrder) ? properties.fieldOrder : [])]
    .map((id) => byId.get(id))
    .filter(Boolean);
  const orderedIds = new Set(ordered.map((field) => field.id));
  return {
    tableId,
    viewId,
    taskSource: taskSource ?? null,
    schemaOwnedByApp: Boolean(schemaOwnedByApp),
    pagesEnabled: pagesEnabled !== false,
    fields: [...ordered, ...fields.filter((field) => !orderedIds.has(field.id))],
    viewQuery: {
      filter: viewId ? ("filter" in properties ? properties.filter : {}) : {},
      orderBy: viewId ? ("sort" in properties ? properties.sort : []) : [],
      securityFilter: null,
    },
  };
}

/**
 * A view's filter within the one the user reads it through (`Backend.Tables.RowQuery`): rows
 * must match both, `current_user` in either the user asking.
 */
export function securedFilter(filter, securityFilter, actorId) {
  const resolve = (condition) =>
    "conditions" in condition
      ? { ...condition, conditions: condition.conditions.map(resolve) }
      : condition.value?.dynamic === "current_user"
        ? { ...condition, value: actorId }
        : condition;
  const shown = filter && Object.keys(filter).length > 0 ? resolve(filter) : null;
  if (!securityFilter) return shown;
  const security = resolve(securityFilter);
  return shown && JSON.stringify(shown) !== JSON.stringify(security) ? { operator: "and", conditions: [security, shown] } : security;
}

/** `{ sql, params }`: a view's filter as a condition on row `r`; `TRUE` without one. */
export function compileFilter(filter, fieldsById) {
  const params = [];
  const sql = filter && Object.keys(filter).length > 0 ? compileCondition(filter, fieldsById, params) : "TRUE";
  return { sql, params };
}

function compileCondition(filter, fieldsById, params) {
  if ("conditions" in filter) {
    const joiner = filter.operator === "or" ? " OR " : " AND ";
    return `(${filter.conditions.map((condition) => compileCondition(condition, fieldsById, params)).join(joiner)})`;
  }
  const field = fieldsById.get(filter.fieldId);
  if (!field) throw new Error(`Unknown filter field ${filter.fieldId}`);
  const kind = fieldKind(field);
  const { operator, value } = filter;
  const param = (item) => {
    params.push(item);
    return "?";
  };

  if (["multi_select", "person", "file", "relation"].includes(kind)) return collectionCondition(field, operator, value, param);

  const expression = valueExpression(field);
  if (kind === "boolean") {
    if (operator === "equals") return `${expression} = ${param(value ? 1 : 0)}`;
    if (operator === "not_equals") return `${expression} != ${param(value ? 1 : 0)}`;
    throw new Error(`Operator ${operator} is not valid for field ${field.id}`);
  }
  if (operator === "is_empty") return `${expression} IS NULL`;
  if (operator === "is_not_empty") return `${expression} IS NOT NULL`;

  switch (kind) {
    case "text":
    case "rollup_text":
      return textCondition(expression, operator, value, param);
    case "number":
    case "rollup_number":
      return orderedCondition(expression, operator, value, (item) => `CAST(${param(String(item))} AS REAL)`);
    case "datetime":
    case "rollup_datetime":
      return orderedCondition(expression, operator, value, (item) => `n_time(${param(String(item))})`);
    case "option":
      if (operator === "equals") return `${expression} = ${param(value)}`;
      if (operator === "not_equals") return `${expression} IS NOT ${param(value)}`;
      if (operator === "in") return `${expression} IN (${value.map(param).join(", ")})`;
      if (operator === "not_in") return `${expression} NOT IN (${value.map(param).join(", ")})`;
      break;
  }
  throw new Error(`Operator ${operator} is not valid for field ${field.id}`);
}

function textCondition(expression, operator, value, param) {
  switch (operator) {
    case "equals":
      return `n_lower(${expression}) = n_lower(${param(value)})`;
    case "not_equals":
      return `n_lower(${expression}) IS NOT n_lower(${param(value)})`;
    case "contains":
      return `n_lower(${expression}) LIKE '%' || n_lower(${param(escapeLike(value))}) || '%' ESCAPE '\\'`;
    case "starts_with":
      return `n_lower(${expression}) LIKE n_lower(${param(escapeLike(value))}) || '%' ESCAPE '\\'`;
  }
  throw new Error(`Operator ${operator} is not valid for text`);
}

function orderedCondition(expression, operator, value, cast) {
  const comparisons = {
    equals: "=",
    not_equals: "IS NOT",
    greater_than: ">",
    greater_than_or_equal: ">=",
    less_than: "<",
    less_than_or_equal: "<=",
  };
  if (operator === "between") return `${expression} BETWEEN ${cast(value[0])} AND ${cast(value[1])}`;
  if (operator in comparisons) return `${expression} ${comparisons[operator]} ${cast(value)}`;
  throw new Error(`Operator ${operator} is not valid for ordered values`);
}

function collectionCondition(field, operator, value, param) {
  const items = `json_each(r.cells_json, ${cellPath(field)})`;
  switch (operator) {
    case "is_empty":
      return `coalesce(json_array_length(r.cells_json, ${cellPath(field)}), 0) = 0`;
    case "is_not_empty":
      return `coalesce(json_array_length(r.cells_json, ${cellPath(field)}), 0) > 0`;
    case "contains":
      return `EXISTS (SELECT 1 FROM ${items} WHERE value = ${param(value)})`;
    case "contains_any":
      return `EXISTS (SELECT 1 FROM ${items} WHERE value IN (${value.map(param).join(", ")}))`;
    case "contains_all":
      return `(SELECT count(DISTINCT value) FROM ${items} WHERE value IN (${value.map(param).join(", ")})) = ${value.length}`;
  }
  throw new Error(`Operator ${operator} is not valid for field ${field.id}`);
}

function escapeLike(value) {
  return String(value).replaceAll("\\", "\\\\").replaceAll("%", "\\%").replaceAll("_", "\\_");
}

/**
 * `{ sql, params, join, joinParams, index }`: the ORDER BY of a view, ending in the manual order
 * and the row id, and the expression an index can serve it with (`null`: none). The manual order is the
 * table's (`rank`), or with `positioned`, the view's, where its rows were moved by hand.
 */
export function compileOrder(orderBy, fieldsById, viewId, positioned = Boolean(viewId)) {
  const params = [];
  const manual = positioned
    ? { sql: "coalesce(p.rank, r.rank) ASC NULLS LAST", join: "LEFT JOIN kept_view_positions p ON p.user_id = r.user_id AND p.view_id = ? AND p.row_id = r.row_id" }
    : { sql: "r.rank", join: "" };
  const joinParams = positioned ? [viewId] : [];
  if (!orderBy || orderBy.length === 0) {
    return { sql: `${manual.sql}, r.row_id ASC`, params, join: manual.join, joinParams, index: null };
  }
  let index = null;
  const parts = orderBy.map((order, position) => {
    const field = fieldsById.get(order.fieldId);
    if (!field) throw new Error(`Unknown order field ${order.fieldId}`);
    const direction = order.direction === "desc" ? "DESC" : "ASC";
    const nulls = order.nulls === "first" ? "NULLS FIRST" : "NULLS LAST";
    const expression = orderExpression(field, params);
    if (position === 0 && !expression.includes("?")) index = expression;
    return `${expression} ${direction} ${nulls}`;
  });
  // A unique id never ties.
  if (orderBy.some((order) => fieldsById.get(order.fieldId)?.type === "unique_id")) {
    return { sql: [...parts, "r.row_id ASC"].join(", "), params, join: "", joinParams: [], index };
  }
  return { sql: [...parts, manual.sql, "r.row_id ASC"].join(", "), params, join: manual.join, joinParams, index };
}

function orderExpression(field, params) {
  const kind = fieldKind(field);
  if (kind === "text" || kind === "rollup_text") return `substr(n_lower(${valueExpression(field)}), 1, 200) COLLATE en`;
  if (kind === "option" && field.type !== "created_by") {
    // Options sort by their rank, as text.
    const options = field.options ?? [];
    if (options.length === 0) return "NULL";
    const cases = options.map((option) => {
      params.push(option.id, String(option.rank).toLowerCase());
      return "WHEN ? THEN ?";
    });
    return `(CASE ${valueExpression(field)} ${cases.join(" ")} END) COLLATE en`;
  }
  if (["multi_select", "person", "file", "relation"].includes(kind)) throw new Error(`Field ${field.id} does not support ordering`);
  return valueExpression(field);
}

const rowColumns = "r.row_id, r.rank, r.title, r.created_at, r.created_by, r.updated_at, r.updated_by, r.unique_number, r.cells_json";

/**
 * The view's rows in order, as `rowid`s of `kept_table_rows` (`Int32Array`). Only these are
 * sorted; rows are read by `readRows` for the part on screen. An index serving the order is made
 * the first time a view sorts by its expression. `db` is the user's (`UserDb`): their copy.
 */
export function orderedRowIds(db, tableId, { filter = null, orderBy = [], viewId = null } = {}) {
  const fieldsRow = db.exec("SELECT fields_json FROM kept_tables WHERE user_id = ? AND table_id = ?", [db.user, tableId])[0]?.values[0];
  if (!fieldsRow) return new Int32Array(0);
  const fieldsById = new Map(JSON.parse(String(fieldsRow[0])).map((field) => [field.id, field]));
  const where = compileFilter(filter, fieldsById);
  // The server orders by a view's positions only where rows were moved in it.
  const positioned =
    Boolean(viewId) && (db.exec("SELECT 1 FROM kept_view_positions WHERE user_id = ? AND view_id = ? LIMIT 1", [db.user, viewId])[0]?.values.length ?? 0) > 0;
  const order = compileOrder(orderBy, fieldsById, viewId, positioned);
  if (order.index) ensureOrderIndex(db, order.index);
  const sql = `SELECT r.rowid FROM kept_table_rows r ${order.join}
       WHERE r.user_id = ? AND r.table_id = ? AND ${where.sql}
       ORDER BY ${order.sql}`;
  const params = [...order.joinParams, db.user, tableId, ...where.params, ...order.params];
  // One string of ids: reading a million rows one by one takes twice as long. The subquery's
  // rows go to the aggregate in its order.
  const text = db.exec(`SELECT group_concat(rowid) FROM (${sql})`, params)[0]?.values[0]?.[0];
  return text ? Int32Array.from(String(text).split(","), Number) : new Int32Array(0);
}

/** Rows by `rowid`, in that order, as stored, with their cells parsed. */
export function readRows(db, rowIds) {
  if (rowIds.length === 0) return [];
  const ids = Array.from(rowIds);
  const byRowId = new Map(
    (db.exec(`SELECT r.rowid, ${rowColumns} FROM kept_table_rows r WHERE r.rowid IN (${ids.map(() => "?").join(", ")})`, ids)[0]?.values ?? []).map(
      (row) => [Number(row[0]), [...row.slice(1, 9), JSON.parse(String(row[9]))]],
    ),
  );
  return ids.map((id) => byRowId.get(id)).filter(Boolean);
}

/** A window of the view: `{ total, rows }`, rows `offset` to `offset + limit` (`orderedRowIds`). */
export function queryTable(db, tableId, query = {}, offset = 0, limit = 100) {
  const ordered = orderedRowIds(db, tableId, query);
  return { total: ordered.length, rows: readRows(db, ordered.subarray(offset, offset + limit)) };
}

const STATUS_GROUP_ORDER = { to_do: 0, in_progress: 1, complete: 2 };

function combineGroupFilter(baseFilter, condition) {
  if (!baseFilter || (typeof baseFilter === "object" && Object.keys(baseFilter).length === 0)) return condition;
  if (baseFilter.operator === "and" && Array.isArray(baseFilter.conditions)) {
    return { operator: "and", conditions: [...baseFilter.conditions, condition] };
  }
  return { operator: "and", conditions: [baseFilter, condition] };
}

/**
 * Queries grouped rows directly from a kept table in SQLite, matching `Backend.Tables.RowQuery.query_groups/5`.
 * Returns `null` if `groupByFieldId` is missing or not a groupable field type.
 */
export function queryTableGroups(db, tableId, fields, people, request = {}) {
  const groupField = fields.find((f) => f.id === request.groupByFieldId);
  if (!groupField || !["status", "select", "boolean", "person"].includes(groupField.type)) return null;

  const filter = request.filter && Object.keys(request.filter).length > 0 ? request.filter : null;
  const orderBy = Array.isArray(request.orderBy) ? request.orderBy : [];
  const viewId = request.viewId ?? null;
  const limit = Math.max(1, Math.min(200, Number(request.perGroupLimit ?? request.limit) || 25));
  const hideEmpty = Boolean(request.hideEmptyGroups);
  const groupOrder = Array.isArray(request.groupOrder) ? request.groupOrder : [];

  const ordered = orderedRowIds(db, tableId, { filter, orderBy, viewId });
  const keyExpr =
    groupField.type === "person"
      ? `json_extract(cells_json, '$."${groupField.n}"[0]')`
      : `json_extract(cells_json, '$."${groupField.n}"')`;

  // Map rowid -> group key in chunks to avoid SQLite parameter limits.
  const rawByRowId = new Map();
  const allIds = Array.from(ordered);
  for (let start = 0; start < allIds.length; start += 500) {
    const chunk = allIds.slice(start, start + 500);
    const result = db.exec(
      `SELECT rowid, ${keyExpr} FROM kept_table_rows WHERE rowid IN (${chunk.map(() => "?").join(", ")})`,
      chunk,
    )[0]?.values ?? [];
    for (const [rowid, val] of result) rawByRowId.set(Number(rowid), val);
  }

  const validOptionIds =
    groupField.type === "status" || groupField.type === "select"
      ? new Set((groupField.options ?? []).map((o) => o.id))
      : null;

  const normalizeKey = (raw) => {
    if (groupField.type === "status" || groupField.type === "select") {
      return typeof raw === "string" && validOptionIds.has(raw) ? raw : "__none__";
    }
    if (groupField.type === "boolean") {
      return raw === 1 || raw === true || raw === "true" ? "true" : "false";
    }
    return typeof raw === "string" && raw.length > 0 ? raw : "__none__";
  };

  const rowIdsByGroup = new Map();
  for (let i = 0; i < ordered.length; i += 1) {
    const rowid = ordered[i];
    const key = normalizeKey(rawByRowId.get(rowid));
    let list = rowIdsByGroup.get(key);
    if (!list) {
      list = [];
      rowIdsByGroup.set(key, list);
    }
    list.push(rowid);
  }

  const peopleById = new Map((people ?? []).map((p) => [p.id, p]));
  let buckets = [];

  if (groupField.type === "status" || groupField.type === "select") {
    const sortedOptions = [...(groupField.options ?? [])].sort((a, b) => {
      if (groupField.type === "status") {
        const ga = STATUS_GROUP_ORDER[a.group] ?? 99;
        const gb = STATUS_GROUP_ORDER[b.group] ?? 99;
        if (ga !== gb) return ga - gb;
      }
      const ra = String(a.rank ?? "");
      const rb = String(b.rank ?? "");
      if (ra !== rb) return ra < rb ? -1 : 1;
      return a.id < b.id ? -1 : a.id > b.id ? 1 : 0;
    });
    for (const opt of sortedOptions) {
      const ids = rowIdsByGroup.get(opt.id) ?? [];
      buckets.push({
        key: opt.id,
        label: opt.name,
        color: opt.color || "gray",
        statusGroup: opt.group ?? null,
        cellValue: opt.id,
        isEmptyGroup: false,
        filterCondition: { fieldId: groupField.id, operator: "equals", value: opt.id },
        rowIds: ids,
      });
    }
    const noneIds = rowIdsByGroup.get("__none__") ?? [];
    if (noneIds.length > 0) {
      buckets.push({
        key: "__none__",
        label: `No ${groupField.name}`,
        color: "gray",
        statusGroup: null,
        cellValue: null,
        isEmptyGroup: true,
        filterCondition: { fieldId: groupField.id, operator: "is_empty" },
        rowIds: noneIds,
      });
    }
  } else if (groupField.type === "boolean") {
    buckets = [
      {
        key: "true",
        label: groupField.name,
        color: "green",
        statusGroup: null,
        cellValue: true,
        isEmptyGroup: false,
        filterCondition: { fieldId: groupField.id, operator: "equals", value: true },
        rowIds: rowIdsByGroup.get("true") ?? [],
      },
      {
        key: "false",
        label: `Not ${groupField.name}`,
        color: "gray",
        statusGroup: null,
        cellValue: false,
        isEmptyGroup: false,
        filterCondition: { fieldId: groupField.id, operator: "equals", value: false },
        rowIds: rowIdsByGroup.get("false") ?? [],
      },
    ];
  } else if (groupField.type === "person") {
    const personKeys = [...rowIdsByGroup.keys()].filter((k) => k !== "__none__");
    for (const pid of personKeys) {
      const person = peopleById.get(pid);
      buckets.push({
        key: pid,
        label: person?.name || person?.email || pid,
        color: "blue",
        statusGroup: null,
        cellValue: [pid],
        isEmptyGroup: false,
        filterCondition: { fieldId: groupField.id, operator: "contains", value: pid },
        rowIds: rowIdsByGroup.get(pid) ?? [],
      });
    }
    const noneIds = rowIdsByGroup.get("__none__") ?? [];
    if (noneIds.length > 0) {
      buckets.push({
        key: "__none__",
        label: "Unassigned",
        color: "gray",
        statusGroup: null,
        cellValue: [],
        isEmptyGroup: true,
        filterCondition: { fieldId: groupField.id, operator: "is_empty" },
        rowIds: noneIds,
      });
    }
  }

  if (groupOrder.length > 0) {
    const orderIdx = new Map(groupOrder.map((k, idx) => [k, idx]));
    buckets.sort((a, b) => {
      const ia = orderIdx.has(a.key) ? orderIdx.get(a.key) : Number.MAX_SAFE_INTEGER;
      const ib = orderIdx.has(b.key) ? orderIdx.get(b.key) : Number.MAX_SAFE_INTEGER;
      return ia - ib;
    });
  }

  if (hideEmpty) {
    buckets = buckets.filter((b) => b.rowIds.length > 0);
  }

  const slicedRowIds = [];
  const seenRowIds = new Set();
  for (const b of buckets) {
    const slice = b.rowIds.slice(0, limit);
    b.slice = slice;
    for (const rid of slice) {
      if (!seenRowIds.has(rid)) {
        seenRowIds.add(rid);
        slicedRowIds.push(rid);
      }
    }
  }

  const loadedRawRows = readRows(db, slicedRowIds);
  const shaped = rowsInQueryShape(tableId, fields, loadedRawRows);
  const rollupValues = computedRollupValues(db, tableId, fields, loadedRawRows);

  const rowByRowid = new Map();
  for (let i = 0; i < slicedRowIds.length; i += 1) {
    if (shaped.rows[i]) rowByRowid.set(slicedRowIds[i], shaped.rows[i]);
  }

  const groups = buckets.map((b) => {
    const hasMore = b.rowIds.length > limit;
    return {
      key: b.key,
      label: b.label,
      color: b.color,
      statusGroup: b.statusGroup,
      cellValue: b.cellValue,
      isEmptyGroup: b.isEmptyGroup,
      filter: combineGroupFilter(filter, b.filterCondition),
      totalCount: b.rowIds.length,
      rows: b.slice.map((rid) => rowByRowid.get(rid)).filter(Boolean),
      page: {
        limit,
        hasMore,
        nextCursor: hasMore ? `local:${limit}` : null,
      },
    };
  });

  return {
    tableId,
    viewId,
    syncedAt: new Date().toISOString(),
    groupByFieldId: groupField.id,
    groups,
    actors: [],
    people: people ?? [],
    values: [...shaped.values, ...rollupValues],
    query: { filter: filter ?? {}, orderBy },
    fields,
  };
}

// Indexes on `(user_id, table_id, expression, row_id)`, named after the expression; every kept
// table shares them, as field numbers are just keys into `cells_json`.
function ensureOrderIndex(db, expression) {
  const column = expression.replaceAll("r.", "");
  let hash = 0;
  for (const char of column) hash = (Math.imul(hash, 31) + char.charCodeAt(0)) | 0;
  const name = `kept_table_rows_user_order_${(hash >>> 0).toString(36)}`;
  db.exec(`CREATE INDEX IF NOT EXISTS ${name} ON kept_table_rows (user_id, table_id, ${column}, row_id)`, []);
}

/** UTC timestamp text `YYYY-MM-DDTHH:MM:SS.ffffff` of epoch ms or ISO date/datetime; a date is its midnight. */
export function normalizeTime(value) {
  if (value === null || value === undefined || value === "") return null;
  if (typeof value === "number") {
    if (!Number.isFinite(value)) return null;
    const date = new Date(value);
    if (Number.isNaN(date.getTime())) return null;
    const iso = date.toISOString();
    return `${iso.slice(0, 19)}.${iso.slice(20, 23)}000`;
  }
  const text = String(value);
  if (/^-?\d+$/.test(text)) {
    const date = new Date(Number(text));
    if (!Number.isNaN(date.getTime())) {
      const iso = date.toISOString();
      return `${iso.slice(0, 19)}.${iso.slice(20, 23)}000`;
    }
  }
  const date = /^\d{4}-\d{2}-\d{2}$/.test(text) ? new Date(`${text}T00:00:00Z`) : new Date(text);
  if (Number.isNaN(date.getTime())) return null;
  // Microseconds as written, as Postgres keeps them.
  const fraction = /\.(\d{1,6})/.exec(text)?.[1]?.padEnd(6, "0") ?? "000000";
  return `${date.toISOString().slice(0, 19)}.${fraction}`;
}

const collator = new Intl.Collator("en-US");

/**
 * Registers `n_lower`, `n_time` and the collation `en` on an sqlite-wasm database (`oo1.DB`).
 */
export function registerTableQueryFunctions(sqlite3, db) {
  db.createFunction({
    name: "n_lower",
    deterministic: true,
    xFunc: (_context, value) => (value === null || value === undefined ? null : String(value).toLowerCase()),
  });
  db.createFunction({ name: "n_time", deterministic: true, xFunc: (_context, value) => normalizeTime(value) });

  const decoder = new TextDecoder();
  const text = (pointer, length) => decoder.decode(sqlite3.wasm.heap8u().subarray(pointer, pointer + length));
  const rc = sqlite3.capi.sqlite3_create_collation_v2(
    db.pointer,
    "en",
    sqlite3.capi.SQLITE_UTF8,
    0,
    (_arg, lengthA, pointerA, lengthB, pointerB) => collator.compare(text(pointerA, lengthA), text(pointerB, lengthB)),
    0,
  );
  if (rc !== 0) throw new Error(`Registering the collation failed (${rc})`);
}

/**
 * Rows of `queryTable` in the shape of the server's row queries (`/api/tables/:id/query`):
 * `{ rows, values }`, the title and system fields as values too.
 */
export function rowsInQueryShape(tableId, fields, rows) {
  const values = [];
  const blocks = rows.map(([id, rank, title, createdAt, createdBy, updatedAt, updatedBy, uniqueNumber, cells]) => {
    const value = (field, type, item) =>
      values.push({ tableId, rowId: id, fieldId: field.id, type, value: item, updatedAt: updatedAt ?? createdAt, updatedBy });
    for (const field of fields) {
      switch (field.type) {
        case "title":
          value(field, "title", title ?? "");
          break;
        case "created_time":
          value(field, "created_time", createdAt);
          break;
        case "last_edited_time":
          value(field, "last_edited_time", updatedAt);
          break;
        case "created_by":
          value(field, "created_by", createdBy);
          break;
        case "unique_id":
          if (uniqueNumber !== null) value(field, "unique_id", { prefix: field.config?.prefix ?? "", number: String(uniqueNumber) });
          break;
        default: {
          const cell = cells[String(field.n)];
          if (cell === undefined || cell === null) break;
          if (field.type === "rollup") value(field, "rollup", { valueType: cell.t, value: cell.v ?? null });
          else value(field, field.type, cell);
        }
      }
    }
    return {
      id,
      tableId,
      type: "page",
      parentId: tableId,
      alive: true,
      text: title ?? "",
      textSpans: title ? [{ insert: title }] : [],
      children: [],
      properties: {},
      rank,
      createdBy,
      updatedAt,
      updatedBy,
    };
  });
  return { rows: blocks, values };
}

/**
 * Values of the rollups the server doesn't store (`Backend.Tables.Rollups`), computed for
 * `rows` (as `readRows` returns them) from the related table's copy, as the server would. A
 * rollup whose related table isn't kept here has no value: it's unavailable offline.
 */
export function computedRollupValues(db, tableId, fields, rows) {
  const values = [];
  if (rows.length === 0) return values;
  const byId = new Map(fields.map((field) => [field.id, field]));
  for (const field of fields) {
    if (field.type !== "rollup" || field.stored) continue;
    const relation = byId.get(field.config?.relationFieldId);
    const targetTableId = relation?.config?.targetTableId;
    if (!relation || typeof targetTableId !== "string") continue;
    const aggregation = field.config?.aggregation ?? "count";
    if (aggregation !== "count" && !field.config?.targetFieldId) continue;
    const kept = db.exec("SELECT fields_json FROM kept_tables WHERE user_id = ? AND table_id = ? AND complete = 1", [db.user, targetTableId])[0]?.values[0];
    if (!kept) continue;
    const targetField = JSON.parse(String(kept[0])).find((item) => item.id === field.config?.targetFieldId) ?? null;
    if (aggregation !== "count" && !targetField) continue;

    const linksByRow = new Map(rows.map((row) => [row[0], linkedIds(row[8][String(relation.n)])]));
    const targets = relatedValues(db, targetTableId, targetField, [...new Set([...linksByRow.values()].flat())]);
    for (const [rowId, ids] of linksByRow) {
      const result = aggregate(aggregation, ids, ids.map((id) => targets.get(id) ?? null), targetField);
      values.push({ tableId, rowId, fieldId: field.id, type: "rollup", value: result, updatedAt: new Date().toISOString(), updatedBy: null });
    }
  }
  return values;
}

function linkedIds(cell) {
  return Array.isArray(cell) ? cell.filter((id) => typeof id === "string") : [];
}

// `row id => value` of the target field in the related table's copy.
function relatedValues(db, tableId, field, ids) {
  const values = new Map();
  if (!field || ids.length === 0) return values;
  for (let start = 0; start < ids.length; start += 500) {
    const chunk = ids.slice(start, start + 500);
    const rows =
      db.exec(
        `SELECT r.row_id, r.title, r.created_at, r.created_by, r.updated_at, r.unique_number, r.cells_json
         FROM kept_table_rows r WHERE r.user_id = ? AND r.table_id = ? AND r.row_id IN (${chunk.map(() => "?").join(", ")})`,
        [db.user, tableId, ...chunk],
      )[0]?.values ?? [];
    for (const [id, title, createdAt, createdBy, updatedAt, uniqueNumber, cells] of rows) {
      values.set(String(id), (() => {
        switch (field.type) {
          case "title":
            return title ?? "";
          case "created_time":
            return createdAt;
          case "last_edited_time":
            return updatedAt;
          case "created_by":
            return createdBy;
          case "unique_id":
            return uniqueNumber === null ? null : { prefix: field.config?.prefix ?? "", number: String(uniqueNumber) };
          case "boolean":
            return JSON.parse(String(cells))[String(field.n)] === true;
          default:
            return JSON.parse(String(cells))[String(field.n)] ?? null;
        }
      })());
    }
  }
  return values;
}

const emptyValue = (value) => value === null || value === undefined || value === "" || (Array.isArray(value) && value.length === 0);
const flatten = (values) => values.filter((value) => !emptyValue(value)).flatMap((value) => (Array.isArray(value) ? value : [value]));
const numberText = (value) => (value === null ? null : String(Number(value.toPrecision(15))));

// The server's aggregations (`Backend.Tables.Rollups`), as `{ valueType, value }` in its wire format.
function aggregate(aggregation, ids, values, targetField) {
  const number = (value) => ({ valueType: "number", value: numberText(value) });
  switch (aggregation) {
    case "count":
      return number(ids.length);
    case "show_original":
    case "show_unique": {
      const items = flatten(values);
      const shown = aggregation === "show_unique" ? [...new Map(items.map((item) => [JSON.stringify(item), item])).values()] : items;
      const valueType = targetField.type;
      return { valueType, value: valueType === "created_time" || valueType === "last_edited_time" ? shown.map(String) : shown };
    }
    case "count_values":
      return number(flatten(values).length);
    case "count_unique":
      return number(new Set(flatten(values).map((item) => JSON.stringify(item))).size);
    case "count_empty":
    case "count_not_empty":
    case "percent_empty":
    case "percent_not_empty": {
      const filled = values.filter((value) => !emptyValue(value)).length;
      const count = aggregation.endsWith("not_empty") ? filled : ids.length - filled;
      return number(aggregation.startsWith("percent") ? (ids.length === 0 ? 0 : count / ids.length) : count);
    }
    case "sum":
    case "avg":
    case "median":
    case "min":
    case "max":
    case "range": {
      const numbers = values.filter((value) => value !== null && value !== undefined && value !== "").map(Number).sort((a, b) => a - b);
      if (numbers.length === 0) return number(null);
      const sum = numbers.reduce((total, value) => total + value, 0);
      const middle = Math.floor(numbers.length / 2);
      return number(
        {
          sum,
          avg: sum / numbers.length,
          median: numbers.length % 2 === 1 ? numbers[middle] : (numbers[middle - 1] + numbers[middle]) / 2,
          min: numbers[0],
          max: numbers[numbers.length - 1],
          range: numbers[numbers.length - 1] - numbers[0],
        }[aggregation],
      );
    }
    case "earliest":
    case "latest":
    case "date_range": {
      const toMs = (value) => {
        if (typeof value === "number" && Number.isFinite(value)) return value;
        if (typeof value === "string") {
          const parsed = /^\d{4}-\d{2}-\d{2}$/.test(value) ? Date.parse(`${value}T00:00:00Z`) : Date.parse(value);
          return Number.isNaN(parsed) ? null : parsed;
        }
        return null;
      };
      const msValues = values.map(toMs).filter((ms) => ms !== null).sort((a, b) => a - b);
      if (msValues.length === 0) return { valueType: "datetime", value: null };
      if (aggregation === "earliest") return { valueType: "datetime", value: msValues[0] };
      if (aggregation === "latest") return { valueType: "datetime", value: msValues[msValues.length - 1] };
      return { valueType: "datetime", value: { start: msValues[0], end: msValues[msValues.length - 1] } };
    }
    default:
      return { valueType: "number", value: null };
  }
}
