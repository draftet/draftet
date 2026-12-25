//! Erlang NIF bindings for block text, used by `Backend.TextCrdt.Native`.
//!
//! Every block with text owns one Loro document whose only root container is the text `"text"`.
//! States, updates and versions (encoded frontiers) cross the boundary as binaries. Each call
//! loads the state, applies one change, validates the result and exports a new snapshot; nothing
//! is kept between calls.
//!
//! The style table below must match `STYLES` in `packages/text-crdt-js`.

use loro::{
    ContainerID, ContainerType, ExpandType, ExportMode, Frontiers, LoroDoc, LoroError, LoroValue, StyleConfig,
    StyleConfigMap, TextDelta, ToJson, ID,
};
use rustler::{Atom, Binary, Env, OwnedBinary};
use serde_json::{json, Map, Value};

mod atoms {
    rustler::atoms! {
        missing_dependencies,
        invalid,
        too_large,
        unknown_container,
        unknown_style,
    }
}

#[derive(Debug, PartialEq)]
enum Error {
    MissingDependencies,
    Invalid,
    TooLarge,
    UnknownContainer,
    UnknownStyle,
}

impl Error {
    fn atom(self) -> Atom {
        match self {
            Error::MissingDependencies => atoms::missing_dependencies(),
            Error::Invalid => atoms::invalid(),
            Error::TooLarge => atoms::too_large(),
            Error::UnknownContainer => atoms::unknown_container(),
            Error::UnknownStyle => atoms::unknown_style(),
        }
    }
}

const TEXT: &str = "text";
const OBJECT_REPLACEMENT: char = '\u{FFFC}';
const COLORS: [&str; 9] = ["gray", "brown", "orange", "yellow", "green", "blue", "purple", "pink", "red"];

const STYLES: [(&str, ExpandType); 10] = [
    ("bold", ExpandType::After),
    ("italic", ExpandType::After),
    ("underline", ExpandType::After),
    ("strike", ExpandType::After),
    ("code", ExpandType::None),
    ("color", ExpandType::After),
    ("highlight", ExpandType::After),
    ("link", ExpandType::None),
    ("mention", ExpandType::None),
    ("comment", ExpandType::None),
];

/// `{max_update_bytes, max_text_utf16, max_state_bytes}`
type Limits = (usize, usize, usize);

/// Snapshot, plain text, spans as JSON, and the version the snapshot is at.
struct Rendered {
    state: Vec<u8>,
    text: String,
    spans: String,
    version: Vec<u8>,
}

type Encoded<'a> = (Binary<'a>, String, String, Binary<'a>);

/// Imports `update` into the block's state. The update may only touch the root text, and the
/// result must stay within `limits` and use known styles.
#[rustler::nif(schedule = "DirtyCpu")]
fn merge<'a>(env: Env<'a>, state: Option<Binary>, update: Binary, limits: Limits) -> Result<Encoded<'a>, Atom> {
    encode(env, merge_update(state.as_deref(), update.as_slice(), limits))
}

/// Replaces the text with `text` by diffing against the current content, so concurrent edits
/// elsewhere in the text still merge. A missing state starts a new document.
#[rustler::nif(schedule = "DirtyCpu")]
fn set_plain_text<'a>(env: Env<'a>, state: Option<Binary>, text: String, limits: Limits) -> Result<Encoded<'a>, Atom> {
    encode(env, replace_text(state.as_deref(), &text, limits))
}

/// The update that turns the text into `spans` (JSON, as rendered) with the smallest change: a
/// diff of the characters, then formatting only where it differs. Used to restore earlier text.
#[rustler::nif(schedule = "DirtyCpu")]
fn spans_update<'a>(env: Env<'a>, state: Option<Binary>, spans: String, limits: Limits) -> Result<Binary<'a>, Atom> {
    let update = update_to_spans(state.as_deref(), &spans, limits).map_err(Error::atom)?;
    binary(env, &update)
}

