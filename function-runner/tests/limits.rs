//! Runs functions that go over a limit against the real runner. Each must fail alone: V8 ends the
//! whole process when it can't stop a function in time.

use std::io::{BufRead, BufReader, Read, Write};
use std::net::TcpStream;
use std::process::{Child, Command, Stdio};
use std::time::Duration;

use serde_json::{json, Value};
use sha2::{Digest, Sha256};

const TOO_MUCH_MEMORY: &str = "The function used too much memory";
const TOO_LONG: &str = "The function ran too long";

struct Runner {
    process: Child,
    socket: TcpStream,
    calls: u64,
}

impl Runner {
    /// With one worker, so a function that is never stopped also blocks the next call.
    fn start() -> Self {
        let mut process = Command::new(env!("CARGO_BIN_EXE_function-runner"))
            .args(["--listen", "127.0.0.1:0", "--workers", "1"])
            .env_clear()
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        let mut log = BufReader::new(process.stderr.take().unwrap());
        let mut line = String::new();
        log.read_line(&mut line).unwrap();
        // Keep reading, or V8's report of a crash has nowhere to go.
        std::thread::spawn(move || std::io::copy(&mut log, &mut std::io::sink()));
        let address = line.split("tcp://").nth(1).unwrap().split(' ').next().unwrap();
        let socket = TcpStream::connect(address).unwrap();
        socket.set_read_timeout(Some(Duration::from_secs(20))).unwrap();
        let mut runner = Self { process, socket, calls: 0 };
        runner.send(json!({"type": "hello"}));
        assert_eq!(runner.receive()["type"], "hello_ok");
        runner
    }

    fn send(&mut self, message: Value) {
        let body = serde_json::to_vec(&message).unwrap();
        self.socket.write_all(&(body.len() as u32).to_be_bytes()).unwrap();
        self.socket.write_all(&body).unwrap();
    }

    fn receive(&mut self) -> Value {
        let mut length = [0; 4];
        self.socket.read_exact(&mut length).expect("the runner answers");
        let mut body = vec![0; u32::from_be_bytes(length) as usize];
        self.socket.read_exact(&mut body).unwrap();
        serde_json::from_slice(&body).unwrap()
    }

    /// Runs a query with this body: its result, or the error's message.
    fn run(&mut self, body: &str) -> Result<Value, String> {
        let source = format!("export const f = publicQuery(() => {{ {body} }});");
        let hash: String =
            Sha256::digest(&source).iter().map(|byte| format!("{byte:02x}")).collect();
        self.calls += 1;
        let id = self.calls;
        self.send(json!({
            "id": id, "type": "run", "hash": hash, "tenantId": "a", "name": "f", "kind": "query",
            "args": {}, "auth": null, "now": 1, "seed": 1,
        }));
        loop {
            let reply = self.receive();
            match reply["type"].as_str() {
                Some("need_bundle") => {
                    self.send(json!({"id": id, "type": "bundle", "hash": hash, "source": source}));
                }
                Some("done") => return Ok(reply["result"].clone()),
                _ => return Err(reply["message"].as_str().unwrap().to_string()),
            }
        }
    }
}

impl Drop for Runner {
    fn drop(&mut self) {
        let _ = self.process.kill();
        let _ = self.process.wait();
    }
}

/// Each of these fails with `message`, and the same runner then still runs others.
fn each_fails_alone(message: &str, bodies: &[&str]) {
    let mut runner = Runner::start();
    for body in bodies {
        println!("{body}");
        assert_eq!(runner.run(body), Err(message.to_string()), "{body}");
        assert_eq!(runner.run("return 7"), Ok(json!(7)), "after {body}");
    }
}

#[test]
fn endless_loops_around_short_ones_are_stopped() {
    each_fails_alone(
        TOO_LONG,
        &[
            "for (;;);",
            "for (;;) new Array(20).fill(1);",
            "for (;;) new Array(1000).fill(1);",
            "const a = []; for (let i = 0; ; i++) a[i % 10] = new Array(4999).fill(i);",
        ],
    );
}

#[test]
fn collecting_many_small_values_is_stopped() {
    each_fails_alone(
        TOO_MUCH_MEMORY,
        &[
            "const all = []; for (;;) all.push({ a: all.length });",
            "const all = []; for (;;) all.push('x'.repeat(100) + all.length);",
            "const all = []; for (;;) all.push(new Array(20).fill(1));",
            "const all = []; for (;;) all.push(new Array(1000).fill(all.length));",
            "const all = []; for (;;) all.push(new Array(1e5).fill(1));",
            "const all = []; for (;;) { try { for (;;) all.push(new Array(1000).fill(1)); } catch {} }",
        ],
    );
}

#[test]
fn values_larger_than_the_limit_are_stopped() {
    each_fails_alone(
        TOO_MUCH_MEMORY,
        &[
            "const all = []; for (;;) all.push(new Array(3e7).fill(1));",
            "const a = new Array(2 ** 25).fill(1); return [...a, ...a].length;",
            "const a = new Array(3e7).fill(1); return a.map((x) => x + 0.5).length;",
            "let s = 'abc'; for (;;) { s += s; [...s]; }",
        ],
    );
}

#[test]
fn buffers_outside_the_heap_are_limited() {
    each_fails_alone(
        TOO_MUCH_MEMORY,
        &[
            "return new Uint8Array(1e9).length;",
            "const all = []; for (;;) all.push(new Uint8Array(1e6));",
            "const all = []; for (;;) all.push(new Float64Array(1e5).buffer.slice(0));",
            "const all = []; for (;;) all.push(new SharedArrayBuffer(1e6));",
            "try { new Uint8Array(1e9); } catch {} return 1;",
        ],
    );
}

#[test]
fn memory_in_use_counts_not_all_ever_allocated() {
    let mut runner = Runner::start();
    // 300 MB of buffers one after the other, each call on the isolate of the one before.
    for _ in 0..3 {
        let result = runner.run(
            "let sum = 0; for (let i = 0; i < 300; i++) sum += new Uint8Array(1e6).fill(1)[i]; return sum;",
        );
        assert_eq!(result, Ok(json!(300)));
    }
    assert_eq!(runner.run("return new Uint8Array(6e7).length;"), Ok(json!(60_000_000)));
    for _ in 0..5 {
        let result = runner.run("for (let i = 0; i < 20; i++) new Uint8Array(3e7); return 1;");
        assert_eq!(result, Ok(json!(1)));
    }
}
