use super::*;

/// Starts V8 and makes the snapshot. Returns `DESCRIBE_GLOBALS` of a context without a snapshot
/// that ran `runtime.js`: it needs an isolate of its own, which can't live beside the others.
fn init_v8() -> &'static str {
    static PLAIN_GLOBALS: OnceLock<String> = OnceLock::new();
    PLAIN_GLOBALS.get_or_init(|| {
        // As in `main`, but on whichever test thread comes first.
        let platform = v8::new_unprotected_default_platform(0, false).make_shared();
        v8::V8::initialize_platform(platform);
        v8::V8::initialize();
        let plain = describe_globals(&mut v8::Isolate::new(Default::default()), RUNTIME);
        runtime_snapshot();
        plain
    })
}

/// Runs the query `name` of `source`, which reads nothing.
fn run(
    worker: &mut WorkerIsolate,
    cache: &Arc<Mutex<BundleCache>>,
    source: &str,
    name: &str,
    now: u64,
    seed: u64,
) -> Result<Value, String> {
    let hash = sha256_hex(source);
    if cache.lock().unwrap().get(&hash).is_none() {
        cache.lock().unwrap().put(
            hash.clone(),
            CachedBundle {
                source: Arc::new(source.to_string()),
                code_cache: None,
            },
        );
    }
    let (outbound, _sent) = mpsc::channel();
    let (_answers, inbound) = mpsc::channel();
    let job = Job {
        call_id: 1,
        message: json!({
            "type": "run", "hash": hash, "tenantId": "a", "name": name, "kind": "query",
            "args": {}, "auth": null, "now": now, "seed": seed,
        }),
        enqueued_at: Instant::now(),
        outbound,
        inbound,
        inflight: Arc::new(Mutex::new(HashMap::new())),
    };
    execute_run(worker, &job, cache).map(|done| done["result"].clone())
}

fn new_cache() -> Arc<Mutex<BundleCache>> {
    Arc::new(Mutex::new(BundleCache::new(8)))
}

/// Every property reachable from the global object, with its attributes and kind of value.
const DESCRIBE_GLOBALS: &str = r#"(() => {
  const seen = new Map([[globalThis, "globalThis"]]);
  const lines = [];
  for (const [object, path] of seen) {
    lines.push(`${path} extensible=${Object.isExtensible(object)} proto=${seen.get(Object.getPrototypeOf(object))}`);
    for (const key of Reflect.ownKeys(object)) {
      const d = Object.getOwnPropertyDescriptor(object, key);
      const at = `${path}.${String(key)}`;
      const plain = "value" in d && (typeof d.value !== "object" && typeof d.value !== "function");
      lines.push(`${at} ${d.writable} ${d.enumerable} ${d.configurable} ${plain ? String(d.value) : typeof d.value}`);
      for (const inner of [d.value, d.get, d.set]) {
        if (inner !== null && (typeof inner === "object" || typeof inner === "function") && !seen.has(inner)) seen.set(inner, at);
      }
    }
  }
  return lines.join("\n");
})()"#;

fn describe_globals(isolate: &mut v8::OwnedIsolate, before: &str) -> String {
    v8::scope!(let scope, isolate);
    let context = v8::Context::new(scope, Default::default());
    let scope = &mut v8::ContextScope::new(scope, context);
    let mut result = String::new();
    for code in [before, DESCRIBE_GLOBALS] {
        let code = v8::String::new(scope, code).unwrap();
        let value = v8::Script::compile(scope, code, None)
            .and_then(|script| script.run(scope))
            .unwrap();
        result = value.to_rust_string_lossy(scope);
    }
    result
}

#[test]
fn a_snapshot_context_has_the_same_globals_as_one_that_ran_the_runtime() {
    let plain = init_v8();
    let from_snapshot = describe_globals(&mut WorkerIsolate::new(None).isolate, "");
    let only_in = |a: &str, b: &str| {
        let b: std::collections::HashSet<&str> = b.lines().collect();
        a.lines().filter(|line| !b.contains(line)).map(String::from).collect::<Vec<_>>()
    };
    assert!(plain.contains("globalThis.publicQuery"));
    assert_eq!(only_in(plain, &from_snapshot), Vec::<String>::new());
    assert_eq!(only_in(&from_snapshot, plain), Vec::<String>::new());
}

