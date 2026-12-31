// What a function module sees besides the language: `query`, `mutation` and `v` to define its
// functions, `ctx.db` to read and write rows, `ctx.auth` who calls, and a clock and random
// numbers fixed per call, so a query gives the same result for the same rows.
//
// The runner drives a call (`main.rs`): `__fixClock` fixes its clock before the module runs,
// `__start` starts it, then `__poll` hands over the reads and writes it waits on, all those
// issued before it waits, as one batch; `__resolve` answers them. A call ends when `__poll`
// says it's done: once it returned and nothing it issued is left, so a write it didn't await
// is still made.
(() => {
  "use strict";

  const definitions = new WeakSet();
  const isFunctionDef = (value) => Boolean(value && typeof value === "object" && definitions.has(value));
  const isModulesBundle = (exports) => {
    const keys = Object.keys(exports);
    return (
      keys.length === 1 &&
      keys[0] === "__modules" &&
      exports.__modules !== null &&
      typeof exports.__modules === "object" &&
      !Array.isArray(exports.__modules) &&
      !isFunctionDef(exports.__modules)
    );
  };
  const resolveFunction = (exports, name) => {
    if (isModulesBundle(exports)) {
      const colon = name.lastIndexOf(":");
      if (colon <= 0 || colon === name.length - 1) return undefined;
      const modPath = name.slice(0, colon);
      const fnName = name.slice(colon + 1);
      const modules = exports.__modules;
      if (!Object.hasOwn(modules, modPath)) return undefined;
      const mod = modules[modPath];
      if (!mod || typeof mod !== "object" || !Object.hasOwn(mod, fnName)) return undefined;
      const fn = mod[fnName];
      return isFunctionDef(fn) ? fn : undefined;
    }
    const fn = Object.hasOwn(exports, name) ? exports[name] : undefined;
    return isFunctionDef(fn) ? fn : undefined;
  };

  const definition = (kind, visibility) => (spec) => {
    const handler = typeof spec === "function" ? spec : spec?.handler;
    if (typeof handler !== "function") throw new TypeError(`A ${kind} is a function, or { args, handler }`);
    const def = Object.freeze({
      __kind: kind,
      __visibility: visibility,
      args: typeof spec === "function" ? undefined : spec.args,
      handler,
    });
    definitions.add(def);
    return def;
  };

  const requireVisibility = (kind) => () => {
    const helpers =
      kind === "query"
        ? "publicQuery, appQuery, or internalQuery"
        : kind === "mutation"
          ? "publicMutation, appMutation, or internalMutation"
          : "publicAction, appAction, or internalAction";
    throw new Error(`Function visibility is required: use ${helpers} instead of ${kind}`);
  };

  // Validators, as Convex's `v`: they check a call's arguments.
  const validator = (name, check) => Object.freeze({ __validator: name, check });
  const fail = (path, expected, value) => {
    throw new TypeError(`${path || "args"} should be ${expected}, not ${JSON.stringify(value)}`);
  };
  const v = Object.freeze({
    string: () => validator("string", (value, path) => typeof value === "string" || fail(path, "a string", value)),
    number: () => validator("number", (value, path) => (typeof value === "number" && Number.isFinite(value)) || fail(path, "a number", value)),
    boolean: () => validator("boolean", (value, path) => typeof value === "boolean" || fail(path, "true or false", value)),
    null: () => validator("null", (value, path) => value === null || fail(path, "null", value)),
    any: () => validator("any", () => true),
    id: () => validator("id", (value, path) => typeof value === "string" || fail(path, "a row id", value)),
    literal: (literal) => validator("literal", (value, path) => value === literal || fail(path, JSON.stringify(literal), value)),
    optional: (inner) => Object.freeze({ ...inner, optional: true }),
    array: (inner) =>
      validator("array", (value, path) => {
        if (!Array.isArray(value)) fail(path, "a list", value);
        value.forEach((item, at) => checkValue(inner, item, `${path}[${at}]`));
        return true;
      }),
    object: (fields) => validator("object", (value, path) => checkObject(fields, value, path)),
    union: (...members) =>
      validator("union", (value, path) => {
        for (const member of members) {
          try {
            checkValue(member, value, path);
            return true;
          } catch {}
        }
        fail(path, "one of its kinds", value);
      }),
  });
  const checkValue = (validator, value, path) => {
    if (value === undefined && validator.optional) return;
    validator.check(value, path);
  };
  const checkObject = (fields, value, path = "") => {
    if (typeof value !== "object" || value === null || Array.isArray(value)) fail(path, "an object", value);
    for (const key of Object.keys(value)) if (!(key in fields)) throw new TypeError(`${path ? path + "." : ""}${key} isn't an argument`);
    for (const [key, inner] of Object.entries(fields)) checkValue(inner, value[key], path ? `${path}.${key}` : key);
    return true;
  };

  // Reads and writes wait here until `__poll` takes them; `inflight` until `__resolve` answers.
  let queued = [];
  let inflight = [];
  let outcome = null;
  let kind = null;
  // What a result depends on besides what it read: who calls, the clock, random numbers. A
  // result that depends on none is the same for everyone (`Backend.LiveQueries.Server`).
  const used = { auth: false, clock: false, random: false };

  const call = (request) =>
    new Promise((resolve, reject) => {
      if (outcome) return reject(new Error("The function already returned"));
      queued.push({ request, resolve, reject });
    });

  // `withIndex(name, q => q.eq(field, value).gt(field, value))`: equalities on the index's first
  // fields, then at most a lower and an upper bound on the next.
  class RangeBuilder {
    constructor() {
      this.range = { eq: [], lower: null, upper: null };
    }
    eq(field, value) {
      if (this.range.lower || this.range.upper) throw new Error("eq comes before gt, gte, lt and lte");
      this.range.eq.push([field, value]);
      return this;
    }
    gt(field, value) {
      return this.bound("lower", field, "gt", value);
    }
    gte(field, value) {
      return this.bound("lower", field, "gte", value);
    }
    lt(field, value) {
      return this.bound("upper", field, "lt", value);
    }
    lte(field, value) {
      return this.bound("upper", field, "lte", value);
    }
    bound(side, field, op, value) {
      if (this.range[side]) throw new Error(`Only one ${side} bound`);
      this.range[side] = { field, op, value };
      return this;
    }
  }

  class Query {
    constructor(table, spec = { index: null, eq: [], lower: null, upper: null, order: "asc" }) {
      this.table = table;
      this.spec = spec;
    }
    withIndex(index, build = (q) => q) {
      if (this.spec.index) throw new Error("A query uses one index");
      const builder = new RangeBuilder();
      build(builder);
      return new Query(this.table, { ...this.spec, index, ...builder.range });
    }
    order(order) {
      if (order !== "asc" && order !== "desc") throw new Error('order is "asc" or "desc"');
      return new Query(this.table, { ...this.spec, order });
    }
    read(limit, cursor = null) {
      return call({ op: "query", table: this.table, ...this.spec, limit, cursor });
    }
    async take(count) {
      if (!Number.isInteger(count) || count < 0) throw new Error("take takes a whole number");
      const rows = [];
      let cursor = null;
      while (rows.length < count) {
        const page = await this.read(Math.min(count - rows.length, 200), cursor);
        rows.push(...page.page);
        if (page.isDone) break;
        cursor = page.continueCursor;
      }
      return rows;
    }
    async first() {
      return (await this.take(1))[0] ?? null;
    }
    async unique() {
      const rows = await this.take(2);
      if (rows.length > 1) throw new Error("More than one row matches");
      return rows[0] ?? null;
    }
    async collect() {
      const rows = [];
      let cursor = null;
      for (;;) {
        const page = await this.read(200, cursor);
        rows.push(...page.page);
        if (page.isDone) return rows;
        cursor = page.continueCursor;
      }
    }
    paginate({ numItems, cursor = null } = {}) {
      if (!Number.isInteger(numItems) || numItems < 1) throw new Error("paginate takes numItems");
      return this.read(numItems, cursor);
    }
    [Symbol.asyncIterator]() {
      throw new Error("Use collect, take or paginate");
    }
  }

  const MAX_CALL_DEPTH = 16;

  const makeDb = (isMutation) =>
    Object.freeze({
      get: (id) => call({ op: "get", id }),
      query: (table) => new Query(table),
      insert: (table, doc) => {
        if (!isMutation) throw new Error("Only a mutation writes");
        return call({ op: "insert", table, doc });
      },
      patch: (id, doc) => {
        if (!isMutation) throw new Error("Only a mutation writes");
        return call({ op: "patch", id, doc });
      },
      delete: (id) => {
        if (!isMutation) throw new Error("Only a mutation writes");
        return call({ op: "delete", id });
      },
    });

  const queryDb = makeDb(false);
  const mutationDb = makeDb(true);

  // Fixed per call: what a query reads decides what it returns.
  const fixClock = (now, seed) => {
    const RealDate = Date;
    function FixedDate(...args) {
      if (!new.target) {
        used.clock = true;
        return new RealDate(now).toString();
      }
      if (args.length === 0) used.clock = true;
      return args.length === 0 ? new RealDate(now) : new RealDate(...args);
    }
    FixedDate.prototype = RealDate.prototype;
    FixedDate.now = () => ((used.clock = true), now);
    FixedDate.parse = RealDate.parse;
    FixedDate.UTC = RealDate.UTC;
    globalThis.Date = FixedDate;
    let state = seed >>> 0 || 1;
    Math.random = () => {
      used.random = true;
      state = (state + 0x6d2b79f5) >>> 0;
      let t = state;
      t = Math.imul(t ^ (t >>> 15), t | 1);
      t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
      return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
    };
  };

  const errorText = (error) => (error instanceof Error ? error.message : String(error));

  // Minimal Web-compatible primitives for bare V8 isolates (base64, UTF-8, Headers, Response,
  // URL, URLSearchParams, and action-only fetch routed through the Elixir host).
  const bytesToBase64 = (bytes) => bytes.toBase64();

  const base64ToBytes = (str) => {
    try {
      return Uint8Array.fromBase64(String(str));
    } catch {
      throw new Error("Invalid base64 string");
    }
  };

  const utf8Encode = (str) => {
    const s = String(str).toWellFormed();
    let length = 0;
    for (let i = 0; i < s.length; i++) {
      const unit = s.charCodeAt(i);
      // A character of two units, both from 0xd800 to 0xdfff, takes four bytes.
      length += unit < 0x80 ? 1 : unit < 0x800 || (unit & 0xf800) === 0xd800 ? 2 : 3;
    }
    const out = new Uint8Array(length);
    let at = 0;
    for (let i = 0; i < s.length; i++) {
      let cp = s.charCodeAt(i);
      if (cp < 0x80) {
        out[at++] = cp;
        continue;
      }
      if (cp < 0x800) {
        out[at++] = 0xc0 | (cp >> 6);
      } else {
        if ((cp & 0xf800) === 0xd800) {
          cp = 0x10000 + ((cp - 0xd800) << 10) + (s.charCodeAt(++i) - 0xdc00);
          out[at++] = 0xf0 | (cp >> 18);
          out[at++] = 0x80 | ((cp >> 12) & 63);
        } else {
          out[at++] = 0xe0 | (cp >> 12);
        }
        out[at++] = 0x80 | ((cp >> 6) & 63);
      }
      out[at++] = 0x80 | (cp & 63);
    }
    return out;
  };

  // How many characters to make a string of at once. One by one, each `+=` leaves an object many
  // times the size of a character. All at once don't fit on the stack, where arguments are.
  const STRING_STEP = 8192;

  // Made when first needed, and kept: making one takes longer than decoding a short text.
  let units = null;

  // As the Encoding Standard says, with U+FFFD for each invalid sequence.
  const utf8Decode = (bytes) => {
    // No byte makes more than one unit, but the last of a character can add two.
    units ??= new Uint16Array(STRING_STEP + 1);
    let count = 0;
    let out = "";
    let cp = 0;
    let missing = 0;
    // What the next byte of the character may be.
    let min = 0x80;
    let max = 0xbf;
    for (let i = 0; i < bytes.length; i++) {
      if (count >= STRING_STEP) {
        out += String.fromCharCode.apply(null, units.subarray(0, count));
        count = 0;
      }
      const byte = bytes[i];
      if (missing > 0) {
        if (byte < min || byte > max) {
          units[count++] = 0xfffd;
          missing = 0;
          // It may start the next character.
          i--;
        } else {
          cp = (cp << 6) | (byte & 63);
          if (--missing === 0) {
            if (cp >= 0x10000) {
              units[count++] = 0xd7c0 + (cp >> 10);
              units[count++] = 0xdc00 | (cp & 0x3ff);
            } else {
              units[count++] = cp;
            }
          }
        }
        min = 0x80;
        max = 0xbf;
      } else if (byte < 0x80) {
        units[count++] = byte;
      } else if (byte >= 0xc2 && byte <= 0xdf) {
        missing = 1;
        cp = byte & 31;
      } else if (byte >= 0xe0 && byte <= 0xef) {
        missing = 2;
        cp = byte & 15;
        if (byte === 0xe0) min = 0xa0;
        if (byte === 0xed) max = 0x9f;
      } else if (byte >= 0xf0 && byte <= 0xf4) {
        missing = 3;
        cp = byte & 7;
        if (byte === 0xf0) min = 0x90;
        if (byte === 0xf4) max = 0x8f;
      } else {
        units[count++] = 0xfffd;
      }
    }
    if (missing > 0) units[count++] = 0xfffd;
    return out + String.fromCharCode.apply(null, units.subarray(0, count));
  };

  class TextEncoder {
    encode(str = "") {
      return utf8Encode(str);
    }
  }

  class TextDecoder {
    decode(input = new Uint8Array(0)) {
      if (input instanceof ArrayBuffer) return utf8Decode(new Uint8Array(input));
      if (ArrayBuffer.isView(input)) return utf8Decode(new Uint8Array(input.buffer, input.byteOffset, input.byteLength));
      return utf8Decode(new Uint8Array(0));
    }
  }

  const btoaFn = (str) => {
    const s = String(str);
    const bytes = new Uint8Array(s.length);
    for (let i = 0; i < s.length; i++) {
      const code = s.charCodeAt(i);
      if (code > 255) throw new Error("btoa: character out of Latin1 range");
      bytes[i] = code;
    }
    return bytesToBase64(bytes);
  };

  const atobFn = (str) => {
    const bytes = base64ToBytes(str);
    let out = "";
    for (let i = 0; i < bytes.length; i += STRING_STEP) {
      out += String.fromCharCode.apply(null, bytes.subarray(i, i + STRING_STEP));
    }
    return out;
  };

  class URLSearchParams {
    constructor(init = "") {
      this._entries = [];
      if (typeof init === "string") {
        const q = init.startsWith("?") ? init.slice(1) : init;
        if (q) {
          for (const part of q.split("&")) {
            if (!part) continue;
            const eq = part.indexOf("=");
            const k = eq >= 0 ? part.slice(0, eq) : part;
            const val = eq >= 0 ? part.slice(eq + 1) : "";
            this._entries.push([
              decodeURIComponent(k.replace(/\+/g, " ")),
              decodeURIComponent(val.replace(/\+/g, " ")),
            ]);
          }
        }
      } else if (Array.isArray(init)) {
        for (const [k, val] of init) this._entries.push([String(k), String(val)]);
      } else if (init && typeof init === "object") {
        for (const [k, val] of Object.entries(init)) this._entries.push([String(k), String(val)]);
      }
    }
    append(name, value) { this._entries.push([String(name), String(value)]); }
    delete(name) { const k = String(name); this._entries = this._entries.filter(([n]) => n !== k); }
    get(name) { const k = String(name); const hit = this._entries.find(([n]) => n === k); return hit ? hit[1] : null; }
    getAll(name) { const k = String(name); return this._entries.filter(([n]) => n === k).map(([, val]) => val); }
    has(name) { const k = String(name); return this._entries.some(([n]) => n === k); }
    set(name, value) {
      const k = String(name);
      const val = String(value);
      let replaced = false;
      this._entries = this._entries.filter(([n]) => {
        if (n !== k) return true;
        if (!replaced) { replaced = true; return true; }
        return false;
      });
      if (replaced) {
        const idx = this._entries.findIndex(([n]) => n === k);
        this._entries[idx] = [k, val];
      } else {
        this._entries.push([k, val]);
      }
    }
    entries() { return this._entries[Symbol.iterator](); }
    keys() { return this._entries.map(([k]) => k)[Symbol.iterator](); }
    values() { return this._entries.map(([, val]) => val)[Symbol.iterator](); }
    forEach(cb, thisArg) { for (const [k, val] of this._entries) cb.call(thisArg, val, k, this); }
    [Symbol.iterator]() { return this.entries(); }
    toString() {
      return this._entries
        .map(([k, val]) => `${encodeURIComponent(k)}=${encodeURIComponent(val)}`)
        .join("&");
    }
  }

  class URL {
    constructor(input, base) {
      let raw = String(input).trim();
      if (base !== undefined) {
        const b = base instanceof URL ? base : new URL(base);
        if (!/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(raw)) {
          if (raw.startsWith("//")) raw = `${b.protocol}${raw}`;
          else if (raw.startsWith("/")) raw = `${b.origin}${raw}`;
          else if (raw.startsWith("?")) raw = `${b.origin}${b.pathname}${raw}`;
          else if (raw.startsWith("#")) raw = `${b.origin}${b.pathname}${b.search}${raw}`;
          else {
            const dir = b.pathname.slice(0, b.pathname.lastIndexOf("/") + 1);
            raw = `${b.origin}${dir}${raw}`;
          }
        }
      }
      const match = /^([a-zA-Z][a-zA-Z0-9+.-]*:)\/\/([^/?#]*)([^?#]*)(\?[^#]*)?(#.*)?$/.exec(raw);
      if (!match) throw new TypeError(`Invalid URL: ${input}`);
      this.protocol = match[1].toLowerCase();
      const authority = match[2];
      const atIdx = authority.lastIndexOf("@");
      const hostPort = atIdx >= 0 ? authority.slice(atIdx + 1) : authority;
      if (hostPort.startsWith("[")) {
        const end = hostPort.indexOf("]");
        if (end < 0) throw new TypeError(`Invalid URL host: ${input}`);
        this.hostname = hostPort.slice(0, end + 1).toLowerCase();
        this.port = hostPort[end + 1] === ":" ? hostPort.slice(end + 2) : "";
      } else {
        const colon = hostPort.lastIndexOf(":");
        if (colon >= 0) {
          this.hostname = hostPort.slice(0, colon).toLowerCase();
          this.port = hostPort.slice(colon + 1);
        } else {
          this.hostname = hostPort.toLowerCase();
          this.port = "";
        }
      }
      const defaultPort = this.protocol === "https:" ? "443" : this.protocol === "http:" ? "80" : "";
      if (this.port === defaultPort) this.port = "";
      this.host = this.port ? `${this.hostname}:${this.port}` : this.hostname;
      this.origin = `${this.protocol}//${this.host}`;
      this.pathname = match[3] || "/";
      this.search = match[4] || "";
      this.hash = match[5] || "";
      this.searchParams = new URLSearchParams(this.search);
    }
    get href() {
      const qs = this.searchParams.toString();
      const search = qs ? `?${qs}` : "";
      return `${this.origin}${this.pathname}${search}${this.hash}`;
    }
    toString() { return this.href; }
    toJSON() { return this.href; }
  }

  class Headers {
    constructor(init) {
      this._map = new Map();
      if (init instanceof Headers) {
        for (const [k, val] of init.entries()) this.append(k, val);
      } else if (Array.isArray(init)) {
        for (const pair of init) {
          if (Array.isArray(pair) && pair.length >= 2) this.append(pair[0], pair[1]);
        }
      } else if (init && typeof init === "object") {
        for (const [k, val] of Object.entries(init)) this.set(k, val);
      }
    }
    append(name, value) {
      const k = String(name).toLowerCase();
      const val = String(value);
      const prev = this._map.get(k);
      this._map.set(k, prev === undefined ? val : `${prev}, ${val}`);
    }
    set(name, value) { this._map.set(String(name).toLowerCase(), String(value)); }
    get(name) { return this._map.get(String(name).toLowerCase()) ?? null; }
    has(name) { return this._map.has(String(name).toLowerCase()); }
    delete(name) { this._map.delete(String(name).toLowerCase()); }
    entries() { return this._map.entries(); }
    keys() { return this._map.keys(); }
    values() { return this._map.values(); }
    forEach(cb, thisArg) { for (const [k, val] of this._map.entries()) cb.call(thisArg, val, k, this); }
    [Symbol.iterator]() { return this._map.entries(); }
    toPlainObject() { return Object.fromEntries(this._map.entries()); }
  }

  class Response {
    constructor(raw) {
      this.status = raw.status;
      this.statusText = raw.statusText || "";
      this.ok = Boolean(raw.ok);
      this.url = raw.url || "";
      this.redirected = Boolean(raw.redirected);
      this.headers = new Headers(raw.headers || []);
      this._bodyBase64 = raw.bodyBase64 || "";
      this._bytes = null;
      this.bodyUsed = false;
    }
    _decodeBytes() {
      if (this._bytes === null) this._bytes = base64ToBytes(this._bodyBase64);
      return this._bytes;
    }
    async arrayBuffer() {
      this.bodyUsed = true;
      const bytes = this._decodeBytes();
      return bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
    }
    async bytes() {
      this.bodyUsed = true;
      return new Uint8Array(this._decodeBytes());
    }
    async text() {
      this.bodyUsed = true;
      return utf8Decode(this._decodeBytes());
    }
    async json() {
      return JSON.parse(await this.text());
    }
    clone() {
      return new Response({
        status: this.status,
        statusText: this.statusText,
        ok: this.ok,
        url: this.url,
        redirected: this.redirected,
        headers: Array.from(this.headers.entries()),
        bodyBase64: this._bodyBase64,
      });
    }
  }

  const actionFetch = (input, init = {}) => {
    if (kind !== "action") {
      return Promise.reject(
        new Error("fetch() is only available inside actions (publicAction, appAction, or internalAction)"),
      );
    }
    let url;
    let baseInit = {};
    if (typeof input === "string") {
      url = input;
    } else if (input instanceof URL) {
      url = input.href;
    } else if (input && typeof input === "object" && typeof input.url === "string") {
      url = input.url;
      baseInit = input;
    } else {
      return Promise.reject(new TypeError("fetch() requires a URL string"));
    }
    const merged = { ...baseInit, ...(init || {}) };
    const method = merged.method ? String(merged.method).toUpperCase() : "GET";
    const headers = new Headers(merged.headers).toPlainObject();
    const request = { op: "http_fetch", url, method, headers };
    if (typeof merged.timeoutMs === "number") request.timeoutMs = merged.timeoutMs;
    if (merged.body !== undefined && merged.body !== null) {
      if (typeof merged.body === "string") {
        request.body = merged.body;
      } else if (merged.body instanceof URLSearchParams) {
        request.body = merged.body.toString();
        if (!headers["content-type"]) request.headers["content-type"] = "application/x-www-form-urlencoded;charset=UTF-8";
      } else if (merged.body instanceof ArrayBuffer) {
        request.bodyBase64 = bytesToBase64(new Uint8Array(merged.body));
      } else if (ArrayBuffer.isView(merged.body)) {
        request.bodyBase64 = bytesToBase64(
          new Uint8Array(merged.body.buffer, merged.body.byteOffset, merged.body.byteLength),
        );
      } else {
        request.body = String(merged.body);
      }
    }
    return call(request).then((raw) => new Response(raw));
  };

  Object.defineProperties(globalThis, {
    publicQuery: { value: definition("query", "public") },
    appQuery: { value: definition("query", "app") },
    internalQuery: { value: definition("query", "internal") },
    publicMutation: { value: definition("mutation", "public") },
    appMutation: { value: definition("mutation", "app") },
    internalMutation: { value: definition("mutation", "internal") },
    publicAction: { value: definition("action", "public") },
    appAction: { value: definition("action", "app") },
    internalAction: { value: definition("action", "internal") },
    query: { value: requireVisibility("query") },
    mutation: { value: requireVisibility("mutation") },
    action: { value: requireVisibility("action") },
    v: { value: v },
    fetch: { value: actionFetch },
    Headers: { value: Headers },
    Response: { value: Response },
    URL: { value: URL },
    URLSearchParams: { value: URLSearchParams },
    TextEncoder: { value: TextEncoder },
    TextDecoder: { value: TextDecoder },
    atob: { value: atobFn },
    btoa: { value: btoaFn },
    // Before the module runs: V8 adds these to each context after its snapshot.
    __adjustBuiltins: {
      value: () => {
        // The memory limit can't count the growable ones, and there are no threads to share any
        // with. `WebAssembly.Memory` can still make one, which leads to its prototype.
        delete SharedArrayBuffer.prototype.constructor;
        delete globalThis.SharedArrayBuffer;
        // V8 compiles these on other threads, which the compute limit doesn't count, and the
        // runner doesn't wait for them. So compile at once, and only return a promise.
        const { Module, Instance } = WebAssembly;
        const promised = {
          async compile(bytes, options) {
            return new Module(bytes, options);
          },
          async instantiate(source, imports, options) {
            if (source instanceof Module) return new Instance(source, imports);
            const module = new Module(source, options);
            return { module, instance: new Instance(module, imports) };
          },
        };
        WebAssembly.compile = promised.compile;
        WebAssembly.instantiate = promised.instantiate;
      },
    },
    // The module's functions: `{ name: { kind, visibility } }`.
    // Multi-file bundles export `__modules = { "path/to/file": namespace }` (namespaced as
    // `"path/to/file:exportName"`, skipping non-function helper exports). Single-file
    // modules export `publicQuery/appQuery/internalQuery` and `*Mutation` directly at top level.
    __analyze: {
      value: () => {
        const exports = globalThis.__exports;
        const functions = {};
        if (isModulesBundle(exports)) {
          for (const [modPath, mod] of Object.entries(exports.__modules)) {
            if (!modPath || modPath.includes(":")) {
              throw new Error(`Invalid function module path ${JSON.stringify(modPath)}`);
            }
            if (!mod || typeof mod !== "object" || Array.isArray(mod)) {
              throw new Error(`Function module ${JSON.stringify(modPath)} isn't an export namespace`);
            }
            for (const [exportName, value] of Object.entries(mod)) {
              if (!isFunctionDef(value)) continue;
              functions[`${modPath}:${exportName}`] = { kind: value.__kind, visibility: value.__visibility };
            }
          }
        } else {
          for (const [name, value] of Object.entries(exports)) {
            if (!isFunctionDef(value)) {
              throw new Error(
                `${name} isn't a function: export only publicQuery, appQuery, internalQuery, publicMutation, appMutation, internalMutation, publicAction, appAction, or internalAction`,
              );
            }
            functions[name] = { kind: value.__kind, visibility: value.__visibility };
          }
        }
        return JSON.stringify(functions);
      },
    },
    __fixClock: { value: fixClock },
    __start: {
      value: (name, argsJson, expected, authJson, allowedVisibilitiesJson) => {
        const exports = globalThis.__exports;
        const fn = resolveFunction(exports, name);
        try {
          if (!fn) throw new Error(`No function ${name}`);
          if (fn.__kind !== expected) throw new Error(`${name} is a ${fn.__kind}, not a ${expected}`);
          const allowed = JSON.parse(allowedVisibilitiesJson || '["public","app","internal"]');
          if (!Array.isArray(allowed) || !allowed.includes(fn.__visibility)) {
            throw new Error(`${name} is ${fn.__visibility} and cannot be called from here`);
          }
          kind = fn.__kind;
          // What the module did as it loaded isn't the call's.
          used.auth = used.clock = used.random = false;
          const args = JSON.parse(argsJson);
          if (fn.args) checkObject(fn.args, args);
          // Who calls: `{ id, name, email, canEdit, canManage, groups }`, or null.
          const auth = JSON.parse(authJson ?? "null");
          const frozen = auth && Object.freeze(auth);

          const invokeSub = (targetKind, ref, subArgs, depth) => {
            if (depth > MAX_CALL_DEPTH) {
              return Promise.reject(new Error(`Function call depth exceeded ${MAX_CALL_DEPTH}`));
            }
            if (targetKind === "mutation" && kind !== "mutation") {
              return Promise.reject(new Error("Only a mutation can run mutations"));
            }
            const refName = typeof ref === "string" ? ref : null;
            if (!refName) return Promise.reject(new Error("Function reference must be a function name"));
            const target = resolveFunction(exports, refName);
            if (!target) return Promise.reject(new Error(`No function ${refName}`));
            if (target.__kind !== targetKind) {
              return Promise.reject(new Error(`${refName} is a ${target.__kind}, not a ${targetKind}`));
            }
            const callArgs = subArgs === undefined ? {} : subArgs;
            try {
              if (target.args) checkObject(target.args, callArgs);
            } catch (err) {
              return Promise.reject(err);
            }
            const subCtx = makeCtx(targetKind === "mutation", depth);
            return Promise.resolve().then(() => target.handler(subCtx, callArgs));
          };

          const mutationFiles = Object.freeze({
            generateUploadUrl: () => call({ op: "files_upload_url" }),
          });

          const makeCtx = (isMutation, depth) =>
            Object.freeze({
              db: isMutation ? mutationDb : queryDb,
              get auth() {
                used.auth = true;
                return frozen;
              },
              runQuery: (ref, subArgs) => invokeSub("query", ref, subArgs, depth + 1),
              ...(isMutation
                ? {
                    runMutation: (ref, subArgs) => invokeSub("mutation", ref, subArgs, depth + 1),
                    files: mutationFiles,
                  }
                : {}),
            });

          const makeActionCtx = () => {
            const requireRef = (ref) => {
              const refName = typeof ref === "string" ? ref : null;
              if (!refName) throw new Error("Function reference must be a function name");
              return refName;
            };
            const files = Object.freeze({
              store: ({ base64, bytes, filename = "image", contentType } = {}) => {
                let encoded = base64;
                if (!encoded && bytes !== undefined) {
                  if (bytes instanceof ArrayBuffer) encoded = bytesToBase64(new Uint8Array(bytes));
                  else if (ArrayBuffer.isView(bytes)) {
                    encoded = bytesToBase64(new Uint8Array(bytes.buffer, bytes.byteOffset, bytes.byteLength));
                  }
                }
                if (typeof encoded !== "string" || encoded.length === 0) {
                  return Promise.reject(new TypeError("ctx.files.store requires base64 or bytes"));
                }
                return call({ op: "files_store", base64: encoded, filename, contentType });
              },
              storeFromUrl: (url, opts = {}) => {
                if (typeof url !== "string" || !url.trim()) {
                  return Promise.reject(new TypeError("ctx.files.storeFromUrl requires a URL string"));
                }
                return call({ op: "files_store_url", url, filename: opts?.filename });
              },
              delete: (fileId) => {
                if (typeof fileId !== "string" || !fileId.trim()) {
                  return Promise.reject(new TypeError("ctx.files.delete requires a file id"));
                }
                return call({ op: "files_delete", fileId: fileId.trim() });
              },
              generateUploadUrl: () => call({ op: "files_upload_url" }),
            });
            const actionCtx = {
              get auth() {
                used.auth = true;
                return frozen;
              },
              runQuery: (ref, subArgs) => {
                let name;
                try { name = requireRef(ref); } catch (err) { return Promise.reject(err); }
                return call({ op: "run_query", name, args: subArgs === undefined ? {} : subArgs });
              },
              runMutation: (ref, subArgs) => {
                let name;
                try { name = requireRef(ref); } catch (err) { return Promise.reject(err); }
                return call({ op: "run_mutation", name, args: subArgs === undefined ? {} : subArgs });
              },
              files,
            };
            Object.defineProperty(actionCtx, "db", {
              enumerable: false,
              get() {
                throw new Error("Actions cannot access ctx.db directly; use ctx.runQuery and ctx.runMutation");
              },
            });
            return Object.freeze(actionCtx);
          };

          const ctx = kind === "action" ? makeActionCtx() : makeCtx(kind === "mutation", 0);
          Promise.resolve()
            .then(() => fn.handler(ctx, args))
            .then(
              (value) => (outcome = { ok: value === undefined ? null : value }),
              (error) => (outcome = { error: errorText(error) }),
            );
        } catch (error) {
          outcome = { error: errorText(error) };
        }
      },
    },
    __poll: {
      value: () => {
        if (outcome && queued.length === 0) {
          try {
            return JSON.stringify({ done: { ...outcome, used } });
          } catch (error) {
            return JSON.stringify({ done: { error: `The result can't be sent: ${errorText(error)}` } });
          }
        }
        inflight = queued;
        queued = [];
        return JSON.stringify({ calls: inflight.map((entry) => entry.request) });
      },
    },
    __resolve: {
      value: (resultsJson) => {
        const results = JSON.parse(resultsJson);
        const answered = inflight;
        inflight = [];
        answered.forEach((entry, at) => {
          const result = results[at];
          if (result && "error" in result) entry.reject(new Error(result.error));
          else entry.resolve(result ? result.ok : null);
        });
      },
    },
  });
})();