/// Drops the history before `version`, which must be a version of `state` that is still in its
/// history. Updates made on `version` or later still merge; older ones fail with missing dependencies.
#[rustler::nif(schedule = "DirtyCpu")]
fn trim<'a>(env: Env<'a>, state: Binary, version: Binary) -> Result<Binary<'a>, Atom> {
    let trimmed = trim_history(state.as_slice(), version.as_slice()).map_err(Error::atom)?;
    binary(env, &trimmed)
}

fn encode(env: Env, result: Result<Rendered, Error>) -> Result<Encoded, Atom> {
    let rendered = result.map_err(Error::atom)?;
    Ok((binary(env, &rendered.state)?, rendered.text, rendered.spans, binary(env, &rendered.version)?))
}

fn binary<'a>(env: Env<'a>, bytes: &[u8]) -> Result<Binary<'a>, Atom> {
    let mut binary = OwnedBinary::new(bytes.len()).ok_or_else(atoms::too_large)?;
    binary.as_mut_slice().copy_from_slice(bytes);
    Ok(binary.release(env))
}

fn new_doc() -> LoroDoc {
    let doc = LoroDoc::new();
    let mut styles = StyleConfigMap::new();
    for (key, expand) in STYLES {
        styles.insert(key.into(), StyleConfig { expand });
    }
    doc.config_text_style(styles);
    doc
}

fn load(state: Option<&[u8]>) -> Result<LoroDoc, Error> {
    let doc = new_doc();
    if let Some(state) = state {
        doc.import(state).map_err(|_| Error::Invalid)?;
    }
    Ok(doc)
}

fn merge_update(state: Option<&[u8]>, update: &[u8], limits: Limits) -> Result<Rendered, Error> {
    let (max_update, _, _) = limits;
    if update.len() > max_update {
        return Err(Error::TooLarge);
    }

    let doc = load(state)?;
    let status = doc.import(update).map_err(|error| match error {
        // The update builds on history this state trimmed away.
        LoroError::ImportUpdatesThatDependsOnOutdatedVersion => Error::MissingDependencies,
        _ => Error::Invalid,
    })?;
    if status.pending.is_some() {
        return Err(Error::MissingDependencies);
    }

    let text_id = ContainerID::new_root(TEXT, ContainerType::Text);
    for (peer, (start, end)) in status.success.iter() {
        let changed = doc.get_changed_containers_in(ID::new(*peer, *start), (*end - *start) as usize);
        if changed.iter().any(|id| *id != text_id) {
            return Err(Error::UnknownContainer);
        }
    }

    render(&doc, limits)
}

fn replace_text(state: Option<&[u8]>, text: &str, limits: Limits) -> Result<Rendered, Error> {
    let doc = load(state)?;
    doc.get_text(TEXT).update(text, Default::default()).map_err(|_| Error::TooLarge)?;
    doc.commit();
    render(&doc, limits)
}

