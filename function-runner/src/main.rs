//! Standalone multi-worker V8 daemon for Draftet App functions (`Backend.Functions`).
//!
//! Runs as an independent process (never spawned with backend secrets) listening on a Unix
//! domain socket (`--listen unix:///path/to.sock`) or TCP address (`--listen 127.0.0.1:9090`).
//!
//! Wire protocol: 4-byte big-endian length-prefixed JSON frames, multiplexed by numeric `id`:
//! * Handshake: `{"type":"hello","token":"..."}` -> `{"type":"hello_ok","workers":N,"version":2}`
//! * Heartbeat: `{"type":"ping"}` -> `{"type":"pong"}`
//! * Analyze:   `{"id":1,"type":"analyze","hash":"<sha256>"}` -> `{"id":1,"type":"analyzed","functions":{...}}`
//! * Run:       `{"id":2,"type":"run","hash":"<sha256>","tenantId":"...","name":"...","kind":"query"|"mutation"|"action","args":{},"allowedVisibilities":[...],"auth":...,"now":...,"seed":...}`
//!   - On bundle cache miss: runner sends `{"id":2,"type":"need_bundle","hash":"..."}`
//!     and expects `{"id":2,"type":"bundle","hash":"...","source":"..."}` (verified against SHA-256).
//!   - During execution: runner sends `{"id":2,"type":"calls","calls":[...]}` and expects
//!     `{"id":2,"type":"results","results":[...]}`.
//!   - Finishes with `{"id":2,"type":"done","result":...,"used":...}` or `{"id":2,"type":"error","message":"..."}`.
//!
//! Security & performance:
//! * `runtime.js` is in a V8 startup snapshot made once at startup, before any tenant's code: each
//!   call's fresh context starts with it instead of running it.
//! * Compiled V8 bytecode (`CachedData`) + source are cached in a bounded LRU keyed by SHA-256.
//! * A job goes to an idle worker that still has its tenant's isolate, if there is one.
//! * Each worker thread isolates tenants by recreating its `v8::Isolate` whenever `tenantId`
//!   changes, is absent, or after any OOM/timeout — tenants never share a V8 heap.
//! * Per-isolate 64 MiB heap limit, 1s query/mutation and 5s action CPU time limit (5 times that in
//!   elapsed time), no JS fs/net APIs.
//!   A function over the heap limit is stopped, with +256 MiB headroom once until V8 does so. V8
//!   checks the limit only after allocating a large object, so one can go over it unnoticed.
//! * Per-isolate 64 MiB limit of memory outside the heap. `ArrayBuffer`s over it are never allocated.
//!   Resizable ones and `WebAssembly` are checked when V8 collects garbage, so a function can go over
//!   it for a moment, but no single `WebAssembly.Memory` can.
//! * Pre-auth frames are capped at 4 KiB with a 5s read timeout, concurrent connections are
//!   bounded (`--max-connections`), and non-loopback TCP binds require `--token`.
//! * In multi-node TCP/DNS deployments, run runner traffic over a private network (WireGuard /
//!   VPC / service mesh TLS) because the binary framing protocol itself is plaintext.

use std::alloc::{self, Layout};
use std::cell::Cell;
use std::collections::{HashMap, VecDeque};
use std::env;
use std::ffi::c_void;
use std::io::{self, Read, Write};
use std::net::{TcpListener, TcpStream};
#[cfg(unix)]
use std::os::unix::fs::PermissionsExt;
#[cfg(unix)]
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{mpsc, Arc, Condvar, Mutex, OnceLock};
use std::thread;
use std::time::{Duration, Instant};

use serde_json::{json, Value};
use sha2::{Digest, Sha256};

const RUNTIME: &str = include_str!("runtime.js");
const HEAP_LIMIT: usize = 64 * 1024 * 1024;
/// Added to the limit once it's reached, for what V8 still allocates until it stops the function.
/// V8 ends the whole process when that doesn't fit. One array or string can be larger than the
/// limit by itself: this fits the largest that `new Array(length)` allocates at once (2^25 elements).
const HEAP_OOM_HEADROOM: usize = 256 * 1024 * 1024;
/// Of an isolate's `ArrayBuffer`s and `WebAssembly`, which are outside its heap.
const BUFFER_LIMIT: usize = 64 * 1024 * 1024;
/// The CPU time a call may use, so that it doesn't matter how busy the machine is.
const COMPUTE_LIMIT: Duration = Duration::from_secs(1);
const ACTION_COMPUTE_LIMIT: Duration = Duration::from_secs(5);
/// A call may compute for this many times its limit in elapsed time, waiting for a core included:
/// it holds the place of others.
const ELAPSED_LIMIT_FACTOR: u32 = 5;
/// How long the watchdog sleeps at least before it looks at a call's CPU time again.
const WATCHDOG_MIN_SLEEP: Duration = Duration::from_millis(1);
const MAX_MESSAGE: usize = 64 * 1024 * 1024;
const MAX_PREAUTH_MESSAGE: usize = 4 * 1024;
const PREAUTH_TIMEOUT: Duration = Duration::from_secs(5);
const DEFAULT_MAX_CONNECTIONS: usize = 64;
const TENANT_AFFINITY_MAX_WAIT: Duration = Duration::from_millis(5);
/// How long an idle worker keeps a tenant's isolate, and with it the memory its calls left.
const DEFAULT_ISOLATE_IDLE_SECONDS: u64 = 30 * 60;
const DEFAULT_ISOLATES: usize = 64;
const MAX_READS: usize = 4096;
const DEFAULT_CACHE_ENTRIES: usize = 256;

struct Config {
    listen: String,
    /// How many calls run at once. The backend sends no more, and shares them between tenants.
    workers: usize,
    /// How many isolates to keep, each on its own thread: more than `workers` keeps more tenants'
    /// isolates warm without running more calls at once.
    isolates: usize,
    token: Option<String>,
    cache_entries: usize,
    max_connections: usize,
    isolate_max_idle: Duration,
    exit_on_stdin_eof: bool,
}

