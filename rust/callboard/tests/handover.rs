//! Hand-over (SPEC §8.5): one server holds, a value is taken, and another
//! server made from it goes on where the first stopped. How the value gets
//! from one build to the next is a product's, so here it is simply passed.

mod common;

use std::sync::Arc;
use std::thread::sleep;
use std::time::{Duration, Instant};

use callboard::{Carried, HandOver, Kind, Listener, Server, Tool, Value, json};
use common::{Host, call, parse, request, scratch, server};

const SUBSCRIPTION: &str = "io.modelcontextprotocol/subscriptionId";

fn hello(id: i64) -> String {
    request(
        id,
        "initialize",
        json!({
            "protocolVersion": "2025-06-18",
            "capabilities": { "roots": {} },
            "clientInfo": { "name": "TestHost", "version": "3" },
        }),
    )
}

/// A server whose product hands over, and its handle.
fn handing(name: &str) -> (Server, HandOver) {
    let mut server = server(&scratch(name));
    let hand_over = server.hand_over();
    (server, hand_over)
}

/// The same product in a build that lists one tool more.
fn newer(name: &str) -> Server {
    let mut server = server(&scratch(name));
    server.tool(
        Tool::new("example_new", "New", "Came with the new build.", Kind::Read),
        |_, _| Ok(json!({})),
    );
    server
}

fn ask(server: &Arc<Server>, line: &str) -> Value {
    parse(&server.handle_line(line).expect("a reply"))
}

/// The value as a product would carry it: written out and read back.
fn carried(hand_over: &HandOver) -> Carried {
    hand_over.hold(64);
    let taken = hand_over.take().expect("holding and quiet");
    let read = Carried::from_json(&parse(&taken.to_json().to_string())).expect("its own format");
    assert_eq!(read, taken);
    read
}

fn wait_for(what: &str, met: impl Fn() -> bool) {
    let until = Instant::now() + Duration::from_secs(5);
    while !met() {
        assert!(Instant::now() < until, "waited five seconds for {what}");
        sleep(Duration::from_millis(5));
    }
}

#[test]
fn a_session_carried_to_another_server_goes_on_with_no_new_handshake() {
    let (first, hand_over) = handing("carry");
    let first = Arc::new(first);
    let agreed = ask(&first, &hello(1));
    assert_eq!(
        agreed["result"]["capabilities"]["tools"]["listChanged"],
        true
    );
    ask(&first, &request(2, "tools/list", json!({})));
    // Not holding: nothing to take.
    assert!(hand_over.take().is_none());

    let state = carried(&hand_over);
    assert_eq!(state.revision.as_deref(), Some("2025-06-18"));
    assert_eq!(state.client["name"], "TestHost");
    assert!(state.capabilities["roots"].is_object());
    assert!(state.announces_tools);
    assert_eq!(state.fingerprint, Some(first.fingerprint()));

    let mut second = server(&scratch("carry")).resume(state.clone());
    let again = second.hand_over();
    let second = Arc::new(second);
    // The same tools, and nothing was held: nothing to say.
    assert!(second.handle_resumed().is_empty());
    let reply = ask(&second, &call(3, "example_echo", json!({ "text": "on" })));
    assert_eq!(reply["result"]["structuredContent"]["text"], "on");
    // The session is the second server's now, as it was the first's.
    let mut onward = carried(&again);
    assert_eq!(onward, state);
    // A value in a format this build does not know is not read.
    onward.held.clear();
    let mut odd = onward.to_json();
    odd["handOver"] = json!(2);
    assert!(Carried::from_json(&odd).is_none());
    assert!(Carried::from_json(&json!("nonsense")).is_none());
    assert_eq!(
        Carried::from_json(&json!({ "handOver": 1 })),
        Some(Carried::default())
    );
}

#[test]
fn what_arrives_during_a_hand_over_is_answered_by_the_server_that_takes_over() {
    let (first, hand_over) = handing("held");
    let mut host = Host::launch(first);
    host.send(&hello(1));
    assert_eq!(host.next()["id"], 1);

    hand_over.hold(64);
    host.send(&call(7, "example_echo", json!({ "text": "late" })));
    host.send(&request(8, "ping", json!({})));
    wait_for("two held messages", || {
        hand_over.take().is_some_and(|state| state.held.len() == 2)
    });
    // Held, not answered.
    assert!(host.nothing_for(Duration::from_millis(50)));
    let state = carried(&hand_over);
    host.hang_up();

    // The new server is sent nothing, and answers what the old one was sent.
    let mut host = Host::launch(server(&scratch("held")).resume(state));
    // Both, in either order: a ping does not wait behind a call, here as
    // anywhere.
    let mut replies = [host.next(), host.next()];
    replies.sort_by_key(|reply| reply["id"].as_i64());
    assert_eq!(replies[0]["id"], 7);
    assert_eq!(replies[0]["result"]["structuredContent"]["text"], "late");
    assert_eq!(replies[1]["id"], 8);
    host.send(&request(9, "ping", json!({})));
    assert_eq!(host.next()["id"], 9);
    host.hang_up();
}