fn update_to_spans(state: Option<&[u8]>, spans: &str, limits: Limits) -> Result<Vec<u8>, Error> {
    let spans: Vec<Value> = serde_json::from_str(spans).map_err(|_| Error::Invalid)?;
    let mut wanted = Vec::with_capacity(spans.len());
    for span in &spans {
        let insert = span.get("insert").and_then(Value::as_str).ok_or(Error::Invalid)?;
        let attributes = span.get("attributes").and_then(Value::as_object).cloned().unwrap_or_default();
        wanted.push((insert, attributes));
    }

    let doc = load(state)?;
    let before = doc.oplog_vv();
    let text = doc.get_text(TEXT);
    let plain: String = wanted.iter().map(|(insert, _)| *insert).collect();
    text.update(&plain, Default::default()).map_err(|_| Error::TooLarge)?;

    // The formatting each character has now, to only change what differs.
    let mut current: Vec<Map<String, Value>> = Vec::new();
    for delta in text.to_delta() {
        let TextDelta::Insert { insert, attributes } = delta else {
            return Err(Error::Invalid);
        };
        let attributes = span_attributes(attributes.unwrap_or_default().into_iter())?;
        current.extend(std::iter::repeat_n(attributes, insert.chars().count()));
    }

    let mut start = 0;
    for (insert, attributes) in &wanted {
        let end = start + insert.chars().count();
        for (key, _) in STYLES {
            let want = attributes.get(key).filter(|value| !value.is_null());
            if current[start..end].iter().all(|have| have.get(key) == want) {
                continue;
            }
            match want {
                Some(value) => text.mark(start..end, key, loro_value(value)).map_err(|_| Error::Invalid)?,
                None => text.unmark(start..end, key).map_err(|_| Error::Invalid)?,
            }
        }
        start = end;
    }
    doc.commit();

    // The same checks as any other text change.
    render(&doc, limits)?;
    doc.export(ExportMode::updates(&before)).map_err(|_| Error::Invalid)
}

fn loro_value(value: &Value) -> LoroValue {
    match value {
        Value::Null => LoroValue::Null,
        Value::Bool(value) => LoroValue::from(*value),
        Value::Number(number) => match number.as_i64() {
            Some(integer) => LoroValue::from(integer),
            None => LoroValue::from(number.as_f64().unwrap_or_default()),
        },
        Value::String(value) => LoroValue::from(value.as_str()),
        Value::Array(items) => LoroValue::from(items.iter().map(loro_value).collect::<Vec<_>>()),
        Value::Object(entries) => LoroValue::from(
            entries
                .iter()
                .map(|(key, value)| (key.clone(), loro_value(value)))
                .collect::<std::collections::HashMap<_, _>>(),
        ),
    }
}

fn trim_history(state: &[u8], version: &[u8]) -> Result<Vec<u8>, Error> {
    let doc = load(Some(state))?;
    let frontiers = Frontiers::decode(version).map_err(|_| Error::Invalid)?;
    if !frontiers.iter().all(|id| doc.oplog_vv().includes_id(id)) {
        return Err(Error::Invalid);
    }
    doc.export(ExportMode::shallow_snapshot(&frontiers)).map_err(|_| Error::Invalid)
}

fn render(doc: &LoroDoc, (_, max_text, max_state): Limits) -> Result<Rendered, Error> {
    let text = doc.get_text(TEXT);
    if text.len_utf16() > max_text {
        return Err(Error::TooLarge);
    }

    let mut plain = String::new();
    let mut spans = Vec::new();
    for delta in text.to_delta() {
        let TextDelta::Insert { insert, attributes } = delta else {
            return Err(Error::Invalid);
        };
        let attributes = span_attributes(attributes.unwrap_or_default().into_iter())?;
        let mention_label = attributes.get("mention").and_then(|mention| mention["label"].as_str());

        if let Some(label) = mention_label {
            if insert.chars().any(|c| c != OBJECT_REPLACEMENT) {
                return Err(Error::Invalid);
            }
            for _ in insert.chars() {
                plain.push_str(label);
            }
        } else {
            plain.extend(insert.chars().filter(|c| *c != OBJECT_REPLACEMENT));
        }

        // Removed marks leave `null` attributes that split spans; merge them once those are dropped.
        let attributes = (!attributes.is_empty()).then_some(Value::Object(attributes));
        match spans.last_mut() {
            Some(Value::Object(previous)) if previous.get("attributes") == attributes.as_ref() => {
                if let Some(Value::String(text)) = previous.get_mut("insert") {
                    text.push_str(&insert);
                }
            }
            _ => {
                let mut span = Map::new();
                span.insert("insert".into(), Value::String(insert));
                if let Some(attributes) = attributes {
                    span.insert("attributes".into(), attributes);
                }
                spans.push(Value::Object(span));
            }
        }
    }

    let state = doc.export(ExportMode::Snapshot).map_err(|_| Error::Invalid)?;
    if state.len() > max_state {
        return Err(Error::TooLarge);
    }

    let version = doc.oplog_frontiers().encode();
    Ok(Rendered { state, text: plain, spans: json!(spans).to_string(), version })
}