fn parse_config() -> Config {
    let mut listen = env::var("FUNCTION_RUNNER_LISTEN").unwrap_or_else(|_| "127.0.0.1:9090".to_string());
    let default_workers = thread::available_parallelism()
        .map(|n| (n.get() * 2).max(16))
        .unwrap_or(16);
    let mut workers = env::var("FUNCTION_RUNNER_WORKERS")
        .ok()
        .and_then(|v| v.parse::<usize>().ok())
        .filter(|&n| n > 0)
        .unwrap_or(default_workers);
    let mut isolates = env::var("FUNCTION_RUNNER_ISOLATES")
        .ok()
        .and_then(|v| v.parse::<usize>().ok())
        .filter(|&n| n > 0)
        .unwrap_or(DEFAULT_ISOLATES);
    let mut token = env::var("FUNCTION_RUNNER_TOKEN")
        .ok()
        .map(|v| v.trim().to_string())
        .filter(|v| !v.is_empty());
    let mut cache_entries = env::var("FUNCTION_RUNNER_CACHE_ENTRIES")
        .ok()
        .and_then(|v| v.parse::<usize>().ok())
        .filter(|&n| n > 0)
        .unwrap_or(DEFAULT_CACHE_ENTRIES);
    let mut max_connections = env::var("FUNCTION_RUNNER_MAX_CONNECTIONS")
        .ok()
        .and_then(|v| v.parse::<usize>().ok())
        .filter(|&n| n > 0)
        .unwrap_or(DEFAULT_MAX_CONNECTIONS);
    let mut isolate_idle_seconds = env::var("FUNCTION_RUNNER_ISOLATE_IDLE_SECONDS")
        .ok()
        .and_then(|v| v.parse::<u64>().ok())
        .filter(|&n| n > 0)
        .unwrap_or(DEFAULT_ISOLATE_IDLE_SECONDS);
    let mut exit_on_stdin_eof = false;

    let args: Vec<String> = env::args().collect();
    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--listen" if i + 1 < args.len() => {
                listen = args[i + 1].clone();
                i += 2;
            }
            "--workers" if i + 1 < args.len() => {
                if let Ok(n) = args[i + 1].parse::<usize>()
                    && n > 0
                {
                    workers = n;
                }
                i += 2;
            }
            "--isolates" if i + 1 < args.len() => {
                if let Ok(n) = args[i + 1].parse::<usize>()
                    && n > 0
                {
                    isolates = n;
                }
                i += 2;
            }
            "--token" if i + 1 < args.len() => {
                let t = args[i + 1].trim().to_string();
                token = if t.is_empty() { None } else { Some(t) };
                i += 2;
            }
            "--cache-entries" if i + 1 < args.len() => {
                if let Ok(n) = args[i + 1].parse::<usize>()
                    && n > 0
                {
                    cache_entries = n;
                }
                i += 2;
            }
            "--max-connections" if i + 1 < args.len() => {
                if let Ok(n) = args[i + 1].parse::<usize>()
                    && n > 0
                {
                    max_connections = n;
                }
                i += 2;
            }
            "--isolate-idle-seconds" if i + 1 < args.len() => {
                if let Ok(n) = args[i + 1].parse::<u64>()
                    && n > 0
                {
                    isolate_idle_seconds = n;
                }
                i += 2;
            }
            "--exit-on-stdin-eof" => {
                exit_on_stdin_eof = true;
                i += 1;
            }
            _ => i += 1,
        }
    }

    Config {
        listen,
        workers,
        isolates: isolates.max(workers),
        token,
        cache_entries,
        max_connections,
        isolate_max_idle: Duration::from_secs(isolate_idle_seconds),
        exit_on_stdin_eof,
    }
}

#[derive(Clone)]
struct CachedBundle {
    source: Arc<String>,
    code_cache: Option<Arc<Vec<u8>>>,
}

struct BundleCache {
    capacity: usize,
    entries: HashMap<String, CachedBundle>,
    order: VecDeque<String>,
}

impl BundleCache {
    fn new(capacity: usize) -> Self {
        Self {
            capacity: capacity.max(1),
            entries: HashMap::new(),
            order: VecDeque::new(),
        }
    }

    fn get(&mut self, hash: &str) -> Option<CachedBundle> {
        let entry = self.entries.get(hash).cloned()?;
        self.touch(hash);
        Some(entry)
    }

    fn put(&mut self, hash: String, bundle: CachedBundle) {
        if self.entries.contains_key(&hash) {
            self.entries.insert(hash.clone(), bundle);
            self.touch(&hash);
            return;
        }
        while self.entries.len() >= self.capacity {
            if let Some(oldest) = self.order.pop_front() {
                self.entries.remove(&oldest);
            } else {
                break;
            }
        }
        self.order.push_back(hash.clone());
        self.entries.insert(hash, bundle);
    }

    fn update_code_cache(&mut self, hash: &str, code_cache: Arc<Vec<u8>>) {
        if let Some(entry) = self.entries.get_mut(hash) {
            entry.code_cache = Some(code_cache);
        }
    }

    fn touch(&mut self, hash: &str) {
        if let Some(pos) = self.order.iter().position(|k| k == hash) {
            self.order.remove(pos);
        }
        self.order.push_back(hash.to_string());
    }
}

struct Job {
    call_id: u64,
    message: Value,
    enqueued_at: Instant,
    outbound: mpsc::Sender<Value>,
    inbound: mpsc::Receiver<Value>,
    inflight: Arc<Mutex<HashMap<u64, mpsc::Sender<Value>>>>,
}

/// A worker waiting for a job, and the tenant whose isolate it still has: `None` if its isolate
/// has run nothing yet.
struct IdleWorker {
    thread: thread::ThreadId,
    tenant_id: Option<String>,
    handoff: mpsc::Sender<Job>,
}

struct Queue {
    jobs: VecDeque<Job>,
    /// Longest idle first.
    idle: Vec<IdleWorker>,
    /// How many more jobs may run now. Jobs wait only while it's 0, or while no worker is idle.
    free_places: usize,
}

struct JobQueue {
    queue: Mutex<Queue>,
}

impl JobQueue {
    /// A queue that lets `places` jobs run at once, however many workers there are.
    fn new(places: usize) -> Self {
        Self {
            queue: Mutex::new(Queue {
                jobs: VecDeque::new(),
                idle: Vec::new(),
                free_places: places,
            }),
        }
    }

    fn push(&self, job: Job) {
        let mut q = self.queue.lock().unwrap();
        q.jobs.push_back(job);
        q.dispatch(None);
    }

    /// Makes the calling worker idle, and frees the place of the job it `finished`. It gets its
    /// next job from the receiver.
    fn wait(&self, tenant_id: Option<&str>, finished: bool) -> mpsc::Receiver<Job> {
        let (handoff, handed) = mpsc::channel();
        let mut q = self.queue.lock().unwrap();
        q.idle.push(IdleWorker {
            thread: thread::current().id(),
            tenant_id: tenant_id.map(str::to_string),
            handoff,
        });
        if finished {
            q.free_places += 1;
        }
        q.dispatch(tenant_id);
        handed
    }

    /// Marks the isolate of the calling idle worker as unused, so it may replace it. False if the
    /// worker was given a job in the meantime.
    fn forget_tenant(&self) -> bool {
        let mut q = self.queue.lock().unwrap();
        let this = thread::current().id();
        match q.idle.iter_mut().find(|w| w.thread == this) {
            Some(worker) => {
                worker.tenant_id = None;
                true
            }
            None => false,
        }
    }
}

impl Queue {
    /// Hands waiting jobs to idle workers while there are places.
    fn dispatch(&mut self, preferred_tenant: Option<&str>) {
        while self.free_places > 0
            && !self.idle.is_empty()
            && let Some(job) = self.next_job(preferred_tenant)
        {
            let worker = self.worker_for(job.message["tenantId"].as_str());
            self.free_places -= 1;
            let _ = worker.handoff.send(job);
        }
    }

