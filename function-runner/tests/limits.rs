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
            "const b = new ArrayBuffer(0, { maxByteLength: 2 ** 30 }); b.resize(2 ** 30); return new Uint8Array(b).fill(1).length;",
            "const all = []; for (;;) all.push(new Uint8Array(new ArrayBuffer(1e7, { maxByteLength: 1e7 })).fill(1));",
            "try { new Uint8Array(1e9); } catch {} return 1;",
        ],
    );
}

#[test]
fn webassembly_memory_is_limited() {
    each_fails_alone(
        TOO_MUCH_MEMORY,
        &[
            "const all = []; for (;;) all.push(new WebAssembly.Memory({ initial: 1 }));",
            "const all = []; for (;;) all.push(new WebAssembly.Memory({ initial: 160 }));",
            "const all = []; for (;;) all.push(new WebAssembly.Memory({ initial: 1000 }));",
            "const all = []; for (;;) all.push(new WebAssembly.Memory({ initial: 160, maximum: 160, shared: true }));",
            "const all = []; for (;;) { all.push(new WebAssembly.Memory({ initial: 1 })); all.at(-1).grow(300); }",
            // Instances of a module with a memory of 160 pages.
            "const module = new WebAssembly.Module(new Uint8Array([0, 97, 115, 109, 1, 0, 0, 0, 5, 4, 1, 0, 160, 1]));
             const all = []; for (;;) all.push(new WebAssembly.Instance(module));",
        ],
    );
    // More than the limit at once fails before it's allocated.
    let mut runner = Runner::start();
    let one = |pages: u32| format!("return new WebAssembly.Memory({{ initial: {pages} }}).buffer.byteLength;");
    assert!(runner.run(&one(1025)).unwrap_err().contains("could not allocate memory"));
    assert_eq!(runner.run(&one(1000)), Ok(json!(65_536_000)));
}

#[test]
fn endless_webassembly_is_stopped() {
    // (module (func (export "f") (loop (br 0))))
    each_fails_alone(
        TOO_LONG,
        &["new WebAssembly.Instance(new WebAssembly.Module(new Uint8Array([
            0, 97, 115, 109, 1, 0, 0, 0, 1, 4, 1, 96, 0, 0, 3, 2, 1, 0, 7, 5, 1, 1, 102, 0, 0,
            10, 9, 1, 7, 0, 3, 64, 12, 0, 11, 11,
        ]))).exports.f();"],
    );
}

#[test]
fn shared_array_buffers_that_grow_uncounted_cannot_be_made() {
    let mut runner = Runner::start();
    let result = runner.run(
        "const shared = new WebAssembly.Memory({ initial: 1, maximum: 1, shared: true }).buffer;
         return [typeof SharedArrayBuffer, shared.constructor === Object, shared.slice(0, 8).constructor === Object];",
    );
    assert_eq!(result, Ok(json!(["undefined", true, true])));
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
    for make in [
        "new WebAssembly.Memory({ initial: 160 }).buffer",
        "new WebAssembly.Memory({ initial: 480 }).buffer",
        "new ArrayBuffer(1e7, { maxByteLength: 2e7 })",
    ] {
        let result = runner.run(&format!(
            "const use = () => new Uint8Array({make}).fill(1)[0]; let sum = 0; for (let i = 0; i < 30; i++) sum += use(); return sum;"
        ));
        assert_eq!(result, Ok(json!(30)), "{make}");
    }
}

#[test]
fn webassembly_can_be_compiled_with_promises() {
    let mut runner = Runner::start();
    // (module (import "m" "n" (global i32)) (export "n" (global 0)))
    const MODULE: &str = "const bytes = new Uint8Array([0, 97, 115, 109, 1, 0, 0, 0, 2, 8, 1, 1, 109, 1, 110, 3, 127, 0, 7, 5, 1, 1, 110, 3, 0]);
         const imports = { m: { n: 7 } };";
    let result = runner.run(&format!(
        "{MODULE} return (async () => {{
             const {{ module, instance }} = await WebAssembly.instantiate(bytes, imports);
             const again = await WebAssembly.instantiate(await WebAssembly.compile(bytes.buffer), imports);
             return [module instanceof WebAssembly.Module, instance.exports.n.value, again.exports.n.value];
         }})();"
    ));
    assert_eq!(result, Ok(json!([true, 7, 7])));
    // Whatever is wrong rejects the promise instead of throwing.
    let result = runner.run(&format!(
        "{MODULE} return Promise.all([
             WebAssembly.compile(new Uint8Array(8)), WebAssembly.compile(), WebAssembly.instantiate(bytes),
             WebAssembly.instantiate(bytes, {{ m: {{}} }}),
         ].map((promise) => promise.then(() => 'made', (error) => error.name)));"
    ));
    assert_eq!(result, Ok(json!(["CompileError", "TypeError", "TypeError", "LinkError"])));
}

#[test]
fn base64_of_many_bytes_fits_in_the_limit() {
    let mut runner = Runner::start();
    let result = runner.run(
        "const text = String.fromCharCode(...Array(256).keys()).repeat(4e4);
         const encoded = btoa(text);
         return [encoded.length, atob(encoded) === text];",
    );
    assert_eq!(result, Ok(json!([13_653_336, true])));
    let result = runner.run(
        "return ['YQ==', 'YQ', ' Y W\\nI=', '', 'YQ=', 'Y', '=', 'Y-==', '\u{e9}abc'].map((text) => {
             try { return atob(text); } catch (error) { return error.message; }
         });",
    );
    let invalid = "Invalid base64 string";
    assert_eq!(
        result,
        Ok(json!(["a", "a", "ab", "", invalid, invalid, invalid, invalid, invalid]))
    );
}

#[test]
fn text_of_many_bytes_fits_in_the_limit() {
    let mut runner = Runner::start();
    // One to four bytes per character, so that some are cut wherever the text is split.
    let result = runner.run(
        "const text = 'aé€😀'.repeat(6e5);
         const bytes = new TextEncoder().encode(text);
         return [bytes.length, new TextDecoder().decode(bytes) === text];",
    );
    assert_eq!(result, Ok(json!([6_000_000, true])));
}

#[test]
fn invalid_text_is_replaced() {
    let mut runner = Runner::start();
    let result = runner.run(
        "return [
             [0xff, 97], [0xc3, 97], [0xe2, 0x82], [0xe2, 0x82, 97], [0xc0, 0x80], [0xed, 0xa0, 0x80],
             [0xf0, 0x9f, 0x98, 0xc3, 0xa9], [0xf5, 0x80],
         ].map((bytes) => new TextDecoder().decode(new Uint8Array(bytes)));",
    );
    assert_eq!(
        result,
        Ok(json!(["\u{fffd}a", "\u{fffd}a", "\u{fffd}", "\u{fffd}a", "\u{fffd}\u{fffd}",
            "\u{fffd}\u{fffd}\u{fffd}", "\u{fffd}é", "\u{fffd}\u{fffd}"]))
    );
    let result = runner.run("return [...new TextEncoder().encode('\\ud800a\\udc00')];");
    assert_eq!(result, Ok(json!([0xef, 0xbf, 0xbd, 97, 0xef, 0xbf, 0xbd])));
}
