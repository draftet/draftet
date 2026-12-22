function fieldDef(type, extra = {}) {
  return {
    __kind: "field",
    type,
    ...(extra.options !== undefined ? { options: extra.options } : {}),
    ...(extra.config !== undefined ? { config: extra.config } : {}),
  };
}

export const f = {
  text: (config) => fieldDef("text", { config }),
  number: (config) => fieldDef("number", { config }),
  boolean: (config) => fieldDef("boolean", { config }),
  datetime: (config) => fieldDef("datetime", { config }),
  select: (options, config) => fieldDef("select", { options, config }),
  multiSelect: (options, config) => fieldDef("multi_select", { options, config }),
  status: (options, config) => fieldDef("status", { options, config }),
  person: (config) => fieldDef("person", { config }),
  file: (config) => fieldDef("file", { config }),
  relation: (targetOrConfig, extraConfig) => {
    if (typeof targetOrConfig === "string") {
      const alias = targetOrConfig.trim();
      if (!alias) throw new Error("f.relation(tableAlias) requires a non-empty table alias");
      return fieldDef("relation", {
        config: { ...(extraConfig && typeof extraConfig === "object" ? extraConfig : {}), targetTableAlias: alias },
      });
    }
    return fieldDef("relation", { config: targetOrConfig });
  },
  rollup: (config) => fieldDef("rollup", { config }),
  uniqueId: (config) => fieldDef("unique_id", { config }),
  createdTime: (config) => fieldDef("created_time", { config }),
  createdBy: (config) => fieldDef("created_by", { config }),
  lastEditedTime: (config) => fieldDef("last_edited_time", { config }),
};

export function defineTable(fields = {}, options = {}) {
  if (!fields || typeof fields !== "object" || Array.isArray(fields)) {
    throw new Error("defineTable(fields, options?) requires a fields object");
  }
  const normalizedFields = [];
  for (const [name, def] of Object.entries(fields)) {
    if (!def || def.__kind !== "field" || typeof def.type !== "string") {
      throw new Error(`Invalid field definition for "${name}" — use f.text(), f.number(), f.select([...]), etc.`);
    }
    normalizedFields.push({
      name,
      type: def.type,
      ...(def.options !== undefined ? { options: def.options } : {}),
      ...(def.config !== undefined ? { config: def.config } : {}),
    });
  }

  const indexes = {};
  const builder = {
    __kind: "owned_table",
    name: typeof options.name === "string" && options.name.trim() ? options.name.trim() : undefined,
    pagesEnabled: typeof options.pagesEnabled === "boolean" ? options.pagesEnabled : undefined,
    fields: normalizedFields,
    indexes,
    index(indexName, indexFields, indexOptions = {}) {
      if (typeof indexName !== "string" || !indexName.trim()) {
        throw new Error("index(name, fields, options?) requires a non-empty index name");
      }
      if (!Array.isArray(indexFields) || indexFields.length === 0) {
        throw new Error(`Index "${indexName}" requires a non-empty array of field names`);
      }
      indexes[indexName.trim()] = indexOptions?.staged === true
        ? { fields: indexFields, staged: true }
        : indexFields;
      return builder;
    },
  };
  return builder;
}

export function externalTable(tableId) {
  if (typeof tableId !== "string" || !tableId.trim()) {
    throw new Error("externalTable(tableId) requires a non-empty table ID string");
  }
  return {
    __kind: "external_table",
    tableId: tableId.trim(),
  };
}

export function defineSchema(tables) {
  if (!tables || typeof tables !== "object" || Array.isArray(tables)) {
    throw new Error("defineSchema(tables) requires an object mapping table aliases to defineTable(...) or externalTable(...)");
  }

  const list = [];
  for (const [alias, def] of Object.entries(tables)) {
    if (!alias || !alias.trim()) {
      throw new Error("Each table in defineSchema(...) must have a non-empty alias key");
    }
    if (!def || typeof def !== "object") {
      throw new Error(`Invalid table definition for "${alias}"`);
    }
    if (def.__kind === "owned_table") {
      list.push({
        alias,
        owned: true,
        ...(def.name !== undefined ? { name: def.name } : {}),
        ...(def.pagesEnabled !== undefined ? { pagesEnabled: def.pagesEnabled } : {}),
        fields: def.fields,
        ...(Object.keys(def.indexes).length > 0 ? { indexes: def.indexes } : {}),
      });
    } else if (def.__kind === "external_table") {
      list.push({
        alias,
        tableId: def.tableId,
      });
    } else {
      throw new Error(`Table "${alias}" must be created with defineTable(...) or externalTable(...)`);
    }
  }

  const aliases = new Set(list.map((t) => t.alias));
  for (const table of list) {
    if (!table.owned || !Array.isArray(table.fields)) continue;
    for (const field of table.fields) {
      const targetAlias = field?.config?.targetTableAlias;
      if (field?.type === "relation" && typeof targetAlias === "string" && !aliases.has(targetAlias)) {
        throw new Error(
          `Relation field "${field.name}" on table "${table.alias}" references unknown table alias "${targetAlias}"`,
        );
      }
    }
  }

  return {
    __kind: "n_schema",
    tables: list,
  };
}