    /// Takes the job that waits longest, or one of `preferred_tenant`, whose isolate just became
    /// free, as long as the first in line hasn't waited past the fairness bound.
    fn next_job(&mut self, preferred_tenant: Option<&str>) -> Option<Job> {
        let head_fresh = self.jobs.front()?.enqueued_at.elapsed() < TENANT_AFFINITY_MAX_WAIT;
        let at = preferred_tenant
            .filter(|_| head_fresh)
            .and_then(|tenant| {
                self.jobs
                    .iter()
                    .position(|j| j.message["tenantId"].as_str() == Some(tenant))
            })
            .unwrap_or(0);
        self.jobs.remove(at)
    }

    /// Takes the idle worker used last with the tenant's isolate, else one with an unused isolate,
    /// else the one idle longest: its isolate is the least likely to be needed again.
    fn worker_for(&mut self, tenant: Option<&str>) -> IdleWorker {
        let at = self
            .idle
            .iter()
            .rposition(|w| tenant.is_some() && w.tenant_id.as_deref() == tenant)
            .or_else(|| self.idle.iter().position(|w| w.tenant_id.is_none()))
            .unwrap_or(0);
        self.idle.remove(at)
    }
}

struct HeapGuard {
    handle: v8::IsolateHandle,
    oom: Arc<AtomicBool>,
    extended: AtomicBool,
    /// Whether `count_outside_heap` is about to run.
    counting: AtomicBool,
}

impl HeapGuard {
    fn stop(&self) {
        self.oom.store(true, Ordering::SeqCst);
        self.handle.terminate_execution();
    }
}

/// Measures the CPU time of the thread that made it, on any thread, while that thread lives.
/// Elsewhere than on Linux it measures elapsed time instead.
#[derive(Clone, Copy)]
struct ThreadCpuClock {
    #[cfg(target_os = "linux")]
    id: libc::clockid_t,
    #[cfg(not(target_os = "linux"))]
    made: Instant,
}

impl ThreadCpuClock {
    #[cfg(target_os = "linux")]
    fn of_this_thread() -> Self {
        let mut id = 0;
        let failed = unsafe { libc::pthread_getcpuclockid(libc::pthread_self(), &mut id) };
        assert_eq!(failed, 0, "a running thread has a CPU clock");
        Self { id }
    }

    #[cfg(target_os = "linux")]
    fn now(&self) -> Duration {
        let mut time = libc::timespec {
            tv_sec: 0,
            tv_nsec: 0,
        };
        let failed = unsafe { libc::clock_gettime(self.id, &mut time) };
        assert_eq!(failed, 0, "the thread of a CPU clock lives");
        Duration::new(time.tv_sec as u64, time.tv_nsec as u32)
    }

    #[cfg(not(target_os = "linux"))]
    fn of_this_thread() -> Self {
        Self {
            made: Instant::now(),
        }
    }

    #[cfg(not(target_os = "linux"))]
    fn now(&self) -> Duration {
        self.made.elapsed()
    }
}

/// When to stop the call that computes: at whichever comes first.
#[derive(Clone, Copy)]
struct Deadline {
    cpu: Duration,
    elapsed: Instant,
}

impl Deadline {
    /// How long the call can go on at least. `None` if it's over.
    fn left(&self, cpu: &ThreadCpuClock) -> Option<Duration> {
        // CPU time passes no faster than time does.
        let left = self
            .cpu
            .saturating_sub(cpu.now())
            .min(self.elapsed.saturating_duration_since(Instant::now()));
        (!left.is_zero()).then_some(left)
    }
}

struct WatchdogState {
    deadline: Option<Deadline>,
    stopped: bool,
}

/// Counts the time a call computes, not the time it waits for data.
struct Clock {
    watchdog: Arc<(Mutex<WatchdogState>, Condvar)>,
    timed_out: Arc<AtomicBool>,
    cpu: ThreadCpuClock,
    cpu_left: Cell<Duration>,
    elapsed_left: Cell<Duration>,
    since: Cell<Option<(Duration, Instant)>>,
}

impl Clock {
    fn new(
        watchdog: Arc<(Mutex<WatchdogState>, Condvar)>,
        timed_out: Arc<AtomicBool>,
        cpu: ThreadCpuClock,
    ) -> Self {
        Self {
            watchdog,
            timed_out,
            cpu,
            cpu_left: Cell::new(COMPUTE_LIMIT),
            elapsed_left: Cell::new(COMPUTE_LIMIT * ELAPSED_LIMIT_FACTOR),
            since: Cell::new(None),
        }
    }

    fn reset(&self) {
        self.reset_with(COMPUTE_LIMIT);
    }

    fn reset_with(&self, limit: Duration) {
        self.timed_out.store(false, Ordering::SeqCst);
        self.cpu_left.set(limit);
        self.elapsed_left.set(limit * ELAPSED_LIMIT_FACTOR);
    }

    fn start(&self) {
        let (cpu, now) = (self.cpu.now(), Instant::now());
        self.since.set(Some((cpu, now)));
        let (lock, cvar) = &*self.watchdog;
        let mut st = lock.lock().unwrap();
        st.deadline = Some(Deadline {
            cpu: cpu + self.cpu_left.get(),
            elapsed: now + self.elapsed_left.get(),
        });
        cvar.notify_one();
    }

    fn stop(&self) {
        let (lock, _cvar) = &*self.watchdog;
        let mut st = lock.lock().unwrap();
        st.deadline = None;
        if let Some((cpu, at)) = self.since.take() {
            let used = self.cpu.now().saturating_sub(cpu);
            self.cpu_left.set(self.cpu_left.get().saturating_sub(used));
            self.elapsed_left.set(self.elapsed_left.get().saturating_sub(at.elapsed()));
        }
    }
}

struct StopFlags {
    oom: Arc<AtomicBool>,
    timed_out: Arc<AtomicBool>,
}

impl StopFlags {
    fn stopped(&self) -> bool {
        self.oom.load(Ordering::SeqCst) || self.timed_out.load(Ordering::SeqCst)
    }

    fn caught(&self, tc: &mut v8::PinnedRef<'_, v8::TryCatch<v8::HandleScope>>) -> String {
        if self.oom.load(Ordering::SeqCst) {
            return "The function used too much memory".to_string();
        }
        if self.timed_out.load(Ordering::SeqCst) || tc.has_terminated() {
            tc.cancel_terminate_execution();
            return "The function ran too long".to_string();
        }
        let Some(exception) = tc.exception() else {
            return "The function failed".to_string();
        };
        let text = exception.to_rust_string_lossy(tc);
        match tc.message() {
            Some(message)
                if message
                    .get_script_resource_name(tc)
                    .is_some_and(|name| name.to_rust_string_lossy(tc) == "functions.js") =>
            {
                let line = message.get_line_number(tc).unwrap_or(0);
                format!("{text} (line {line})")
            }
            _ => text,
        }
    }
}

struct WorkerIsolate {
    /// A context no code but `runtime.js` has run in, for the next call.
    next_context: Option<v8::Global<v8::Context>>,
    isolate: v8::OwnedIsolate,
    /// The only tenant whose code may run here, set by its first job. `None`: nothing ran yet.
    tenant_id: Option<String>,
    flags: StopFlags,
    clock: Clock,
    watchdog: Arc<(Mutex<WatchdogState>, Condvar)>,
    watchdog_thread: Option<thread::JoinHandle<()>>,
    guard_ptr: *mut HeapGuard,
}

