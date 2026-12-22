import assert from "node:assert/strict";
import test from "node:test";
import { createInlineTableRow } from "./inlineRowCreation.mjs";

test("persists text typed while inline row creation is pending before focusing the result", async () => {
  let draft = "a";
  let releaseCreation;
  const events = [];
  const creation = new Promise((resolve) => { releaseCreation = resolve; });

  const result = createInlineTableRow({
    createRow: async () => {
      events.push("create");
      await creation;
      return "row-1";
    },
    getDraft: () => draft,
    setTitle: async (rowId, title) => events.push(`title:${rowId}:${title}`),
    reload: async () => events.push("reload"),
  });

  draft = "abc";
  releaseCreation();

  assert.equal(await result, "row-1");
  assert.deepEqual(events, ["create", "title:row-1:abc", "reload"]);
});

test("does not save or reload when inline row creation fails", async () => {
  const events = [];

  await assert.rejects(createInlineTableRow({
    createRow: async () => { throw new Error("transaction failed"); },
    getDraft: () => "unsaved draft",
    setTitle: async () => events.push("title"),
    reload: async () => events.push("reload"),
  }), /transaction failed/);

  assert.deepEqual(events, []);
});

test("can retry a failed title write without creating another row", async () => {
  let createdRowId = null;
  let createCount = 0;
  let titleWriteFails = true;
  const options = {
    createRow: async () => {
      if (createdRowId) return createdRowId;
      createCount += 1;
      createdRowId = "row-1";
      return createdRowId;
    },
    getDraft: () => "Product",
    setTitle: async () => {
      if (titleWriteFails) throw new Error("title transaction failed");
    },
    reload: async () => {},
  };

  await assert.rejects(createInlineTableRow(options), /title transaction failed/);
  titleWriteFails = false;

  assert.equal(await createInlineTableRow(options), "row-1");
  assert.equal(createCount, 1);
});
