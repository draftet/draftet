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
    // In contexts made during the call, and ahead of it.
    for prepare in [false, false, true, true] {
        if prepare {
            worker.prepare_context();
        }
        let result = run(&mut worker, &cache, source, "f", 1, 1);
        assert_eq!(result, Ok(json!([1, null, null, null, null, null, null, "object"])));
        assert!(worker.next_context.is_none());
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
    warm.prepare_context();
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

/// Waits until the watchdog stops the call that computes in `worker`.
fn wait_for_timeout(worker: &WorkerIsolate) {
    let since = Instant::now();
    while !worker.flags.timed_out.load(Ordering::SeqCst) {
        assert!(since.elapsed() < Duration::from_secs(20), "the watchdog never came");
        thread::sleep(Duration::from_millis(1));
    }
}

#[test]
#[cfg(target_os = "linux")]
fn the_compute_limit_counts_cpu_time_with_a_limit_on_elapsed_time() {
    init_v8();
    let worker = WorkerIsolate::new(None);
    let limit = Duration::from_millis(200);

    // Off the CPU, as when others use every core: only the limit on elapsed time counts.
    worker.clock.reset_with(limit);
    let since = Instant::now();
    worker.clock.start();
    thread::sleep(limit * 2);
    assert!(!worker.flags.stopped());
    wait_for_timeout(&worker);
    assert!(since.elapsed() >= limit * ELAPSED_LIMIT_FACTOR);
    worker.clock.stop();

    // On the CPU, in two parts with a wait for data between them.
    worker.clock.reset_with(limit);
    let cpu = ThreadCpuClock::of_this_thread();
    let began = cpu.now();
    worker.clock.start();
    while cpu.now() - began < limit / 2 {}
    worker.clock.stop();
    assert!(!worker.flags.stopped());
    thread::sleep(limit * 2);
    worker.clock.start();
    while !worker.flags.stopped() && cpu.now() - began < limit * 4 {}
    assert!(worker.flags.stopped());
    assert!(cpu.now() - began >= limit);
}

fn job(call_id: u64, tenant_id: Option<&str>, waited: Duration) -> Job {
    Job {
        call_id,
        message: json!({"tenantId": tenant_id}),
        enqueued_at: Instant::now() - waited,
        outbound: mpsc::channel().0,
        inbound: mpsc::channel().1,
        inflight: Arc::new(Mutex::new(HashMap::new())),
    }
}

/// Pushes a job of `tenant_id` while workers with isolates of `idle` wait, longest idle first.
/// Returns which of them got it.
fn worker_given(idle: &[Option<&str>], tenant_id: Option<&str>) -> usize {
    let queue = JobQueue::new(1);
    let handed: Vec<_> = idle
        .iter()
        .map(|tenant| {
            let (handoff, handed) = mpsc::channel();
            queue.queue.lock().unwrap().idle.push(IdleWorker {
                thread: thread::current().id(),
                tenant_id: tenant.map(str::to_string),
                handoff,
            });
            handed
        })
        .collect();
    queue.push(job(1, tenant_id, Duration::ZERO));
    let q = queue.queue.lock().unwrap();
    assert_eq!((q.jobs.len(), q.idle.len()), (0, idle.len() - 1));
    handed.iter().position(|handed| handed.try_recv().is_ok()).unwrap()
}

#[test]
fn a_job_goes_to_the_idle_worker_with_its_tenants_isolate() {
    assert_eq!(worker_given(&[Some("a"), Some("b"), None, Some("c")], Some("b")), 1);
    // The one used last, so the others of the same tenant can go to someone else.
    assert_eq!(worker_given(&[Some("a"), Some("b"), Some("a")], Some("a")), 2);
    // Without one: a worker with an unused isolate, else the one idle longest.
    assert_eq!(worker_given(&[Some("a"), None, Some("b")], Some("c")), 1);
    assert_eq!(worker_given(&[Some("a"), Some("b")], Some("c")), 0);
    assert_eq!(worker_given(&[Some("a"), None], None), 1);
}

/// A queue with one place, taken by a running job, while `waiting` jobs (id, tenant) wait.
fn busy_queue(waiting: &[(u64, &str)]) -> JobQueue {
    let queue = JobQueue::new(1);
    queue.push(job(0, None, Duration::ZERO));
    assert_eq!(queue.wait(None, false).try_recv().unwrap().call_id, 0);
    for (id, tenant) in waiting {
        queue.push(job(*id, Some(tenant), Duration::ZERO));
    }
    queue
}

#[test]
fn waiting_jobs_run_in_order_except_a_moments_preference_for_the_same_tenant() {
    let queue = busy_queue(&[(1, "a"), (2, "b"), (3, "a"), (4, "b")]);
    let next = |tenant| queue.wait(tenant, true).try_recv().unwrap().call_id;
    // A slow machine may take longer than the preference lasts: keep the head fresh.
    queue.queue.lock().unwrap().jobs[0].enqueued_at = Instant::now() + Duration::from_secs(60);
    assert_eq!(next(Some("b")), 2);
    assert_eq!(next(None), 1);
    // The first in line waited too long: it's next, whoever asks.
    queue.queue.lock().unwrap().jobs[0].enqueued_at = Instant::now() - TENANT_AFFINITY_MAX_WAIT;
    assert_eq!(next(Some("b")), 3);
    assert_eq!(next(Some("c")), 4);
}

#[test]
fn idle_workers_get_no_job_without_a_free_place() {
    let queue = busy_queue(&[]);
    let (a, b) = (queue.wait(Some("a"), false), queue.wait(Some("b"), false));
    queue.push(job(1, Some("a"), Duration::ZERO));
    queue.push(job(2, Some("a"), Duration::ZERO));
    assert!(a.try_recv().is_err() && b.try_recv().is_err());

    // The worker that finishes leaves the job to the one with its tenant's isolate.
    let c = queue.wait(Some("c"), true);
    assert_eq!(a.try_recv().unwrap().call_id, 1);
    assert!(b.try_recv().is_err() && c.try_recv().is_err());

    let a = queue.wait(Some("a"), true);
    assert_eq!(a.try_recv().unwrap().call_id, 2);
}

#[test]
fn every_job_is_run_once_by_workers_that_come_and_go() {
    let queue = Arc::new(JobQueue::new(3));
    let (done, ran) = mpsc::channel();
    let running = Arc::new(AtomicUsize::new(0));
    for _ in 0..8 {
        let (queue, done, running) = (queue.clone(), done.clone(), running.clone());
        thread::spawn(move || {
            let mut tenant: Option<String> = None;
            let mut finished = false;
            loop {
                let job = queue.wait(tenant.as_deref(), finished).recv().unwrap();
                let at_once = running.fetch_add(1, Ordering::SeqCst) + 1;
                tenant = job.message["tenantId"].as_str().map(str::to_string);
                finished = true;
                thread::yield_now();
                running.fetch_sub(1, Ordering::SeqCst);
                if done.send((job.call_id, at_once)).is_err() {
                    return;
                }
            }
        });
    }
    let pushers: Vec<_> = (0..4u64)
        .map(|pusher| {
            let queue = queue.clone();
            thread::spawn(move || {
                for n in 0..2_000 {
                    let tenant = format!("t{}", n % 7);
                    queue.push(job(pusher * 10_000 + n, Some(&tenant), Duration::ZERO));
                }
            })
        })
        .collect();
    let mut ids: Vec<u64> = (0..8_000)
        .map(|_| {
            let (id, at_once) = ran.recv_timeout(Duration::from_secs(20)).expect("no job is lost");
            assert!(at_once <= 3, "{at_once} ran at once");
            id
        })
        .collect();
    pushers.into_iter().for_each(|pusher| pusher.join().unwrap());
    ids.sort_unstable();
    ids.dedup();
    assert_eq!(ids.len(), 8_000);
}

/// Starts a worker. The returned function runs the query `f` of a source on it for a tenant.
fn start_worker(max_idle: Duration) -> (Arc<JobQueue>, impl Fn(Option<&str>, &str) -> Value) {
    init_v8();
    let (queue, cache) = (Arc::new(JobQueue::new(1)), new_cache());
    let (q, c) = (queue.clone(), cache.clone());
    thread::spawn(move || worker_loop(q, c, max_idle));
    let jobs = queue.clone();
    let run = move |tenant_id: Option<&str>, source: &str| {
        let hash = sha256_hex(source);
        cache.lock().unwrap().put(
            hash.clone(),
            CachedBundle {
                source: Arc::new(source.to_string()),
                code_cache: None,
            },
        );
        let (outbound, answers) = mpsc::channel();
        queue.push(Job {
            message: json!({
                "type": "run", "hash": hash, "tenantId": tenant_id, "name": "f", "kind": "query",
                "args": {}, "auth": null, "now": 1, "seed": 1,
            }),
            outbound,
            ..job(1, None, Duration::ZERO)
        });
        answers.recv_timeout(Duration::from_secs(20)).expect("an answer")
    };
    (jobs, run)
}

/// Waits until the only worker is idle with an isolate of `tenant_id`.
fn wait_for_idle(queue: &JobQueue, tenant_id: Option<&str>) {
    let since = Instant::now();
    while !matches!(&queue.queue.lock().unwrap().idle[..], [w] if w.tenant_id.as_deref() == tenant_id) {
        assert!(since.elapsed() < Duration::from_secs(20), "no idle worker for {tenant_id:?}");
        thread::sleep(Duration::from_millis(1));
    }
}

#[test]
fn an_idle_worker_gives_up_its_tenants_isolate() {
    let ok = "export const f = publicQuery(() => 1);";
    let (queue, run) = start_worker(Duration::from_millis(100));
    for tenant in ["a", "a", "b"] {
        assert_eq!(run(Some(tenant), ok)["result"], json!(1));
        wait_for_idle(&queue, None);
    }

    let (queue, run) = start_worker(Duration::from_secs(600));
    run(Some("a"), ok);
    wait_for_idle(&queue, Some("a"));
}

#[test]
fn no_job_is_lost_when_it_comes_as_the_isolate_is_given_up() {
    let ok = "export const f = publicQuery(() => 1);";
    let (_queue, run) = start_worker(Duration::from_micros(500));
    for n in 0..300 {
        assert_eq!(run(Some("a"), ok)["result"], json!(1));
        thread::sleep(Duration::from_micros(n % 30 * 100));
    }
}

#[test]
fn a_worker_keeps_answering_through_changes_of_tenant_and_stopped_calls() {
    let (_queue, run) = start_worker(Duration::from_secs(600));
    let ok = "export const f = publicQuery(() => { const seen = globalThis.left; globalThis.left = 1; return [seen]; });";
    let spin = "export const f = publicQuery(() => { for (;;); });";
    for tenant in [Some("a"), Some("a"), Some("b"), None, None, Some("a")] {
        assert_eq!(run(tenant, ok)["result"], json!([null]));
        thread::sleep(Duration::from_millis(20));
    }
    assert_eq!(run(Some("a"), spin)["message"], "The function ran too long");
    for tenant in [Some("a"), Some("b")] {
        assert_eq!(run(tenant, ok)["result"], json!([null]));
    }
}