/// A V8 startup snapshot whose default context has run `runtime.js`. Every `v8::Context::new` in
/// an isolate made from it is a separate copy of that context. It holds no tenant's code or data.
///
/// V8 shares one read-only heap between all isolates of a process, from the snapshot of the first.
/// So make it while no isolate lives, and make all later isolates from it: others crash.
fn runtime_snapshot() -> &'static [u8] {
    static SNAPSHOT: OnceLock<Vec<u8>> = OnceLock::new();
    SNAPSHOT.get_or_init(|| {
        let mut creator = v8::Isolate::snapshot_creator(None, None);
        {
            v8::scope!(let scope, &mut creator);
            let context = v8::Context::new(scope, Default::default());
            let scope = &mut v8::ContextScope::new(scope, context);
            let code = v8::String::new(scope, RUNTIME).unwrap();
            // Compiled whole and kept, so a new isolate needn't compile what a call uses of it.
            v8::script_compiler::compile(
                scope,
                &mut v8::script_compiler::Source::new(code, None),
                v8::script_compiler::CompileOptions::EagerCompile,
                v8::script_compiler::NoCacheReason::NoReason,
            )
            .and_then(|script| script.run(scope))
            .expect("runtime.js runs");
            scope.set_default_context(context);
        }
        creator
            .create_blob(v8::FunctionCodeHandling::Keep)
            .expect("runtime.js can be in a snapshot")
            .to_vec()
    })
}

impl WorkerIsolate {
    fn new(tenant_id: Option<String>) -> Self {
        let params = buffer_limit(v8::CreateParams::default())
            .snapshot_blob(v8::StartupData::from(runtime_snapshot()))
            .heap_limits(0, HEAP_LIMIT);
        let mut isolate = v8::Isolate::new(params);
        let oom = Arc::new(AtomicBool::new(false));
        let timed_out = Arc::new(AtomicBool::new(false));
        let watchdog = Arc::new((
            Mutex::new(WatchdogState {
                deadline: None,
                stopped: false,
            }),
            Condvar::new(),
        ));

        let guard = Box::new(HeapGuard {
            handle: isolate.thread_safe_handle(),
            oom: oom.clone(),
            extended: AtomicBool::new(false),
            counting: AtomicBool::new(false),
        });
        let guard_ptr = Box::into_raw(guard);
        isolate.add_near_heap_limit_callback(near_heap_limit, guard_ptr as *mut c_void);
        isolate.add_gc_epilogue_callback(
            after_collection,
            guard_ptr as *mut c_void,
            v8::GCType::kGCTypeMarkSweepCompact,
        );

        // The watchdog reads it only while this isolate, and so this thread, lives.
        let cpu = ThreadCpuClock::of_this_thread();
        let w_sync = watchdog.clone();
        let w_timed_out = timed_out.clone();
        let w_handle = isolate.thread_safe_handle();
        let watchdog_thread = thread::spawn(move || {
            let (lock, cvar) = &*w_sync;
            let mut st = lock.lock().unwrap();
            loop {
                if st.stopped {
                    return;
                }
                match st.deadline {
                    None => {
                        st = cvar.wait(st).unwrap();
                    }
                    Some(deadline) => match deadline.left(&cpu) {
                        None => {
                            st.deadline = None;
                            w_timed_out.store(true, Ordering::SeqCst);
                            w_handle.terminate_execution();
                        }
                        Some(left) => {
                            let left = left.max(WATCHDOG_MIN_SLEEP);
                            st = cvar.wait_timeout(st, left).unwrap().0;
                        }
                    },
                }
            }
        });

        Self {
            next_context: None,
            isolate,
            tenant_id,
            clock: Clock::new(watchdog.clone(), timed_out.clone(), cpu),
            flags: StopFlags { oom, timed_out },
            watchdog,
            watchdog_thread: Some(watchdog_thread),
            guard_ptr,
        }
    }

    /// Gives memory of dropped isolates back to the system. V8 keeps it for the next isolates, and
    /// a runner that is idle would keep it for good. Collects garbage, so only for an unused one.
    fn release_pooled_memory(&mut self) {
        self.isolate
            .memory_pressure_notification(v8::MemoryPressureLevel::Critical);
        self.isolate
            .memory_pressure_notification(v8::MemoryPressureLevel::None);
    }

    /// Makes the next call's context ahead of it.
    fn prepare_context(&mut self) {
        if self.next_context.is_none() {
            v8::scope!(let scope, &mut self.isolate);
            let context = v8::Context::new(scope, Default::default());
            self.next_context = Some(v8::Global::new(scope, context));
        }
    }
}

/// The context prepared for this call, else a new one. Each is used for one call only.
fn call_context<'s>(
    scope: &mut v8::PinnedRef<'s, v8::HandleScope<'_, ()>>,
    prepared: Option<v8::Global<v8::Context>>,
) -> v8::Local<'s, v8::Context> {
    match prepared {
        Some(context) => v8::Local::new(scope, context),
        None => v8::Context::new(scope, Default::default()),
    }
}

impl Drop for WorkerIsolate {
    fn drop(&mut self) {
        {
            let (lock, cvar) = &*self.watchdog;
            let mut st = lock.lock().unwrap();
            st.stopped = true;
            st.deadline = None;
            cvar.notify_one();
        }
        if let Some(handle) = self.watchdog_thread.take() {
            let _ = handle.join();
        }
        self.isolate
            .remove_near_heap_limit_callback(near_heap_limit, HEAP_LIMIT);
        self.isolate
            .remove_gc_epilogue_callback(after_collection, self.guard_ptr as *mut c_void);
        unsafe {
            drop(Box::from_raw(self.guard_ptr));
        }
    }
}

/// Lets the isolate's `ArrayBuffer`s have `BUFFER_LIMIT` bytes together. When one doesn't fit, V8
/// collects garbage and tries again, and then calls `near_heap_limit`, which stops the function.
fn buffer_limit(params: v8::CreateParams) -> v8::CreateParams {
    static VTABLE: v8::RustAllocatorVtable<AtomicUsize> = v8::RustAllocatorVtable {
        allocate: allocate_buffer,
        // Also zeroed: what other tenants left in the memory must never show.
        allocate_uninitialized: allocate_buffer,
        free: free_buffer,
        drop: drop_buffer_count,
    };
    let used = Arc::into_raw(Arc::new(AtomicUsize::new(0)));
    // SAFETY: the functions of `VTABLE` take this very pointer, and the last frees it.
    params.array_buffer_allocator(unsafe { v8::new_rust_allocator(used, &VTABLE) })
}

fn buffer_layout(len: usize) -> Option<Layout> {
    Layout::from_size_align(len.max(1), 16).ok()
}