/// Checks every mark against the style table. Removed marks (`null`) are dropped.
fn span_attributes(attributes: impl Iterator<Item = (String, LoroValue)>) -> Result<Map<String, Value>, Error> {
    let mut checked = Map::new();
    for (key, value) in attributes {
        if value == LoroValue::Null {
            continue;
        }
        let value = value.to_json_value();
        if !valid_style(&key, &value)? {
            return Err(Error::Invalid);
        }
        checked.insert(key, value);
    }
    Ok(checked)
}

fn valid_style(key: &str, value: &Value) -> Result<bool, Error> {
    let string = |field: &str| value[field].as_str().is_some_and(|s| !s.is_empty() && s.len() <= 2048);
    Ok(match key {
        "bold" | "italic" | "underline" | "strike" | "code" => *value == Value::Bool(true),
        "color" | "highlight" => value.as_str().is_some_and(valid_color),
        "link" => string("href") && safe_href(value["href"].as_str().unwrap_or_default()),
        "mention" => {
            string("id") && string("label") && matches!(value["kind"].as_str(), Some("user" | "page" | "date" | "emoji"))
        }
        "comment" => string("id"),
        _ => return Err(Error::UnknownStyle),
    })
}

/// A built-in color's name, `#rrggbb` or a workspace's color as `ws:<uuid>`, in lowercase
/// (`Backend.Colors`). Whether the workspace has the color isn't checked.
fn valid_color(color: &str) -> bool {
    let hex = |c: u8| matches!(c, b'0'..=b'9' | b'a'..=b'f');
    if let Some(custom) = color.strip_prefix('#') {
        return custom.len() == 6 && custom.bytes().all(hex);
    }
    if let Some(id) = color.strip_prefix("ws:") {
        return id.len() == 36
            && id.bytes().enumerate().all(|(index, c)| match index {
                8 | 13 | 18 | 23 => c == b'-',
                _ => hex(c),
            });
    }
    COLORS.contains(&color)
}

/// Links may point to web pages, mail and app paths; `javascript:` and similar are rejected.
/// Must match `safeHref` in `apps/web/src/richText.mjs`.
fn safe_href(href: &str) -> bool {
    let href = href.trim().to_ascii_lowercase();
    href.starts_with("http://")
        || href.starts_with("https://")
        || href.starts_with("mailto:")
        || (href.starts_with('/') && !href.starts_with("//"))
}

rustler::init!("Elixir.Backend.TextCrdt.Native");

#[cfg(test)]
mod tests {
    use super::*;
    use loro::{LoroValue, VersionVector};

    const LIMITS: Limits = (256 * 1024, 100_000, 4 * 1024 * 1024);

    fn update_since(doc: &LoroDoc, from: &VersionVector) -> Vec<u8> {
        doc.export(ExportMode::updates(from)).unwrap()
    }

    #[test]
    fn concurrent_edits_converge() {
        let base = replace_text(None, "Hello", LIMITS).unwrap();
        let (a, b) = (load(Some(&base.state)).unwrap(), load(Some(&base.state)).unwrap());
        let version = a.oplog_vv();
        a.get_text(TEXT).insert(5, " world").unwrap();
        b.get_text(TEXT).insert(0, "Oh ").unwrap();

        let merged = merge_update(Some(&base.state), &update_since(&a, &version), LIMITS).unwrap();
        let merged = merge_update(Some(&merged.state), &update_since(&b, &version), LIMITS).unwrap();

        assert_eq!(merged.text, "Oh Hello world");
    }

