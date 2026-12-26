//! The loop a host meets: liveness, cancellation, order and the end of input
//! (SPEC §5.3, §5.4), over real pipes.

mod common;

use std::io::{BufRead, BufReader, PipeWriter, Write};
use std::sync::mpsc::{self, Receiver};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use callboard::{Calls, Server, Value, json};
use common::{call, parse, request, scratch, server};

struct Host {
    to_server: Option<PipeWriter>,
    replies: Receiver<Value>,
    served: Option<JoinHandle<std::io::Result<()>>>,
}

impl Host {
    fn launch(server: Server) -> Self {
        let (server_in, to_server) = std::io::pipe().unwrap();
        let (from_server, server_out) = std::io::pipe().unwrap();
        let served = thread::spawn(move || server.serve(server_in, server_out));
        let (found, replies) = mpsc::channel();
        thread::spawn(move || {
            for line in BufReader::new(from_server).lines().map_while(Result::ok) {
                // Nothing but protocol on the output: every line must parse.
                if found.send(parse(&line)).is_err() {
                    break;
                }
            }
        });
        Self {
            to_server: Some(to_server),
            replies,
            served: Some(served),
        }
    }

    fn send(&mut self, line: &str) {
        let pipe = self.to_server.as_mut().unwrap();
        pipe.write_all(line.as_bytes()).unwrap();
        pipe.write_all(b"\n").unwrap();
    }

    fn next(&self) -> Value {
        self.replies
            .recv_timeout(Duration::from_secs(10))
            .expect("a reply within ten seconds")
    }

    fn nothing_for(&self, wait: Duration) -> bool {
        self.replies.recv_timeout(wait).is_err()
    }

    /// Closes input and waits for the server to return.
    fn hang_up(&mut self) -> Duration {
        let started = Instant::now();
        drop(self.to_server.take());
        self.served.take().unwrap().join().unwrap().unwrap();
        started.elapsed()
    }
}

#[test]
fn ping_is_answered_while_a_call_runs() {
    let mut host = Host::launch(server(&scratch("ping")));
    host.send(&call(1, "example_slow", json!({ "ms": 600 })));
    let asked = Instant::now();
    host.send(&request(2, "ping", json!({})));
    let reply = host.next();
    assert_eq!(reply["id"], 2, "the ping overtakes the slow call");
    assert!(
        asked.elapsed() < Duration::from_millis(100),
        "ping took {:?}",
        asked.elapsed()
    );
    assert_eq!(host.next()["id"], 1);
    host.hang_up();
}

#[test]
fn a_cancelled_call_sends_no_reply() {
    let mut host = Host::launch(server(&scratch("cancel")));
    host.send(&call(1, "example_slow", json!({ "ms": 30_000 })));
    thread::sleep(Duration::from_millis(50));
    host.send(&json!({ "jsonrpc": "2.0", "method": "notifications/cancelled", "params": { "requestId": 1 } }).to_string());
    // In turn: the next call is only reached once the cancelled one stopped.
    host.send(&call(2, "example_echo", json!({ "text": "after" })));
    let reply = host.next();
    assert_eq!(reply["id"], 2);
    assert_eq!(reply["result"]["structuredContent"]["text"], "after");
    assert!(host.nothing_for(Duration::from_millis(100)));
    host.hang_up();
}

#[test]
fn calls_in_turn_answer_in_order_and_calls_together_overlap() {
    let mut in_turn = Host::launch(server(&scratch("turn")));
    in_turn.send(&call(1, "example_slow", json!({ "ms": 150 })));
    in_turn.send(&call(2, "example_echo", json!({ "text": "second" })));
    assert_eq!(in_turn.next()["id"], 1);
    assert_eq!(in_turn.next()["id"], 2);
    in_turn.hang_up();

    let mut together = Host::launch(server(&scratch("together")).calls(Calls::Together(2)));
    together.send(&call(1, "example_slow", json!({ "ms": 300 })));
    together.send(&call(2, "example_echo", json!({ "text": "second" })));
    assert_eq!(
        together.next()["id"],
        2,
        "the quick call does not wait for the slow one"
    );
    assert_eq!(together.next()["id"], 1);
    together.hang_up();
}

#[test]
fn an_oversize_line_is_refused_and_the_session_goes_on() {
    let mut host = Host::launch(server(&scratch("oversize")).line_limit(256));
    host.send(&call(
        1,
        "example_echo",
        json!({ "text": "x".repeat(10_000) }),
    ));
    let reply = host.next();
    assert_eq!(reply["error"]["code"], -32700);
    assert_eq!(reply["id"], Value::Null);
    host.send(&request(2, "ping", json!({})));
    assert_eq!(host.next()["id"], 2);
    host.send("\u{feff}not json at all");
    assert_eq!(host.next()["error"]["code"], -32700);
    host.hang_up();
}