#[test]
fn past_its_limit_a_holding_server_refuses_and_let_go_it_answers_what_it_held() {
    let (first, hand_over) = handing("limit");
    let mut host = Host::launch(first);
    hand_over.hold(1);
    host.send(&request(1, "ping", json!({})));
    host.send(&request(2, "ping", json!({})));
    // A request past the limit is refused; a notification past it is dropped.
    let refused = host.next();
    assert_eq!(refused["id"], 2);
    assert_eq!(refused["error"]["code"], -32000);
    host.send(&json!({ "jsonrpc": "2.0", "method": "notifications/cancelled", "params": { "requestId": 1 } }).to_string());
    assert!(host.nothing_for(Duration::from_millis(50)));
    assert_eq!(hand_over.take().map(|state| state.held.len()), Some(1));

    // The hand-over is off. Nothing more is sent, and the answer comes.
    hand_over.release();
    assert_eq!(host.next()["id"], 1);
    assert!(hand_over.take().is_none());
    host.send(&request(3, "ping", json!({})));
    assert_eq!(host.next()["id"], 3);
    host.hang_up();
}

#[test]
fn a_call_still_running_is_not_a_safe_moment() {
    let (first, hand_over) = handing("busy");
    let mut host = Host::launch(first);
    assert!(hand_over.is_quiet());
    host.send(&call(1, "example_slow", json!({ "ms": 300 })));
    wait_for("the call to be taken", || !hand_over.is_quiet());
    hand_over.hold(8);
    assert!(hand_over.take().is_none());
    assert!(!hand_over.wait_quiet(Duration::from_millis(30)));

    assert!(hand_over.wait_quiet(Duration::from_secs(5)));
    // Quiet only once the answer was on its way.
    assert_eq!(host.next()["id"], 1);
    assert!(hand_over.take().is_some());
    host.hang_up();
}

#[test]
fn a_tool_running_on_past_its_deadline_is_not_a_safe_moment_either() {
    let mut first = server(&scratch("deaf")).deadline(Duration::from_millis(40));
    first.tool(
        Tool::new(
            "example_deaf",
            "Deaf",
            "Ignores being told to stop.",
            Kind::Read,
        ),
        |_, _| {
            sleep(Duration::from_millis(400));
            Ok(json!({}))
        },
    );
    let hand_over = first.hand_over();
    let mut host = Host::launch(first);
    host.send(&call(1, "example_deaf", json!({})));
    let reply = host.next();
    assert_eq!(reply["result"]["structuredContent"]["code"], "E_TIMEOUT");

    // Answered, and yet not over.
    hand_over.hold(8);
    assert!(!hand_over.is_quiet());
    assert!(hand_over.take().is_none());
    assert!(hand_over.wait_quiet(Duration::from_secs(5)));
    assert!(hand_over.take().is_some());
    host.hang_up();
}

#[test]
fn a_session_is_told_the_tool_list_changed_when_it_did_and_only_if_it_was_told_it_would_be() {
    let (first, hand_over) = handing("notice");
    let first = Arc::new(first);
    ask(&first, &hello(1));
    ask(&first, &request(2, "tools/list", json!({})));
    let state = carried(&hand_over);

    // Another list: said once, before anything else.
    let mut second = newer("notice").resume(state.clone());
    let again = second.hand_over();
    let second = Arc::new(second);
    let said = second.handle_resumed();
    assert_eq!(said.len(), 1);
    assert_eq!(
        parse(&said[0]),
        json!({ "jsonrpc": "2.0", "method": "notifications/tools/list_changed" })
    );
    assert!(second.handle_resumed().is_empty());
    // Told once: a third server with the second's list says nothing.
    let third = Arc::new(newer("notice").resume(carried(&again)));
    assert!(third.handle_resumed().is_empty());

    // The same list: nothing.
    let same = Arc::new(server(&scratch("notice")).resume(state.clone()));
    assert!(same.handle_resumed().is_empty());

    // A host that never asked for the list holds none to be stale.
    let unlisted = Carried {
        fingerprint: None,
        ..state.clone()
    };
    assert!(
        Arc::new(newer("notice").resume(unlisted))
            .handle_resumed()
            .is_empty()
    );

    // A session told at its handshake that nothing is announced is not sent
    // what it was told it would not be.
    let plain = Arc::new(server(&scratch("notice")));
    assert_eq!(
        ask(&plain, &hello(1))["result"]["capabilities"]["tools"]["listChanged"],
        false
    );
    let untold = Carried {
        announces_tools: false,
        ..state
    };
    assert!(
        Arc::new(newer("notice").resume(untold))
            .handle_resumed()
            .is_empty()
    );
}