unsafe extern "C" fn allocate_buffer(used: &AtomicUsize, len: usize) -> *mut c_void {
    let fits = |used: usize| used.checked_add(len).filter(|&total| total <= BUFFER_LIMIT);
    let Some(layout) = buffer_layout(len) else { return std::ptr::null_mut() };
    if used.try_update(Ordering::Relaxed, Ordering::Relaxed, fits).is_err() {
        return std::ptr::null_mut();
    }
    let data = unsafe { alloc::alloc_zeroed(layout) };
    if data.is_null() {
        used.fetch_sub(len, Ordering::Relaxed);
    }
    data.cast()
}

/// V8 also calls this on its own threads.
unsafe extern "C" fn free_buffer(used: &AtomicUsize, data: *mut c_void, len: usize) {
    if let Some(layout) = buffer_layout(len).filter(|_| !data.is_null()) {
        unsafe { alloc::dealloc(data.cast(), layout) };
        used.fetch_sub(len, Ordering::Relaxed);
    }
}

unsafe extern "C" fn drop_buffer_count(used: *const AtomicUsize) {
    drop(unsafe { Arc::from_raw(used) });
}

extern "C" fn near_heap_limit(data: *mut c_void, current: usize, _initial: usize) -> usize {
    let guard = unsafe { &*(data as *const HeapGuard) };
    guard.stop();
    // Grant bounded headroom once so V8 can unwind cleanly without unbounded doubling.
    if !guard.extended.swap(true, Ordering::SeqCst) {
        current.saturating_add(HEAP_OOM_HEADROOM)
    } else {
        current
    }
}

/// V8 collects garbage when memory outside the heap grows. If `ArrayBuffer`s are then still over
/// `BUFFER_LIMIT` (resizable ones don't use `allocate_buffer`), this stops the function. If all of
/// it is, with `WebAssembly.Memory`, that is counted again a moment later: unused ones aren't freed yet.
unsafe extern "C" fn after_collection(
    isolate: v8::UnsafeRawIsolatePtr,
    _type: v8::GCType,
    _flags: v8::GCCallbackFlags,
    data: *mut c_void,
) {
    let guard = unsafe { &*(data as *const HeapGuard) };
    let mut isolate = unsafe { v8::Isolate::from_raw_isolate_ptr(isolate) };
    if isolate.get_heap_statistics().external_memory() > BUFFER_LIMIT {
        guard.stop();
    } else if outside_heap(&mut isolate) > BUFFER_LIMIT
        && !guard.counting.swap(true, Ordering::SeqCst)
    {
        guard.handle.request_interrupt(count_outside_heap, data);
    }
}

/// Stops the function if what it still uses outside the heap is over `BUFFER_LIMIT`.
unsafe extern "C" fn count_outside_heap(isolate: v8::UnsafeRawIsolatePtr, data: *mut c_void) {
    let guard = unsafe { &*(data as *const HeapGuard) };
    let mut isolate = unsafe { v8::Isolate::from_raw_isolate_ptr(isolate) };
    isolate.low_memory_notification();
    if outside_heap(&mut isolate) > BUFFER_LIMIT {
        guard.stop();
    }
    guard.counting.store(false, Ordering::SeqCst);
}

/// All memory outside the heap that V8 counts. Its heap statistics have only that of `ArrayBuffer`s.
fn outside_heap(isolate: &mut v8::Isolate) -> usize {
    isolate.adjust_amount_of_external_allocated_memory(0) as usize
}

fn sha256_hex(input: &str) -> String {
    let mut hasher = Sha256::new();
    hasher.update(input.as_bytes());
    let bytes = hasher.finalize();
    let mut out = String::with_capacity(64);
    for b in bytes {
        use std::fmt::Write as _;
        let _ = write!(&mut out, "{b:02x}");
    }
    out
}

fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (x, y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

fn resolve_bundle(
    job: &Job,
    cache: &Arc<Mutex<BundleCache>>,
) -> Result<(String, CachedBundle), String> {
    let hash = job.message["hash"]
        .as_str()
        .filter(|s| s.len() == 64)
        .ok_or("Missing bundle hash")?
        .to_string();

    if let Some(hit) = cache.lock().unwrap().get(&hash) {
        return Ok((hash, hit));
    }

    // Cache miss: pull the bundle source once from the backend over the same multiplexed connection.
    job.outbound
        .send(json!({"id": job.call_id, "type": "need_bundle", "hash": hash}))
        .map_err(|_| "The backend went away".to_string())?;

    let reply = job
        .inbound
        .recv()
        .map_err(|_| "The backend went away".to_string())?;

    if reply["type"] == "error" {
        return Err(reply["message"]
            .as_str()
            .unwrap_or("Failed to fetch bundle")
            .to_string());
    }
    if reply["type"] != "bundle" {
        return Err("Expected bundle response".to_string());
    }
    let source = reply["source"]
        .as_str()
        .ok_or("Missing source in bundle response")?;
    let actual_hash = sha256_hex(source);
    if actual_hash != hash {
        return Err("Bundle hash mismatch".to_string());
    }

    let bundle = CachedBundle {
        source: Arc::new(source.to_string()),
        code_cache: None,
    };
    cache.lock().unwrap().put(hash.clone(), bundle.clone());
    Ok((hash, bundle))
}

fn worker_loop(queue: Arc<JobQueue>, cache: Arc<Mutex<BundleCache>>, max_idle: Duration) {
    let mut current: Option<WorkerIsolate> = None;
    let mut finished = false;

    loop {
        let preferred = current.as_ref().and_then(|w| w.tenant_id.as_deref());
        let handed = queue.wait(preferred, finished);
        let job = handed.try_recv().unwrap_or_else(|_| {
            // A job that comes meanwhile waits no longer than if it had to make these itself.
            current
                .get_or_insert_with(|| WorkerIsolate::new(None))
                .prepare_context();
            if current.as_ref().is_some_and(|w| w.tenant_id.is_some()) {
                if let Ok(job) = handed.recv_timeout(max_idle) {
                    return job;
                }
                if queue.forget_tenant() {
                    drop(current.take());
                    let worker = current.insert(WorkerIsolate::new(None));
                    worker.release_pooled_memory();
                    worker.prepare_context();
                }
            }
            handed.recv().expect("the queue outlives its workers")
        });
        finished = true;
        let tenant_id = job.message["tenantId"]
            .as_str()
            .filter(|s| !s.is_empty())
            .map(|s| s.to_string());

        let needs_fresh = match &current {
            None => true,
            Some(w) => {
                w.flags.stopped() || (w.tenant_id.is_some() && w.tenant_id != tenant_id)
            }
        };
        if needs_fresh {
            // IMPORTANT: drop the previous OwnedIsolate before constructing a new one on this
            // thread so V8's per-thread isolate enter/exit stack stays strictly LIFO.
            drop(current.take());
            current = Some(WorkerIsolate::new(None));
        }

        let worker = current.as_mut().unwrap();
        worker.tenant_id = tenant_id.clone();
        let reply = match job.message["type"].as_str() {
            Some("analyze") => execute_analyze(worker, &job, &cache),
            Some("run") => execute_run(worker, &job, &cache),
            _ => Err("Unknown message".to_string()),
        };

        let mut payload = match reply {
            Ok(val) => val,
            Err(message) => json!({"type": "error", "message": message}),
        };
        if let Some(obj) = payload.as_object_mut() {
            obj.insert("id".to_string(), json!(job.call_id));
        }
        let _ = job.outbound.send(payload);
        job.inflight.lock().unwrap().remove(&job.call_id);

        // Never reuse an isolate that hit OOM, hit a CPU timeout (even on the success edge),
        // or ran an unscoped (no-tenant) job.
        if tenant_id.is_none()
            || worker.flags.stopped()
            || worker.isolate.is_execution_terminating()
        {
            worker.isolate.cancel_terminate_execution();
            current = None;
        }
    }
}

fn execute_analyze(
    worker: &mut WorkerIsolate,
    job: &Job,
    cache: &Arc<Mutex<BundleCache>>,
) -> Result<Value, String> {
    let (hash, bundle) = resolve_bundle(job, cache)?;

    let mut new_code_cache: Option<Arc<Vec<u8>>> = None;
    let result = {
        let flags = &worker.flags;
        let clock = &worker.clock;
        let prepared = worker.next_context.take();
        v8::scope!(let scope, &mut worker.isolate);
        let context = call_context(scope, prepared);
        let scope = &mut v8::ContextScope::new(scope, context);
        v8::tc_scope!(let tc, scope);

        clock.reset();
        clock.start();
        let loaded = load_module(flags, tc, &bundle, None, &mut new_code_cache);
        let analyzed = loaded.and_then(|()| call_global(flags, tc, "__analyze", &[]));
        clock.stop();
        analyzed
    };

    if let Some(bytes) = new_code_cache {
        cache.lock().unwrap().update_code_cache(&hash, bytes);
    }

    let functions: Value = serde_json::from_str(&result?).map_err(|e| e.to_string())?;
    Ok(json!({"type": "analyzed", "functions": functions}))
}

fn execute_run(
    worker: &mut WorkerIsolate,
    job: &Job,
    cache: &Arc<Mutex<BundleCache>>,
) -> Result<Value, String> {
    let (hash, bundle) = resolve_bundle(job, cache)?;
    let message = &job.message;
    let name = message["name"].as_str().ok_or("No function")?;
    let kind = message["kind"].as_str().ok_or("No kind")?;
    let args = serde_json::to_string(&message["args"]).map_err(|e| e.to_string())?;
    let auth = serde_json::to_string(&message["auth"]).map_err(|e| e.to_string())?;
    let allowed = if message["allowedVisibilities"].is_array() {
        serde_json::to_string(&message["allowedVisibilities"]).map_err(|e| e.to_string())?
    } else {
        "[\"public\",\"app\",\"internal\"]".to_string()
    };
    let now = message["now"].as_f64().unwrap_or(0.0);
    let seed = message["seed"].as_f64().unwrap_or(1.0);

    let mut new_code_cache: Option<Arc<Vec<u8>>> = None;
    let outcome = {
        let flags = &worker.flags;
        let clock = &worker.clock;
        let prepared = worker.next_context.take();
        v8::scope!(let scope, &mut worker.isolate);
        let context = call_context(scope, prepared);
        let scope = &mut v8::ContextScope::new(scope, context);
        v8::tc_scope!(let tc, scope);

        clock.reset_with(if kind == "action" { ACTION_COMPUTE_LIMIT } else { COMPUTE_LIMIT });
        clock.start();

        let started = load_module(flags, tc, &bundle, Some((now, seed)), &mut new_code_cache)
            .and_then(|()| {
                let arguments = [
                    Arg::Str(name),
                    Arg::Str(&args),
                    Arg::Str(kind),
                    Arg::Str(&auth),
                    Arg::Str(&allowed),
                ];
                call_global(flags, tc, "__start", &arguments).map(|_| ())
            });

        if let Err(error) = started {
            clock.stop();
            Err(error)
        } else {
            let mut made = 0;
            loop {
                tc.perform_microtask_checkpoint();
                if flags.stopped() {
                    clock.stop();
                    break Err(flags.caught(tc));
                }
                let polled = call_global(flags, tc, "__poll", &[]);
                clock.stop();
                let polled_str = match polled {
                    Ok(s) => s,
                    Err(err) => break Err(err),
                };
                let polled: Value = match serde_json::from_str(&polled_str) {
                    Ok(v) => v,
                    Err(e) => break Err(e.to_string()),
                };

                if let Some(done) = polled.get("done") {
                    break match done.get("error") {
                        Some(error) => {
                            Err(error.as_str().unwrap_or("The function failed").to_string())
                        }
                        None => Ok(json!({
                            "type": "done",
                            "result": done["ok"],
                            "used": done["used"]
                        })),
                    };
                }

                let calls = &polled["calls"];
                let count = calls.as_array().map_or(0, |calls| calls.len());
                if count == 0 {
                    break Err("The function returned a promise that never settled".to_string());
                }
                made += calls.as_array().map_or(0, |calls| {
                    calls
                        .iter()
                        .filter(|call| matches!(call["op"].as_str(), Some("get" | "query")))
                        .count()
                });
                if made > MAX_READS {
                    break Err(format!(
                        "The function read more than {MAX_READS} times: read ranges of an index (withIndex) instead of rows one by one"
                    ));
                }

                if job
                    .outbound
                    .send(json!({"id": job.call_id, "type": "calls", "calls": calls}))
                    .is_err()
                {
                    break Err("The backend went away".to_string());
                }

                let reply = match job.inbound.recv() {
                    Ok(msg) => msg,
                    Err(_) => break Err("The backend went away".to_string()),
                };
                if reply["type"] != "results" {
                    break Err("Expected results".to_string());
                }
                let results = match serde_json::to_string(&reply["results"]) {
                    Ok(s) => s,
                    Err(e) => break Err(e.to_string()),
                };

                clock.start();
                if let Err(error) = call_global(flags, tc, "__resolve", &[Arg::Str(&results)]) {
                    clock.stop();
                    break Err(error);
                }
            }
        }
    };

    if let Some(bytes) = new_code_cache {
        cache.lock().unwrap().update_code_cache(&hash, bytes);
    }

    outcome
}

fn load_module(
    flags: &StopFlags,
    tc: &mut v8::PinnedRef<'_, v8::TryCatch<v8::HandleScope>>,
    bundle: &CachedBundle,
    clock: Option<(f64, f64)>,
    out_code_cache: &mut Option<Arc<Vec<u8>>>,
) -> Result<(), String> {
    call_global(flags, tc, "__removeSharedArrayBuffer", &[])?;
    if let Some((now, seed)) = clock {
        call_global(flags, tc, "__fixClock", &[Arg::Num(now), Arg::Num(seed)])?;
    }

    let code = v8::String::new(tc, bundle.source.as_str()).ok_or("The module is too large")?;
    let name = v8::String::new(tc, "functions.js").unwrap();
    let origin = v8::ScriptOrigin::new(
        tc,
        name.into(),
        0,
        0,
        false,
        0,
        None,
        false,
        false,
        true,
        None,
    );

    let (module, produce_cache) = if let Some(cached_bytes) = &bundle.code_cache {
        let cached_data = v8::script_compiler::CachedData::new(cached_bytes.as_slice());
        let mut src = v8::script_compiler::Source::new_with_cached_data(
            code,
            Some(&origin),
            cached_data,
        );
        let m = v8::script_compiler::compile_module2(
            tc,
            &mut src,
            v8::script_compiler::CompileOptions::ConsumeCodeCache,
            v8::script_compiler::NoCacheReason::NoReason,
        )
        .ok_or_else(|| flags.caught(tc))?;
        let rejected = src
            .get_cached_data()
            .is_some_and(|cd| cd.rejected());
        (m, rejected)
    } else {
        let mut src = v8::script_compiler::Source::new(code, Some(&origin));
        let m = v8::script_compiler::compile_module(tc, &mut src)
            .ok_or_else(|| flags.caught(tc))?;
        (m, true)
    };

    if produce_cache {
        let unbound = module.get_unbound_module_script(tc);
        if let Some(cd) = unbound.create_code_cache() {
            *out_code_cache = Some(Arc::new(cd.to_vec()));
        }
    }

    module
        .instantiate_module(tc, no_imports)
        .ok_or_else(|| flags.caught(tc))?;
    let evaluated = module.evaluate(tc).ok_or_else(|| flags.caught(tc))?;
    tc.perform_microtask_checkpoint();
    if let Ok(promise) = v8::Local::<v8::Promise>::try_from(evaluated)
        && promise.state() == v8::PromiseState::Rejected
    {
        let reason = promise.result(tc);
        return Err(reason.to_rust_string_lossy(tc));
    }

    let namespace = module.get_module_namespace();
    let global = tc.get_current_context().global(tc);
    let key = v8::String::new(tc, "__exports").unwrap();
    global
        .set(tc, key.into(), namespace)
        .ok_or_else(|| flags.caught(tc))?;
    Ok(())
}

fn no_imports<'s>(
    context: v8::Local<'s, v8::Context>,
    _specifier: v8::Local<'s, v8::String>,
    _import_attributes: v8::Local<'s, v8::FixedArray>,
    _referrer: v8::Local<'s, v8::Module>,
) -> Option<v8::Local<'s, v8::Module>> {
    v8::callback_scope!(unsafe scope, context);
    let message = v8::String::new(
        scope,
        "Functions can't import: publicQuery, appQuery, internalQuery, publicMutation, appMutation, internalMutation, publicAction, appAction, internalAction, fetch, and v are globals",
    )
    .unwrap();
    let error = v8::Exception::error(scope, message);
    scope.throw_exception(error);
    None
}