    #[test]
    fn rejects_containers_other_than_the_text() {
        let doc = new_doc();
        doc.get_map("other").insert("key", "value").unwrap();
        doc.commit();

        let update = doc.export(ExportMode::Snapshot).unwrap();
        assert_eq!(merge_update(None, &update, LIMITS).err(), Some(Error::UnknownContainer));
    }

    #[test]
    fn rejects_unknown_styles_and_bad_values() {
        // A client with its own style table.
        let doc = LoroDoc::new();
        let mut styles = StyleConfigMap::new();
        styles.insert("font".into(), StyleConfig { expand: ExpandType::After });
        doc.config_text_style(styles);
        let text = doc.get_text(TEXT);
        text.insert(0, "Hello").unwrap();
        text.mark(0..5, "font", "serif").unwrap();
        let update = doc.export(ExportMode::Snapshot).unwrap();
        assert_eq!(merge_update(None, &update, LIMITS).err(), Some(Error::UnknownStyle));

        let doc = new_doc();
        let text = doc.get_text(TEXT);
        text.insert(0, "Hello").unwrap();
        text.mark(0..5, "color", "neon").unwrap();
        let update = doc.export(ExportMode::Snapshot).unwrap();
        assert_eq!(merge_update(None, &update, LIMITS).err(), Some(Error::Invalid));
    }

    #[test]
    fn accepts_named_custom_and_workspace_colors() {
        for color in ["blue", "#e11d48", "ws:0190f3c2-6b1e-7c44-9a53-2f1d0c5b7e88"] {
            assert!(valid_color(color), "{color}");
        }
        for color in [
            "neon",
            "",
            "#e11d4",
            "#E11D48",
            "#e11d48;",
            "ws:",
            "ws:brand",
            "ws:0190f3c2-6b1e-7c44-9a53-2f1d0c5b7e8\"",
            "ws:0190f3c26b1e7c449a532f1d0c5b7e880000",
        ] {
            assert!(!valid_color(color), "{color}");
        }
    }

    #[test]
    fn rejects_unsafe_links() {
        let doc = new_doc();
        let text = doc.get_text(TEXT);
        text.insert(0, "click").unwrap();
        let link = LoroValue::from(std::collections::HashMap::from([(
            "href".to_string(),
            LoroValue::from("javascript:alert(1)"),
        )]));
        text.mark(0..5, "link", link).unwrap();

        let update = doc.export(ExportMode::Snapshot).unwrap();
        assert_eq!(merge_update(None, &update, LIMITS).err(), Some(Error::Invalid));
    }

    #[test]
    fn reports_missing_dependencies() {
        let doc = new_doc();
        doc.get_text(TEXT).insert(0, "Hello").unwrap();
        doc.commit();
        let version = doc.oplog_vv();
        doc.get_text(TEXT).insert(5, "!").unwrap();

        let update = update_since(&doc, &version);
        assert_eq!(merge_update(None, &update, LIMITS).err(), Some(Error::MissingDependencies));
    }

    #[test]
    fn renders_formatting_and_mentions() {
        let doc = new_doc();
        let text = doc.get_text(TEXT);
        text.insert(0, "Hi \u{FFFC}!").unwrap();
        text.mark(0..2, "bold", true).unwrap();
        let mention = LoroValue::from(std::collections::HashMap::from([
            ("kind".to_string(), LoroValue::from("user")),
            ("id".to_string(), LoroValue::from("u1")),
            ("label".to_string(), LoroValue::from("@Ada")),
        ]));
        text.mark(3..4, "mention", mention).unwrap();
        text.mark(0..1, "italic", true).unwrap();
        text.unmark(0..1, "italic").unwrap();

        let rendered = merge_update(None, &doc.export(ExportMode::Snapshot).unwrap(), LIMITS).unwrap();

        assert_eq!(rendered.text, "Hi @Ada!");
        let spans: Value = serde_json::from_str(&rendered.spans).unwrap();
        assert_eq!(spans[0], json!({"insert": "Hi", "attributes": {"bold": true}}));
        assert_eq!(spans[1], json!({"insert": " "}));
        assert_eq!(spans[2]["attributes"]["mention"]["label"], "@Ada");
        assert_eq!(spans[3], json!({"insert": "!"}));
    }

