import { formatDateCellDisplay } from "./datePicker.mjs";

/**
 * A cell's value as text, to show or copy it outside its table. `names`: of its options, people
 * and rows by id, as far as they're known.
 */
export function cellText(type, value, names = {}, config = {}) {
  if (value === null || value === undefined || value === "" || (Array.isArray(value) && value.length === 0)) return "";
  if (type === "boolean") return value ? "Checked" : "Unchecked";
  if (type === "datetime") {
    const { dateFormat, includeTime = true } = config;
    const format = (ms) => formatDateCellDisplay(ms, { dateFormat, includeTime });
    if (typeof value === "number") return format(value);
    if (typeof value === "object" && typeof value.start === "number") {
      return typeof value.end === "number" ? `${format(value.start)} – ${format(value.end)}` : format(value.start);
    }
  }
  if (Array.isArray(value)) {
    const known = value.map((id) => names[id]);
    if (known.every((name) => name !== undefined)) return known.join(", ");
    if (type === "multi_select") return value.map((id) => names[id] ?? "a deleted option").join(", ");
    const what = type === "person" ? ["person", "people"] : type === "file" ? ["file", "files"] : ["entry", "entries"];
    return `${value.length} ${value.length === 1 ? what[0] : what[1]}`;
  }
  if (type === "select" || type === "status") return names[value] ?? "A deleted option";
  return typeof value === "object" ? JSON.stringify(value) : String(value);
}