enum Arg<'a> {
    Str(&'a str),
    Num(f64),
}

fn call_global(
    flags: &StopFlags,
    tc: &mut v8::PinnedRef<'_, v8::TryCatch<v8::HandleScope>>,
    name: &str,
    arguments: &[Arg],
) -> Result<String, String> {
    let global = tc.get_current_context().global(tc);
    let key = v8::String::new(tc, name).unwrap();
    let function = global
        .get(tc, key.into())
        .ok_or_else(|| flags.caught(tc))?;
    let function =
        v8::Local::<v8::Function>::try_from(function).map_err(|_| format!("No {name}"))?;
    let arguments: Vec<v8::Local<v8::Value>> = arguments
        .iter()
        .map(|argument| match argument {
            Arg::Str(text) => v8::String::new(tc, text).unwrap().into(),
            Arg::Num(number) => v8::Number::new(tc, *number).into(),
        })
        .collect();
    let result = function
        .call(tc, global.into(), &arguments)
        .ok_or_else(|| flags.caught(tc))?;
    Ok(result.to_rust_string_lossy(tc))
}

trait TimeoutSocket: Read + Send + 'static {
    fn set_preauth_timeout(&self, timeout: Option<Duration>) -> io::Result<()>;
}

impl TimeoutSocket for TcpStream {
    fn set_preauth_timeout(&self, timeout: Option<Duration>) -> io::Result<()> {
        self.set_read_timeout(timeout)
    }
}

#[cfg(unix)]
impl TimeoutSocket for UnixStream {
    fn set_preauth_timeout(&self, timeout: Option<Duration>) -> io::Result<()> {
        self.set_read_timeout(timeout)
    }
}

struct ConnGuard(Arc<AtomicUsize>);

impl Drop for ConnGuard {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::SeqCst);
    }
}

fn try_acquire_conn(active: &Arc<AtomicUsize>, max: usize) -> Option<ConnGuard> {
    let mut current = active.load(Ordering::SeqCst);
    loop {
        if current >= max {
            return None;
        }
        match active.compare_exchange(current, current + 1, Ordering::SeqCst, Ordering::SeqCst) {
            Ok(_) => return Some(ConnGuard(active.clone())),
            Err(actual) => current = actual,
        }
    }
}

fn handle_connection<R: TimeoutSocket, W: Write + Send + 'static>(
    mut reader: R,
    mut writer: W,
    workers: usize,
    expected_token: Option<String>,
    queue: Arc<JobQueue>,
    _conn_guard: ConnGuard,
) {
    let mut authed = false;
    let _ = reader.set_preauth_timeout(Some(PREAUTH_TIMEOUT));
    let (out_tx, out_rx) = mpsc::channel::<Value>();
    let inflight: Arc<Mutex<HashMap<u64, mpsc::Sender<Value>>>> =
        Arc::new(Mutex::new(HashMap::new()));

    let writer_handle = thread::spawn(move || {
        while let Ok(msg) = out_rx.recv() {
            if write_message(&mut writer, &msg).is_err() {
                break;
            }
        }
    });

    while let Some(message) =
        read_message(&mut reader, if authed { MAX_MESSAGE } else { MAX_PREAUTH_MESSAGE })
    {
        let msg_type = message["type"].as_str().unwrap_or("");

        if msg_type == "hello" {
            let ok = match &expected_token {
                None => true,
                Some(secret) => message["token"]
                    .as_str()
                    .is_some_and(|given| constant_time_eq(given.as_bytes(), secret.as_bytes())),
            };
            if ok {
                authed = true;
                let _ = reader.set_preauth_timeout(None);
                let _ = out_tx.send(json!({
                    "type": "hello_ok",
                    "workers": workers,
                    "version": 2
                }));
            } else {
                let _ = out_tx.send(json!({"type": "error", "message": "unauthorized"}));
                break;
            }
            continue;
        }

        if !authed {
            let _ = out_tx.send(json!({"type": "error", "message": "unauthorized"}));
            break;
        }

        match msg_type {
            "ping" => {
                let _ = out_tx.send(json!({"type": "pong"}));
            }
            "analyze" | "run" => {
                let Some(call_id) = message["id"].as_u64() else {
                    let _ = out_tx.send(json!({"type": "error", "message": "missing call id"}));
                    continue;
                };
                let (in_tx, in_rx) = mpsc::channel::<Value>();
                inflight.lock().unwrap().insert(call_id, in_tx);
                queue.push(Job {
                    call_id,
                    message,
                    enqueued_at: Instant::now(),
                    outbound: out_tx.clone(),
                    inbound: in_rx,
                    inflight: inflight.clone(),
                });
            }
            "results" | "bundle" | "error" => {
                if let Some(call_id) = message["id"].as_u64() {
                    let tx = inflight.lock().unwrap().get(&call_id).cloned();
                    if let Some(tx) = tx {
                        let _ = tx.send(message);
                    }
                }
            }
            "abort" => {
                if let Some(call_id) = message["id"].as_u64() {
                    inflight.lock().unwrap().remove(&call_id);
                }
            }
            _ => {
                let _ = out_tx.send(json!({"type": "error", "message": "unknown message type"}));
            }
        }
    }

    // Connection closed: drop all pending inbound senders so waiting workers unblock immediately.
    inflight.lock().unwrap().clear();
    drop(out_tx);
    let _ = writer_handle.join();
}