#[test]
fn without_a_session_the_notice_goes_to_the_listening_requests_that_asked_for_it() {
    let meta = json!({
        "io.modelcontextprotocol/protocolVersion": "2026-07-28",
        "io.modelcontextprotocol/clientCapabilities": {},
    });
    let (mut first, hand_over) = handing("listening");
    let _updates = first.updates();
    let first = Arc::new(first);
    let acknowledged = ask(
        &first,
        &request(
            1,
            "subscriptions/listen",
            json!({ "_meta": meta, "notifications": { "toolsListChanged": true, "resourceSubscriptions": ["example://notes"] } }),
        ),
    );
    assert_eq!(
        acknowledged["params"]["notifications"]["toolsListChanged"],
        true
    );
    ask(
        &first,
        &request(
            2,
            "subscriptions/listen",
            json!({ "_meta": meta, "notifications": { "resourceSubscriptions": ["example://notes"] } }),
        ),
    );
    ask(&first, &request(3, "tools/list", json!({ "_meta": meta })));
    let discovered = ask(
        &first,
        &request(4, "server/discover", json!({ "_meta": meta })),
    );
    assert_eq!(
        discovered["result"]["capabilities"]["tools"]["listChanged"],
        true
    );

    let state = carried(&hand_over);
    assert_eq!(state.revision, None);
    assert_eq!(
        state.listening,
        vec![
            Listener {
                id: json!(1),
                resources: vec!["example://notes".into()],
                tools: true
            },
            Listener {
                id: json!(2),
                resources: vec!["example://notes".into()],
                tools: false
            },
        ]
    );

    // Over the pipe: the notice, on the one subscription that asked, and
    // both subscriptions still open on the new server.
    let mut second = newer("listening").resume(state);
    let updates = second.updates();
    let mut host = Host::launch(second);
    let notice = host.next();
    assert_eq!(notice["method"], "notifications/tools/list_changed");
    assert_eq!(notice["params"]["_meta"][SUBSCRIPTION], 1);
    // Another line has to be answered before the product can be sure the
    // server is serving, and so has its output to announce on.
    host.send(&request(5, "tools/list", json!({ "_meta": meta })));
    assert_eq!(host.next()["id"], 5);
    updates.resource_updated("example://notes");
    let mut heard = vec![
        host.next()["params"]["_meta"][SUBSCRIPTION].clone(),
        host.next()["params"]["_meta"][SUBSCRIPTION].clone(),
    ];
    heard.sort_by_key(Value::as_i64);
    assert_eq!(heard, vec![json!(1), json!(2)]);
    host.hang_up();

    // A server whose product does not hand over agrees to no such notice.
    let plain = Arc::new(server(&scratch("listening")));
    let acknowledged = ask(
        &plain,
        &request(
            1,
            "subscriptions/listen",
            json!({ "_meta": meta, "notifications": { "toolsListChanged": true } }),
        ),
    );
    assert_eq!(acknowledged["params"]["notifications"], json!({}));
}

#[test]
fn a_ping_is_answered_while_a_call_let_go_by_a_hand_over_called_off_runs() {
    let (first, hand_over) = handing("release-ping");
    let mut host = Host::launch(first);
    hand_over.hold(64);
    host.send(&call(7, "example_slow", json!({ "ms": 400 })));
    host.send(&request(8, "tools/list", json!({})));
    wait_for("both to be held", || {
        hand_over.take().is_some_and(|state| state.held.len() == 2)
    });
    // Letting go does not wait for what was held to be answered.
    let began = Instant::now();
    hand_over.release();
    assert!(began.elapsed() < Duration::from_millis(200));
    host.send(&request(9, "ping", json!({})));
    // The listing is not a call, so it does not wait behind one; the ping
    // overtakes the held call, which is the point.
    let mut order = vec![host.next()["id"].clone(), host.next()["id"].clone()];
    order.sort_by_key(Value::as_i64);
    assert_eq!(order, [json!(8), json!(9)]);
    assert_eq!(host.next()["id"], 7);
    host.hang_up();
}

#[test]
fn a_call_let_go_by_a_hand_over_called_off_can_still_be_cancelled() {
    let (first, hand_over) = handing("release-cancel");
    let mut host = Host::launch(first);
    hand_over.hold(64);
    host.send(&call(7, "example_slow", json!({ "ms": 30_000 })));
    wait_for("the call to be held", || {
        hand_over.take().is_some_and(|state| state.held.len() == 1)
    });
    hand_over.release();
    let began = Instant::now();
    host.send(&json!({ "jsonrpc": "2.0", "method": "notifications/cancelled", "params": { "requestId": 7 } }).to_string());
    host.send(&request(9, "ping", json!({})));
    assert_eq!(host.next()["id"], 9);
    assert!(host.nothing_for(Duration::from_millis(100)));
    let took = host.hang_up();
    assert!(began.elapsed() < Duration::from_secs(5), "took {took:?}");
}
