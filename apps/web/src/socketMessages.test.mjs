import test from "node:test";
import assert from "node:assert/strict";
import { gzipSync } from "node:zlib";
import { gzipOptions, orderedDecoder } from "./client/socketMessages.ts";

const text = (event, payload = {}) => JSON.stringify([null, "1", "page:1", event, payload]);
const gzipped = (event, payload) => new Uint8Array(gzipSync(text(event, payload))).buffer;

test("a text message is decoded at once", () => {
  const got = [];
  orderedDecoder()(text("a", { b: 1 }), (message) => got.push(message));
  assert.deepEqual(got, [{ join_ref: null, ref: "1", topic: "page:1", event: "a", payload: { b: 1 } }]);
});

test("messages keep their order while gzipped ones are unpacked", async () => {
  const decode = orderedDecoder();
  const got = [];
  const large = { text: "é".repeat(500_000) };
  await new Promise((resolve) => {
    const add = ({ event, payload }) => {
      got.push(event);
      if (event === "large") assert.deepEqual(payload, large);
      // One that comes just as the first is handled still waits for those before it.
      if (event === "large") decode(text("last"), add);
      if (event === "last") resolve();
    };
    decode(gzipped("large", large), add);
    decode(text("text"), add);
    decode(gzipped("small", {}), add);
  });
  assert.deepEqual(got, ["large", "text", "small", "last"]);

  await new Promise((resolve) => setImmediate(resolve));
  decode(text("later"), ({ event }) => got.push(event));
  assert.equal(got.at(-1), "later");
});

test("a browser that can't unpack asks for text", (t) => {
  assert.equal(gzipOptions().vsn, "2.0.1");
  const { DecompressionStream } = globalThis;
  t.after(() => (globalThis.DecompressionStream = DecompressionStream));
  delete globalThis.DecompressionStream;
  assert.deepEqual(gzipOptions(), {});
});
