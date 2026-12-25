import test from "node:test";
import assert from "node:assert/strict";
import { Stuck } from "./client/stuck.ts";

test("gives up on what failed several times over a while, not on a short outage", () => {
  const stuck = new Stuck();
  for (const now of [0, 2_000, 4_000, 6_000]) assert.equal(stuck.failed("a", now), false);
  assert.equal(stuck.failed("b", 130_000), false);
  assert.equal(stuck.failed("a", 130_000), true);
  assert.equal(stuck.failed("a", 130_001), false);
});