#[test]
fn closing_input_ends_the_server_promptly() {
    // Calls in flight get a moment to finish…
    let mut patient = Host::launch(server(&scratch("patient")));
    patient.send(&call(1, "example_slow", json!({ "ms": 100 })));
    let took = patient.hang_up();
    assert_eq!(
        patient.next()["id"],
        1,
        "the call in flight was allowed to finish"
    );
    assert!(took < Duration::from_secs(1), "took {took:?}");

    // …and then are told to stop, and the server returns either way.
    let mut stuck = Host::launch(server(&scratch("stuck")).patience(Duration::from_millis(100)));
    stuck.send(&call(1, "example_slow", json!({ "ms": 30_000 })));
    thread::sleep(Duration::from_millis(30));
    let took = stuck.hang_up();
    assert!(took < Duration::from_secs(1), "took {took:?}");
}

#[test]
fn in_turn_no_tool_starts_beside_one_that_outlived_its_deadline() {
    let mut host = Host::launch(server(&scratch("runaway")).deadline(Duration::from_millis(60)));
    // Stops when told to, which is at its deadline; slow enough to overlap.
    host.send(&call(1, "example_stubborn", json!({ "ms": 400 })));
    host.send(&call(2, "example_echo", json!({ "text": "after" })));
    let first = host.next();
    assert_eq!(first["id"], 1);
    assert_eq!(first["result"]["structuredContent"]["code"], "E_TIMEOUT");
    // The second is refused, not run beside the first.
    let second = host.next();
    assert_eq!(second["id"], 2);
    assert_eq!(second["result"]["structuredContent"]["code"], "E_BUSY");
    // Once the first has returned, calls run again.
    thread::sleep(Duration::from_millis(400));
    host.send(&call(3, "example_echo", json!({ "text": "later" })));
    assert_eq!(host.next()["result"]["structuredContent"]["text"], "later");
    host.hang_up();
}

#[test]
fn a_change_is_announced_on_the_subscriptions_that_asked_for_it() {
    let mut server = server(&scratch("listening"));
    let updates = server.updates();
    let mut host = Host::launch(server);
    let listen = |id: i64, uris: Value| {
        request(
            id,
            "subscriptions/listen",
            json!({
                "_meta": { "io.modelcontextprotocol/protocolVersion": "2026-07-28", "io.modelcontextprotocol/clientCapabilities": {} },
                "notifications": { "resourceSubscriptions": uris },
            }),
        )
    };
    let subscription = |message: &Value| {
        message["params"]["_meta"]["io.modelcontextprotocol/subscriptionId"].clone()
    };

    // A change nobody is listening for is not kept for whoever listens next.
    updates.resource_updated("example://notes");
    host.send(&listen(1, json!(["example://notes"])));
    let ack = host.next();
    assert_eq!(ack["method"], "notifications/subscriptions/acknowledged");
    assert_eq!(subscription(&ack), 1);
    assert!(host.nothing_for(Duration::from_millis(100)));
    host.send(&listen(2, json!(["example://notes", "example://other"])));
    assert_eq!(subscription(&host.next()), 2);

    // A resource both asked about is announced to each, under its own id.
    updates.resource_updated("example://notes");
    let (first, second) = (host.next(), host.next());
    for message in [&first, &second] {
        assert_eq!(message["method"], "notifications/resources/updated");
        assert_eq!(message["params"]["uri"], "example://notes");
        assert!(message.get("id").is_none());
    }
    assert_eq!(subscription(&first), 1);
    assert_eq!(subscription(&second), 2);

    // One only the second asked about goes to the second alone, and one
    // nobody asked about goes nowhere.
    updates.resource_updated("example://other");
    assert_eq!(subscription(&host.next()), 2);
    updates.resource_updated("example://unwatched");
    assert!(host.nothing_for(Duration::from_millis(100)));

    // Cancelling the request ends its subscription, with no reply; the
    // other goes on, and so does everything else.
    host.send(&json!({ "jsonrpc": "2.0", "method": "notifications/cancelled", "params": { "requestId": 1 } }).to_string());
    host.send(&request(3, "tools/list", json!({})));
    assert_eq!(host.next()["id"], 3);
    updates.resource_updated("example://notes");
    assert_eq!(subscription(&host.next()), 2);
    assert!(host.nothing_for(Duration::from_millis(100)));

    // The handle outlives the server without holding its output open.
    host.hang_up();
    updates.resource_updated("example://notes");
}