fn read_message(input: &mut impl Read, max_len: usize) -> Option<Value> {
    let mut length = [0u8; 4];
    input.read_exact(&mut length).ok()?;
    let length = u32::from_be_bytes(length) as usize;
    if length == 0 || length > max_len {
        return None;
    }
    let mut body = vec![0u8; length];
    input.read_exact(&mut body).ok()?;
    serde_json::from_slice(&body).ok()
}

fn write_message(output: &mut impl Write, message: &Value) -> io::Result<()> {
    let body = serde_json::to_vec(message)?;
    output.write_all(&(body.len() as u32).to_be_bytes())?;
    output.write_all(&body)?;
    output.flush()
}

fn serve_tcp(addr: &str, cfg: &Config, queue: Arc<JobQueue>) -> io::Result<()> {
    let listener = TcpListener::bind(addr)?;
    let local_addr = listener.local_addr()?;
    if !local_addr.ip().is_loopback() && cfg.token.is_none() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "--token / FUNCTION_RUNNER_TOKEN is required when listening on a non-loopback TCP address",
        ));
    }
    eprintln!(
        "function-runner listening on tcp://{local_addr} (workers={}, isolates={}, cache={}, max_conns={})",
        cfg.workers, cfg.isolates, cfg.cache_entries, cfg.max_connections
    );
    let active_conns = Arc::new(AtomicUsize::new(0));
    for stream in listener.incoming() {
        let Ok(stream) = stream else { continue };
        let Some(guard) = try_acquire_conn(&active_conns, cfg.max_connections) else {
            drop(stream);
            continue;
        };
        let _ = stream.set_nodelay(true);
        let Ok(writer) = stream.try_clone() else { continue };
        let q = queue.clone();
        let tok = cfg.token.clone();
        let workers = cfg.workers;
        thread::spawn(move || handle_connection(stream, writer, workers, tok, q, guard));
    }
    Ok(())
}

#[cfg(unix)]
fn serve_unix(path_str: &str, cfg: &Config, queue: Arc<JobQueue>) -> io::Result<()> {
    let sock_path = Path::new(path_str);
    let parent = sock_path.parent().unwrap_or_else(|| Path::new("."));
    std::fs::create_dir_all(parent)?;

    // Bind inside a private 0700 staging directory, set 0600 on the socket inode, then atomically
    // rename onto `sock_path` so the socket is never exposed with broader default permissions.
    let stage_dir = parent.join(format!(".runner-bind-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&stage_dir);
    std::fs::create_dir(&stage_dir)?;
    std::fs::set_permissions(&stage_dir, std::fs::Permissions::from_mode(0o700))?;
    let staged_sock = stage_dir.join("sock");

    let listener = UnixListener::bind(&staged_sock)?;
    std::fs::set_permissions(&staged_sock, std::fs::Permissions::from_mode(0o600))?;
    if sock_path.exists() {
        let _ = std::fs::remove_file(sock_path);
    }
    std::fs::rename(&staged_sock, sock_path)?;
    let _ = std::fs::remove_dir(&stage_dir);

    eprintln!(
        "function-runner listening on unix://{path_str} (workers={}, isolates={}, cache={}, max_conns={})",
        cfg.workers, cfg.isolates, cfg.cache_entries, cfg.max_connections
    );
    let active_conns = Arc::new(AtomicUsize::new(0));
    for stream in listener.incoming() {
        let Ok(stream) = stream else { continue };
        let Some(guard) = try_acquire_conn(&active_conns, cfg.max_connections) else {
            drop(stream);
            continue;
        };
        let Ok(writer) = stream.try_clone() else { continue };
        let q = queue.clone();
        let tok = cfg.token.clone();
        let workers = cfg.workers;
        thread::spawn(move || handle_connection(stream, writer, workers, tok, q, guard));
    }
    Ok(())
}

fn main() {
    let cfg = parse_config();
    if cfg.exit_on_stdin_eof {
        thread::spawn(|| {
            let mut buf = [0u8; 64];
            let mut stdin = io::stdin();
            loop {
                match stdin.read(&mut buf) {
                    Ok(0) | Err(_) => std::process::exit(0),
                    Ok(_) => continue,
                }
            }
        });
    }
    // Its loop unrolling can also remove the interrupt check of an endless loop around a short one
    // (`for (;;) new Array(1000)`), and then neither the compute nor the memory limit stops it.
    v8::V8::set_flags_from_string("--no-turboshaft-loop-unrolling");
    // Frees unused buffers before a garbage collection ends, not some time after on another thread:
    // a function with room under `BUFFER_LIMIT` could be stopped before they are gone.
    v8::V8::set_flags_from_string("--no-concurrent-array-buffer-sweeping");
    // Of 64 KiB, for each `WebAssembly.Memory`: `BUFFER_LIMIT`, before anything is allocated.
    let pages = BUFFER_LIMIT / (64 * 1024);
    v8::V8::set_flags_from_string(&format!("--wasm-max-mem-pages={pages}"));
    let platform = v8::new_default_platform(0, false).make_shared();
    v8::V8::initialize_platform(platform);
    v8::V8::initialize();
    // Before the workers start, and before the runner listens.
    runtime_snapshot();

    let queue = Arc::new(JobQueue::new(cfg.workers));
    let cache = Arc::new(Mutex::new(BundleCache::new(cfg.cache_entries)));

    for _ in 0..cfg.isolates {
        let q = queue.clone();
        let c = cache.clone();
        let max_idle = cfg.isolate_max_idle;
        thread::spawn(move || worker_loop(q, c, max_idle));
    }

    let result = if let Some(path) = cfg.listen.strip_prefix("unix://") {
        #[cfg(unix)]
        {
            serve_unix(path, &cfg, queue)
        }
        #[cfg(not(unix))]
        {
            Err(io::Error::new(
                io::ErrorKind::Unsupported,
                "unix sockets are not supported on this platform",
            ))
        }
    } else {
        let addr = cfg
            .listen
            .strip_prefix("tcp://")
            .unwrap_or(&cfg.listen);
        serve_tcp(addr, &cfg, queue)
    };

    if let Err(err) = result {
        eprintln!("function-runner error: {err}");
        std::process::exit(1);
    }
}

#[cfg(test)]
mod tests;
