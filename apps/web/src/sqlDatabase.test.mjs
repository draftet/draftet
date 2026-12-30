import assert from "node:assert/strict";
import test from "node:test";
import sqlite3InitModule from "@sqlite.org/sqlite-wasm";
import { createLocalStore } from "./localStore.ts";
import { sqlDatabase } from "./sqlDatabase.ts";

const sqlite3 = await sqlite3InitModule();
const open = () => sqlDatabase(new sqlite3.oo1.DB(":memory:", "c"));

test("a statement used again takes the new parameters only", () => {
  const db = open();
  db.run("CREATE TABLE t (id INTEGER PRIMARY KEY, a TEXT, b BLOB); CREATE TABLE u (id INTEGER)");
  const insert = "INSERT INTO t (id, a, b) VALUES (?, ?, ?)";
  db.run(insert, [1, "one", new Uint8Array([1, 2])]);
  db.run(insert, [2, null, null]);
  const select = "SELECT id, a, b FROM t WHERE id >= ? ORDER BY id";
  assert.deepEqual(db.exec(select, [1]), [{ columns: ["id", "a", "b"], values: [[1, "one", new Uint8Array([1, 2])], [2, null, null]] }]);
  assert.deepEqual(db.exec(select, [2])[0].values, [[2, null, null]]);
  assert.deepEqual(db.exec(select, [3]), [{ columns: ["id", "a", "b"], values: [] }]);
  assert.deepEqual(db.exec("SELECT count(*) FROM u")[0].values, [[0]]);
});

test("a statement works again after it failed, and doesn't keep a transaction open", () => {
  const db = open();
  db.run("CREATE TABLE t (id INTEGER PRIMARY KEY)");
  const insert = "INSERT INTO t (id) VALUES (?)";
  db.run("BEGIN");
  db.run(insert, [1]);
  assert.throws(() => db.run(insert, [1]), /UNIQUE/);
  db.run("ROLLBACK");
  db.run(insert, [1]);
  assert.deepEqual(db.exec("SELECT id FROM t WHERE id = ?", [1])[0].values, [[1]]);
  db.run("DROP TABLE t");
});

test("more statements than are kept", () => {
  const db = open();
  for (let round = 0; round < 2; round += 1) {
    for (let n = 1; n <= 150; n += 1) {
      const marks = Array.from({ length: n }, () => "?").join(", ");
      assert.deepEqual(db.exec(`SELECT max(${marks}, 0)`, Array.from({ length: n }, (_, i) => i))[0].values, [[n - 1]]);
    }
  }
});

test("a page saved again keeps the text states the server leaves out", async () => {
  const store = createLocalStore(open()).forUser("user");
  const block = (id, type, children, extra) => ({
    id, type, children, workspaceId: "w", spaceId: "s", permissionMode: "inherit", alive: true, parentId: id === "page" ? null : "page",
    properties: {}, text: id, textSpans: [], updatedBy: null, updatedAt: null, ...extra,
  });
  const save = (version, blocks) =>
    store.savePageSync({
      pageId: "page", version, syncedAt: "now", removed: [], access: {}, blocks,
      workspace: { id: "w", name: "W", slug: "w" }, actor: { id: "user", name: "U", email: "u@example.com" },
    });
  // Bytes over 127 and a zero, which decoding must keep.
  const state = Uint8Array.from([0, 127, 128, 255]);
  await save(1, [block("page", "page", ["a"]), block("a", "text", [], { textState: Buffer.from(state).toString("base64") })]);
  assert.deepEqual(await store.textState("a"), state);

  await save(2, [block("a", "quote", [], { text: "changed" })]);
  assert.deepEqual(await store.textState("a"), state);
  const [saved] = (await store.loadPage("page")).blocks;
  assert.equal(saved.type, "quote");
  assert.equal(saved.text, "changed");
});