    #[test]
    fn trimming_keeps_merging_newer_updates_only() {
        let first = replace_text(None, "Hello", LIMITS).unwrap();
        let second = replace_text(Some(&first.state), "Hello world", LIMITS).unwrap();

        // A client that only saw "Hello", and one that saw "Hello world".
        let (old, current) = (load(Some(&first.state)).unwrap(), load(Some(&second.state)).unwrap());
        let (old_version, current_version) = (old.oplog_vv(), current.oplog_vv());
        old.get_text(TEXT).insert(0, "Oh ").unwrap();
        current.get_text(TEXT).insert(11, "!").unwrap();

        let trimmed = trim_history(&second.state, &second.version).unwrap();
        assert!(load(Some(&trimmed)).unwrap().is_shallow());
        assert_eq!(merge_update(Some(&trimmed), &update_since(&old, &old_version), LIMITS).err(), Some(Error::MissingDependencies));
        assert_eq!(merge_update(Some(&trimmed), &update_since(&current, &current_version), LIMITS).unwrap().text, "Hello world!");

        // Trimming at a version the state no longer has is refused.
        let unknown = replace_text(None, "Other", LIMITS).unwrap();
        assert_eq!(trim_history(&second.state, &unknown.version).err(), Some(Error::Invalid));
    }

    #[test]
    fn mentions_name_a_user_page_date_or_custom_emoji() {
        for kind in ["user", "page", "date", "emoji"] {
            let mention = json!({"kind": kind, "id": "x1", "label": ":x:"});
            assert!(valid_style("mention", &mention).unwrap(), "{kind}");
        }
        assert!(!valid_style("mention", &json!({"kind": "group", "id": "x1", "label": "x"})).unwrap());
    }

    #[test]
    fn spans_update_restores_text_and_formatting_by_diff() {
        let old = replace_text(None, "Meeting on Monday at 10", LIMITS).unwrap();
        let now = replace_text(Some(&old.state), "Meeting on Friday at 10", LIMITS).unwrap();
        let wanted = json!([
            {"insert": "Meeting on "},
            {"insert": "Monday", "attributes": {"bold": true}},
            {"insert": " at 10 "},
            {"insert": "\u{FFFC}", "attributes": {"mention": {"kind": "user", "id": "u1", "label": "@Ada"}}}
        ]);

        let update = update_to_spans(Some(&now.state), &wanted.to_string(), LIMITS).unwrap();
        let restored = merge_update(Some(&now.state), &update, LIMITS).unwrap();

        assert_eq!(restored.text, "Meeting on Monday at 10 @Ada");
        let spans: Value = serde_json::from_str(&restored.spans).unwrap();
        assert_eq!(spans[1], json!({"insert": "Monday", "attributes": {"bold": true}}));

        // Unchanged characters keep their identity: an edit made elsewhere meanwhile still merges.
        let concurrent = load(Some(&now.state)).unwrap();
        let version = concurrent.oplog_vv();
        concurrent.get_text(TEXT).insert(0, "Team ").unwrap();
        let merged = merge_update(Some(&restored.state), &update_since(&concurrent, &version), LIMITS).unwrap();
        assert_eq!(merged.text, "Team Meeting on Monday at 10 @Ada");
    }

    #[test]
    fn enforces_limits() {
        let long = "x".repeat(11);
        assert_eq!(replace_text(None, &long, (1024, 10, 4096)).err(), Some(Error::TooLarge));

        let update = replace_text(None, "Hello", LIMITS).unwrap().state;
        assert_eq!(merge_update(None, &update, (8, 100, 4096)).err(), Some(Error::TooLarge));
    }
}
