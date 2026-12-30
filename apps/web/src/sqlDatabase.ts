import type { Database, PreparedStatement } from "@sqlite.org/sqlite-wasm";
import type { SqlDatabase, SqlValue } from "./localStore";

/** Queries naming a list of ids differ by its length; the ones used longest ago make room. */
const KEPT_STATEMENTS = 100;

/**
 * The database as the local store uses it. Statements with parameters stay prepared: saving a
 * page runs the same one for each block, and parsing it takes longer than running it.
 */
export function sqlDatabase(db: Database): SqlDatabase {
  const statements = new Map<string, PreparedStatement>();

  function prepared(sql: string): PreparedStatement {
    let statement = statements.get(sql);
    if (statement) statements.delete(sql);
    else statement = db.prepare(sql);
    statements.set(sql, statement);
    if (statements.size > KEPT_STATEMENTS) {
      const [oldest, unused] = statements.entries().next().value!;
      statements.delete(oldest);
      unused.finalize();
    }
    return statement;
  }

  return {
    run(sql, params) {
      // Without parameters it may be several statements, of which only the first would be prepared.
      if (!params?.length) {
        db.exec(sql);
        return;
      }
      const statement = prepared(sql);
      try {
        statement.bind(params as never);
        while (statement.step());
      } finally {
        statement.reset(true);
      }
    },
    exec(sql, params) {
      const values: SqlValue[][] = [];
      if (!params?.length) {
        const columns: string[] = [];
        db.exec({ sql, rowMode: "array", resultRows: values as never, columnNames: columns });
        return columns.length > 0 ? [{ columns, values }] : [];
      }
      const statement = prepared(sql);
      try {
        statement.bind(params as never);
        while (statement.step()) values.push(statement.get([]) as SqlValue[]);
        return statement.columnCount > 0 ? [{ columns: statement.getColumnNames([]), values }] : [];
      } finally {
        statement.reset(true);
      }
    },
  };
}