#[test]
fn nothing_a_call_changes_is_there_in_the_next() {
    init_v8();
    let source = r#"
      let calls = 0;
      export const f = publicQuery(() => {
        const seen = [
          ++calls, globalThis.left, [].left, v.left, new Headers().left, new URL("https://a.b").left,
          (() => {}).left, typeof JSON.parse("{}"),
        ];
        globalThis.left = Array.prototype.left = Headers.prototype.left = URL.prototype.left = 1;
        Function.prototype.left = Object.prototype.left = 1;
        TextEncoder.left = 1;
        JSON.parse = () => 1;
        return seen;
      });
    "#;
    let cache = new_cache();
    let mut worker = WorkerIsolate::new(Some("a".into()));
    for _ in 0..3 {
        let result = run(&mut worker, &cache, source, "f", 1, 1);
        assert_eq!(result, Ok(json!([1, null, null, null, null, null, null, "object"])));
    }
}

#[test]
fn each_call_has_its_own_fixed_clock_and_random_numbers() {
    init_v8();
    let source = r#"
      const loaded = Date.now();
      export const f = publicQuery(() => [loaded, Date.now(), new Date().getTime(), Math.random(), Math.random()]);
    "#;
    let cache = new_cache();
    let mut warm = WorkerIsolate::new(Some("a".into()));
    let first = run(&mut warm, &cache, source, "f", 1_000, 7).unwrap();
    assert_eq!(first[0], first[1]);
    assert_eq!((first[1].as_f64(), first[2].as_f64()), (Some(1000.0), Some(1000.0)));
    assert_ne!(first[3], first[4]);

    let other = run(&mut warm, &cache, source, "f", 2_000, 8).unwrap();
    assert_eq!(other[0].as_f64(), Some(2000.0));
    assert_ne!(other[3], first[3]);

    // The same clock and seed give the same, on a used isolate and on a new one.
    assert_eq!(run(&mut warm, &cache, source, "f", 1_000, 7).unwrap(), first);
    drop(warm);
    let mut fresh = WorkerIsolate::new(Some("a".into()));
    assert_eq!(run(&mut fresh, &cache, source, "f", 1_000, 7).unwrap(), first);
}

#[test]
fn hash_seeds_and_random_numbers_are_not_fixed_by_the_snapshot() {
    init_v8();
    // Otherwise every runner would hash with the same seed, and keys made to collide would.
    assert!(v8::StartupData::from(runtime_snapshot()).can_be_rehashed());

    let random = || {
        let mut worker = WorkerIsolate::new(None);
        v8::scope!(let scope, &mut worker.isolate);
        let context = v8::Context::new(scope, Default::default());
        let scope = &mut v8::ContextScope::new(scope, context);
        let code = v8::String::new(scope, "Math.random()").unwrap();
        let value = v8::Script::compile(scope, code, None).unwrap().run(scope).unwrap();
        value.number_value(scope).unwrap()
    };
    assert_ne!(random(), random());
}

#[test]
fn memory_and_compute_limits_hold() {
    init_v8();
    let source = r#"
      export const fill = publicQuery(() => { const all = []; for (;;) all.push({ at: all.length }); });
      export const spin = publicQuery(() => { for (;;); });
    "#;
    let cache = new_cache();
    for (name, message) in [
        ("fill", "The function used too much memory"),
        ("spin", "The function ran too long"),
    ] {
        let mut worker = WorkerIsolate::new(Some("a".into()));
        assert_eq!(run(&mut worker, &cache, source, name, 1, 1), Err(message.into()));
        assert!(worker.flags.stopped());
        worker.isolate.cancel_terminate_execution();
    }
}
