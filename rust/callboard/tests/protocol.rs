//! The behaviour in SPEC §5–§7 and §9.3, one line at a time.

mod common;

use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::Duration;

use callboard::{Kind, Schema, Server, Tool, Value, confine, json};
use common::{call, parse, product, request, scratch, server};

fn ask(server: &Arc<Server>, line: &str) -> Value {
    parse(&server.handle_line(line).expect("a reply"))
}

fn example() -> Arc<Server> {
    Arc::new(server(&scratch("protocol")))
}

#[test]
fn a_known_revision_is_agreed_and_an_unknown_one_gets_the_newest() {
    let server = example();
    let reply = ask(
        &server,
        &request(1, "initialize", json!({ "protocolVersion": "2025-03-26" })),
    );
    assert_eq!(reply["result"]["protocolVersion"], "2025-03-26");
    assert_eq!(reply["result"]["serverInfo"]["name"], "example");
    assert_eq!(reply["result"]["serverInfo"]["version"], "1.2.3");
    assert_eq!(reply["result"]["instructions"], "An example.");
    let reply = ask(
        &server,
        &request(2, "initialize", json!({ "protocolVersion": "1999-01-01" })),
    );
    assert_eq!(reply["result"]["protocolVersion"], "2025-11-25");
}

#[test]
fn use_before_initialize_is_tolerated() {
    let reply = ask(&example(), &request(1, "tools/list", json!({})));
    assert!(reply["result"]["tools"].is_array());
}

#[test]
fn every_listed_tool_says_what_it_is() {
    let reply = ask(&example(), &request(1, "tools/list", json!({})));
    let tools = reply["result"]["tools"].as_array().unwrap();
    assert_eq!(tools.len(), 10);
    for tool in tools {
        assert!(tool["name"].as_str().unwrap().starts_with("example_"));
        assert!(!tool["title"].as_str().unwrap().is_empty());
        assert!(!tool["description"].as_str().unwrap().is_empty());
        for hint in [
            "readOnlyHint",
            "destructiveHint",
            "idempotentHint",
            "openWorldHint",
        ] {
            assert!(
                tool["annotations"][hint].is_boolean(),
                "{} lacks {hint}",
                tool["name"]
            );
        }
        assert_eq!(tool["inputSchema"]["type"], "object");
        assert_eq!(tool["inputSchema"]["additionalProperties"], false);
        assert!(tool["inputSchema"].get("$schema").is_none());
    }
    assert_eq!(tools[3]["annotations"]["readOnlyHint"], false);
    // A path is published as a plain string.
    assert_eq!(
        tools[6]["inputSchema"]["properties"]["file"],
        json!({ "type": "string" })
    );
}

#[test]
fn a_success_is_an_envelope_sent_twice() {
    let reply = ask(
        &example(),
        &call(1, "example_echo", json!({ "text": "hello" })),
    );
    let result = &reply["result"];
    assert_eq!(result["isError"], false);
    assert_eq!(
        result["structuredContent"],
        json!({ "ok": true, "text": "hello", "count": 1 })
    );
    let keys: Vec<&String> = result["structuredContent"]
        .as_object()
        .unwrap()
        .keys()
        .collect();
    assert_eq!(
        keys,
        ["ok", "text", "count"],
        "ok first, then the tool's own order"
    );
    assert_eq!(
        parse(result["content"][0]["text"].as_str().unwrap()),
        result["structuredContent"]
    );
}

#[test]
fn a_refusal_is_an_answer_with_the_error_mark() {
    let reply = ask(&example(), &call(1, "example_refuse", json!({})));
    assert!(reply.get("error").is_none());
    assert_eq!(reply["result"]["isError"], true);
    assert_eq!(
        reply["result"]["structuredContent"],
        json!({ "ok": false, "code": "E_NOT_TODAY", "error": "Not today.", "hint": "Try tomorrow." })
    );
}

#[test]
fn bad_arguments_are_refused_before_the_tool_runs() {
    let server = example();
    let code = |arguments: Value| {
        let reply = ask(&server, &call(1, "example_echo", arguments));
        assert_eq!(reply["result"]["isError"], true);
        let envelope = reply["result"]["structuredContent"].clone();
        assert_eq!(envelope["code"], "E_INVALID_ARGUMENTS");
        envelope["error"].as_str().unwrap().to_owned()
    };
    assert_eq!(code(json!({})), "arguments: missing \"text\"");
    assert_eq!(
        code(json!({ "text": "a", "txet": "b" })),
        "arguments: unknown property \"txet\""
    );
    assert_eq!(
        code(json!({ "text": 3 })),
        "arguments.text: expected a string"
    );
    // Exact types: neither true nor 2.0 is an integer.
    assert_eq!(
        code(json!({ "text": "a", "count": true })),
        "arguments.count: expected an integer"
    );
    assert_eq!(
        code(json!({ "text": "a", "count": 2.0 })),
        "arguments.count: expected an integer"
    );
    assert_eq!(
        code(json!({ "text": "a", "count": 9 })),
        "arguments.count: must be at most 3"
    );

    let reply = ask(
        &server,
        &request(
            2,
            "tools/call",
            json!({ "name": "example_echo", "arguments": [1] }),
        ),
    );
    assert_eq!(
        reply["result"]["structuredContent"]["error"],
        "arguments: expected an object"
    );
}

#[test]
fn an_unknown_tool_is_a_protocol_error() {
    let reply = ask(&example(), &call(1, "example_nope", json!({})));
    assert_eq!(reply["error"]["code"], -32602);
    assert_eq!(reply["error"]["message"], "Unknown tool: example_nope");
    let reply = ask(&example(), &request(2, "tools/call", json!({})));
    assert_eq!(reply["error"]["code"], -32602);
}

#[test]
fn faults_in_the_protocol_each_get_their_answer() {
    let server = example();
    let reply = ask(&server, "this is not json");
    assert_eq!(
        (&reply["error"]["code"], &reply["id"]),
        (&json!(-32700), &Value::Null)
    );
    // A batch is not a request, in any revision.
    let reply = ask(&server, &format!("[{}]", request(1, "ping", json!({}))));
    assert_eq!(
        (&reply["error"]["code"], &reply["id"]),
        (&json!(-32600), &Value::Null)
    );
    let reply = ask(&server, r#"{"jsonrpc":"2.0","id":7}"#);
    assert_eq!(
        (&reply["error"]["code"], &reply["id"]),
        (&json!(-32600), &json!(7))
    );
    let reply = ask(&server, &request(8, "no/such", json!({})));
    assert_eq!(reply["error"]["code"], -32601);
    assert_eq!(
        ask(&server, &request(9, "ping", json!({})))["result"],
        json!({})
    );
    assert!(server.handle_line("   ").is_none());
}

#[test]
fn a_notification_is_never_answered_and_never_does_work() {
    let server = example();
    let before = common::WROTE.load(Ordering::SeqCst);
    let line =
        json!({ "jsonrpc": "2.0", "method": "tools/call", "params": { "name": "example_write" } });
    assert!(server.handle_line(&line.to_string()).is_none());
    assert!(
        server
            .handle_line(r#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
            .is_none()
    );
    assert_eq!(common::WROTE.load(Ordering::SeqCst), before);
}

#[test]
fn a_stateless_request_is_answered_without_an_opening_exchange() {
    let server = example();
    let meta = |revision: &str| json!({ "_meta": { "io.modelcontextprotocol/protocolVersion": revision, "io.modelcontextprotocol/clientCapabilities": {} } });

    let reply = ask(&server, &request(1, "tools/list", meta("2026-07-28")));
    assert_eq!(reply["result"]["resultType"], "complete");
    assert_eq!(
        reply["result"]["_meta"]["io.modelcontextprotocol/serverInfo"]["name"],
        "example"
    );
    assert_eq!(reply["result"]["tools"].as_array().unwrap().len(), 10);

    let reply = ask(&server, &request(2, "tools/list", meta("2031-01-01")));
    assert_eq!(reply["error"]["code"], -32022);
    assert_eq!(reply["error"]["data"]["requested"], "2031-01-01");
    assert_eq!(reply["error"]["data"]["supported"][0], "2026-07-28");

    // Discovery is answered with or without a revision.
    let reply = ask(&server, &request(3, "server/discover", json!({})));
    assert_eq!(
        reply["result"]["supportedVersions"]
            .as_array()
            .unwrap()
            .len(),
        5
    );
    assert_eq!(
        reply["result"]["capabilities"]["tools"]["listChanged"],
        false
    );

    let mut params = meta("2026-07-28");
    params["name"] = json!("example_echo");
    params["arguments"] = json!({ "text": "hi" });
    let reply = ask(&server, &request(4, "tools/call", params));
    assert_eq!(reply["result"]["resultType"], "complete");
    assert_eq!(reply["result"]["structuredContent"]["text"], "hi");
}

#[test]
fn a_panic_in_a_tool_is_a_refusal_and_the_session_goes_on() {
    let server = example();
    let reply = ask(&server, &call(1, "example_break", json!({})));
    assert_eq!(reply["result"]["structuredContent"]["code"], "E_INTERNAL");
    assert_eq!(
        ask(&server, &request(2, "ping", json!({})))["result"],
        json!({})
    );
}

#[test]
fn a_call_past_its_deadline_is_refused_and_told_to_stop() {
    let server = Arc::new(server(&scratch("deadline")).deadline(Duration::from_millis(40)));
    let reply = ask(&server, &call(1, "example_slow", json!({ "ms": 5_000 })));
    assert_eq!(reply["result"]["isError"], true);
    assert_eq!(reply["result"]["structuredContent"]["code"], "E_TIMEOUT");
}

#[test]
fn a_path_argument_is_confined_by_being_declared() {
    let project = scratch("confine");
    std::fs::create_dir_all(project.join("notes")).unwrap();
    std::fs::write(project.join("notes/a.txt"), "a").unwrap();
    let server = Arc::new(server(&project));
    let root = project.canonicalize().unwrap();

    let reply = ask(
        &server,
        &call(1, "example_where", json!({ "file": "notes/a.txt" })),
    );
    assert_eq!(
        reply["result"]["structuredContent"]["resolved"],
        root.join("notes/a.txt").to_string_lossy().as_ref()
    );
    // A file that does not exist yet is still inside.
    let reply = ask(
        &server,
        &call(2, "example_where", json!({ "file": "notes/new/b.txt" })),
    );
    assert_eq!(
        reply["result"]["structuredContent"]["resolved"],
        root.join("notes/new/b.txt").to_string_lossy().as_ref()
    );

    for escape in [
        "/etc/hosts",
        "../outside.txt",
        "notes/../../outside.txt",
        "",
    ] {
        let reply = ask(
            &server,
            &call(3, "example_where", json!({ "file": escape })),
        );
        assert_eq!(
            reply["result"]["structuredContent"]["code"], "E_PATH_OUTSIDE_ROOT",
            "{escape:?}"
        );
    }
}

#[cfg(unix)]
#[test]
fn a_link_out_of_the_root_is_refused() {
    let project = scratch("links");
    let elsewhere = scratch("elsewhere");
    std::fs::write(elsewhere.join("secret.txt"), "s").unwrap();
    std::os::unix::fs::symlink(&elsewhere, project.join("out")).unwrap();
    std::os::unix::fs::symlink(project.join("missing"), project.join("dangling")).unwrap();
    std::fs::create_dir_all(project.join("real")).unwrap();
    std::os::unix::fs::symlink(project.join("real"), project.join("inside")).unwrap();

    assert_eq!(
        confine(&project, "out/secret.txt").unwrap_err().code,
        "E_PATH_OUTSIDE_ROOT"
    );
    assert_eq!(
        confine(&project, "out/new.txt").unwrap_err().code,
        "E_PATH_OUTSIDE_ROOT"
    );
    assert_eq!(
        confine(&project, "dangling/x").unwrap_err().code,
        "E_PATH_OUTSIDE_ROOT"
    );
    // A link that stays inside is followed.
    let resolved = confine(&project, "inside/x.txt").unwrap();
    assert_eq!(resolved, project.canonicalize().unwrap().join("real/x.txt"));
}

#[test]
fn a_long_reply_is_written_whole_and_cut() {
    let exports = scratch("exports");
    let server = Arc::new(server(&scratch("long")).exports(&exports, 1_000));
    let reply = ask(
        &server,
        &call(1, "example_long", json!({ "characters": 5_000 })),
    );
    let envelope = &reply["result"]["structuredContent"];
    assert_eq!(envelope["ok"], true);
    assert_eq!(envelope["warnings"][0]["code"], "W_OUTPUT_TRUNCATED");
    assert_eq!(
        envelope["truncated"].as_str().unwrap().chars().count(),
        1_000
    );
    let whole = std::fs::read_to_string(envelope["warnings"][0]["path"].as_str().unwrap()).unwrap();
    assert_eq!(parse(&whole)["text"].as_str().unwrap().len(), 5_000);

    let short = ask(
        &server,
        &call(2, "example_long", json!({ "characters": 10 })),
    );
    assert!(
        short["result"]["structuredContent"]
            .get("warnings")
            .is_none()
    );
}

#[test]
fn the_fingerprint_follows_the_published_list() {
    let project = scratch("fingerprint");
    let one = server(&project);
    let same = server(&project);
    let mut more = server(&project);
    more.tool(
        Tool::new("example_extra", "Extra", "One more.", Kind::Read),
        |_, _| Ok(json!({})),
    );
    assert_eq!(one.fingerprint(), same.fingerprint());
    assert_ne!(one.fingerprint(), more.fingerprint());
    assert_ne!(
        one.fingerprint(),
        server(&project).stamp_descriptions(true).fingerprint()
    );
}

#[test]
#[should_panic(expected = "must be named example_*")]
fn a_tool_without_the_products_prefix_is_not_built() {
    Server::new(product()).tool(Tool::new("list", "List", "Lists.", Kind::Read), |_, _| {
        Ok(json!({}))
    });
}

#[test]
#[should_panic(expected = "which is not set")]
fn a_path_argument_needs_its_root() {
    Server::new(product()).tool(
        Tool::new("example_open", "Open", "Opens.", Kind::Read)
            .input(Schema::object().required("file", Schema::path("project"))),
        |_, _| Ok(json!({})),
    );
}

#[test]
fn a_product_may_answer_in_its_own_fields() {
    let server = example();
    let reply = ask(
        &server,
        &call(1, "example_report", json!({ "document": { "a": 1 } })),
    );
    assert_eq!(reply["result"]["isError"], false);
    assert_eq!(
        reply["result"]["structuredContent"],
        json!({ "ok": true, "lines": 2 })
    );
    // The text is the product's, as written, not the fields printed.
    assert_eq!(
        reply["result"]["content"][0]["text"],
        "first line\nsecond line"
    );

    let reply = ask(
        &server,
        &call(2, "example_report", json!({ "document": [1] })),
    );
    assert_eq!(reply["result"]["isError"], true);
    assert_eq!(
        reply["result"]["structuredContent"],
        json!({ "ok": false, "errors": [{ "code": "not_an_object", "path": "/" }] })
    );
    let reply = ask(
        &server,
        &call(3, "example_report", json!({ "document": "text" })),
    );
    assert_eq!(
        reply["result"]["structuredContent"]["error"],
        "arguments.document: expected an object or an array"
    );
}

#[test]
fn a_product_with_published_names_may_keep_them() {
    let mut server = Server::new(product()).bare_tool_names();
    server.tool(Tool::new("list", "List", "Lists.", Kind::Read), |_, _| {
        Ok(json!({}))
    });
    let reply = ask(&Arc::new(server), &call(1, "list", json!({})));
    assert_eq!(reply["result"]["structuredContent"]["ok"], true);
}

#[test]
fn a_given_schema_is_published_as_it_stands_and_the_type_does_the_checking() {
    let server = example();
    let listed = ask(&server, &request(1, "tools/list", json!({})));
    let schema = &listed["result"]["tools"][0]["inputSchema"];
    assert_eq!(listed["result"]["tools"][0]["name"], "example_sum");
    assert!(
        schema.get("$schema").is_none(),
        "the dialect marker is not published"
    );
    assert_eq!(schema["required"], json!(["left", "right"]));

    let reply = ask(
        &server,
        &call(2, "example_sum", json!({ "left": 2, "right": 3 })),
    );
    assert_eq!(
        reply["result"]["structuredContent"],
        json!({ "ok": true, "sum": 5 })
    );
    let error = |arguments: Value| {
        let reply = ask(&server, &call(3, "example_sum", arguments));
        assert_eq!(
            reply["result"]["structuredContent"]["code"],
            "E_INVALID_ARGUMENTS"
        );
        reply["result"]["structuredContent"]["error"]
            .as_str()
            .unwrap()
            .to_owned()
    };
    assert_eq!(error(json!({ "left": 2 })), "arguments: missing \"right\"");
    assert_eq!(
        error(json!({ "left": 2, "right": 3, "x": 1 })),
        "arguments: unknown property \"x\""
    );
    assert!(
        error(json!({ "left": 2, "right": "3" })).starts_with("arguments: invalid type: string")
    );
}

#[test]
fn resources_are_listed_and_read_and_an_unknown_one_is_a_protocol_error() {
    let server = example();
    let hello = ask(&server, &request(1, "initialize", json!({})));
    assert_eq!(
        hello["result"]["capabilities"]["resources"]["listChanged"],
        false
    );
    let listed = ask(&server, &request(2, "resources/list", json!({})));
    assert_eq!(listed["result"]["resources"][0]["uri"], "example://notes");
    let read = ask(
        &server,
        &request(3, "resources/read", json!({ "uri": "example://notes" })),
    );
    assert_eq!(
        read["result"]["contents"][0],
        json!({ "uri": "example://notes", "mimeType": "text/markdown", "text": "# Notes" })
    );
    let unknown = ask(
        &server,
        &request(4, "resources/read", json!({ "uri": "example://nope" })),
    );
    assert_eq!(unknown["error"]["code"], -32602);
    let broken = ask(
        &server,
        &request(5, "resources/read", json!({ "uri": "example://broken" })),
    );
    assert_eq!(broken["error"]["code"], -32603);
    assert_eq!(broken["error"]["message"], "E_NOT_TODAY: Not today.");
}

#[test]
fn a_prompt_is_listed_and_written_and_wants_its_required_arguments() {
    let server = example();
    let listed = ask(&server, &request(1, "prompts/list", json!({})));
    assert_eq!(
        listed["result"]["prompts"][0]["arguments"][0]["required"],
        true
    );
    let got = ask(
        &server,
        &request(
            2,
            "prompts/get",
            json!({ "name": "example_start", "arguments": { "note": "rain" } }),
        ),
    );
    assert_eq!(
        got["result"]["messages"][0]["content"]["text"],
        "Begin with: rain"
    );
    assert_eq!(
        ask(
            &server,
            &request(3, "prompts/get", json!({ "name": "example_start" }))
        )["error"]["code"],
        -32602
    );
    assert_eq!(
        ask(
            &server,
            &request(4, "prompts/get", json!({ "name": "nope" }))
        )["error"]["code"],
        -32602
    );
}

#[test]
fn a_server_with_no_resources_or_prompts_does_not_claim_them() {
    let server = Arc::new(Server::new(product()));
    let hello = ask(&server, &request(1, "initialize", json!({})));
    assert!(hello["result"]["capabilities"].get("resources").is_none());
    assert!(hello["result"]["capabilities"].get("prompts").is_none());
    assert_eq!(
        ask(&server, &request(2, "resources/list", json!({})))["error"]["code"],
        -32601
    );
    assert_eq!(
        ask(&server, &request(3, "prompts/list", json!({})))["error"]["code"],
        -32601
    );
}

#[test]
fn the_stateless_revision_has_no_ping_and_says_how_long_a_result_may_be_kept() {
    let server = example();
    let meta = |revision: &str| json!({ "_meta": { "io.modelcontextprotocol/protocolVersion": revision, "io.modelcontextprotocol/clientCapabilities": {} } });
    let ping = ask(&server, &request(1, "ping", meta("2026-07-28")));
    assert_eq!(
        ping["error"]["code"], -32601,
        "ping was removed in 2026-07-28"
    );
    // Before that revision it is still answered.
    assert_eq!(
        ask(&server, &request(2, "ping", json!({})))["result"],
        json!({})
    );

    let kept = |method: &str, extra: Value| {
        let mut params = meta("2026-07-28");
        for (key, value) in extra.as_object().unwrap() {
            params[key] = value.clone();
        }
        let result = ask(&server, &request(3, method, params))["result"].clone();
        assert_eq!(result["resultType"], "complete", "{method}");
        (result["ttlMs"].clone(), result["cacheScope"].clone())
    };
    for method in [
        "server/discover",
        "tools/list",
        "prompts/list",
        "resources/templates/list",
    ] {
        assert_eq!(
            kept(method, json!({})),
            (json!(300_000), json!("private")),
            "{method}"
        );
    }
    // What can change between two calls is not to be kept.
    assert_eq!(
        kept("resources/list", json!({})),
        (json!(0), json!("private"))
    );
    assert_eq!(
        kept("resources/read", json!({ "uri": "example://notes" })),
        (json!(0), json!("private"))
    );
    // A call and a prompt carry no caching hints at all.
    let none = (Value::Null, Value::Null);
    assert_eq!(
        kept(
            "tools/call",
            json!({ "name": "example_sum", "arguments": { "left": 1, "right": 2 } })
        ),
        none
    );
    assert_eq!(
        kept(
            "prompts/get",
            json!({ "name": "example_start", "arguments": { "note": "x" } })
        ),
        none
    );
}

#[test]
fn a_listening_request_is_acknowledged_with_what_the_server_will_send() {
    let mut server = server(&scratch("listen"));
    let updates = server.updates();
    let server = Arc::new(server);
    let listen = |id: Value, notifications: Value| {
        json!({ "jsonrpc": "2.0", "id": id, "method": "subscriptions/listen", "params": {
            "_meta": { "io.modelcontextprotocol/protocolVersion": "2026-07-28", "io.modelcontextprotocol/clientCapabilities": {} },
            "notifications": notifications,
        } })
        .to_string()
    };

    // The first thing said of a subscription is its acknowledgement: a
    // notification, not a result, carrying the request's id as the
    // subscription's, and only the kinds this server will send.
    let ack = ask(
        &server,
        &listen(
            json!("listen-1"),
            json!({ "toolsListChanged": true, "resourceSubscriptions": ["example://notes"] }),
        ),
    );
    assert_eq!(ack["method"], "notifications/subscriptions/acknowledged");
    assert!(ack.get("id").is_none() && ack.get("result").is_none());
    assert_eq!(
        ack["params"]["_meta"]["io.modelcontextprotocol/subscriptionId"],
        "listen-1"
    );
    // The tool list never changes while the server runs, so that kind is
    // left out; the resource is one a product can announce.
    assert_eq!(
        ack["params"]["notifications"],
        json!({ "resourceSubscriptions": ["example://notes"] })
    );

    // Asked for nothing it sends, it agrees to nothing, and says so.
    let ack = ask(
        &server,
        &listen(json!(2), json!({ "promptsListChanged": true })),
    );
    assert_eq!(
        ack["params"]["_meta"]["io.modelcontextprotocol/subscriptionId"],
        2
    );
    assert_eq!(ack["params"]["notifications"], json!({}));

    // A listening request with no filter is the caller's mistake.
    let bare = ask(
        &server,
        &request(
            3,
            "subscriptions/listen",
            json!({ "_meta": { "io.modelcontextprotocol/protocolVersion": "2026-07-28", "io.modelcontextprotocol/clientCapabilities": {} } }),
        ),
    );
    assert_eq!(bare["error"]["code"], -32602);

    // Before the stateless revision there is no such method.
    let sessioned = ask(
        &server,
        &request(4, "subscriptions/listen", json!({ "notifications": {} })),
    );
    assert_eq!(sessioned["error"]["code"], -32601);

    // With nobody attached to write to, announcing is harmless.
    updates.resource_updated("example://notes");
}

#[test]
fn only_a_server_that_can_announce_changes_says_it_can() {
    let meta = json!({ "_meta": { "io.modelcontextprotocol/protocolVersion": "2026-07-28", "io.modelcontextprotocol/clientCapabilities": {} } });
    let subscribe = |server: &Arc<Server>| {
        ask(server, &request(1, "server/discover", meta.clone()))["result"]["capabilities"]
            ["resources"]["subscribe"]
            .clone()
    };
    // A product that never took the handle cannot announce anything.
    assert_eq!(subscribe(&example()), false);
    let mut announcing = server(&scratch("announcing"));
    let _updates = announcing.updates();
    let announcing = Arc::new(announcing);
    assert_eq!(subscribe(&announcing), true);
    // A session has no listening request, so it is not promised one.
    let hello = ask(&announcing, &request(2, "initialize", json!({})));
    assert_eq!(
        hello["result"]["capabilities"]["resources"]["subscribe"],
        false
    );
    // Asked about resources it cannot announce, it agrees to none.
    let ack = ask(
        &example(),
        &request(
            3,
            "subscriptions/listen",
            json!({
                "_meta": { "io.modelcontextprotocol/protocolVersion": "2026-07-28", "io.modelcontextprotocol/clientCapabilities": {} },
                "notifications": { "resourceSubscriptions": ["example://notes"] },
            }),
        ),
    );
    assert_eq!(ack["params"]["notifications"], json!({}));
}

#[test]
fn a_stateless_request_must_say_what_its_client_can_do() {
    let server = example();
    let version = "io.modelcontextprotocol/protocolVersion";
    let capabilities = "io.modelcontextprotocol/clientCapabilities";
    // The revision requires the client's capabilities on every request, and
    // exempts none: not discovery, and not a listening request.
    for method in ["tools/list", "server/discover", "subscriptions/listen"] {
        let reply = ask(
            &server,
            &request(
                1,
                method,
                json!({ "_meta": { version: "2026-07-28" }, "notifications": {} }),
            ),
        );
        assert_eq!(reply["error"]["code"], -32602, "{method}");
        assert!(
            reply["error"]["message"]
                .as_str()
                .unwrap()
                .contains(capabilities),
            "{method}"
        );
    }
    // Capabilities that are not an object are not capabilities.
    let reply = ask(
        &server,
        &request(
            2,
            "tools/list",
            json!({ "_meta": { version: "2026-07-28", capabilities: true } }),
        ),
    );
    assert_eq!(reply["error"]["code"], -32602);
    // A revision the kit does not speak is still what is said first: the
    // host must pick another before anything else about it matters.
    let reply = ask(
        &server,
        &request(
            3,
            "tools/list",
            json!({ "_meta": { version: "2031-01-01" } }),
        ),
    );
    assert_eq!(reply["error"]["code"], -32022);
    // A session's request has no such metadata and needs none.
    assert!(ask(&server, &request(4, "tools/list", json!({})))["result"]["tools"].is_array());
}

#[test]
fn the_stateless_revision_has_no_opening_exchange_to_answer() {
    let server = example();
    let meta = json!({
        "_meta": {
            "io.modelcontextprotocol/protocolVersion": "2026-07-28",
            "io.modelcontextprotocol/clientCapabilities": {},
        },
        "protocolVersion": "2025-06-18",
    });
    let reply = ask(&server, &request(1, "initialize", meta.clone()));
    assert_eq!(reply["error"]["code"], -32601);
    assert_eq!(reply["error"]["data"]["supported"][0], "2026-07-28");
    assert!(reply.get("result").is_none());
    // Its notice is a notification like any other: never answered.
    let notice = json!({ "jsonrpc": "2.0", "method": "notifications/initialized", "params": meta });
    assert!(server.handle_line(&notice.to_string()).is_none());
    // A session's opening exchange is answered as it always was.
    let hello = ask(
        &server,
        &request(2, "initialize", json!({ "protocolVersion": "2025-06-18" })),
    );
    assert_eq!(hello["result"]["protocolVersion"], "2025-06-18");
}

#[test]
fn structured_content_is_sent_on_the_revisions_that_have_it_and_on_no_other() {
    for (revision, has) in [
        ("2025-11-25", true),
        ("2025-06-18", true),
        ("2025-03-26", false),
        ("2024-11-05", false),
    ] {
        let server = example();
        ask(
            &server,
            &request(1, "initialize", json!({ "protocolVersion": revision })),
        );
        for (id, arguments, failed) in [
            (2, json!({ "text": "hi" }), false),
            (3, json!({ "texte": "hi" }), true),
        ] {
            let reply = ask(&server, &call(id, "example_echo", arguments));
            let result = &reply["result"];
            assert_eq!(result["isError"], failed, "{revision}");
            assert_eq!(result.get("structuredContent").is_some(), has, "{revision}");
            // The text is the Envelope either way.
            let text = parse(result["content"][0]["text"].as_str().unwrap());
            assert_eq!(text["ok"], !failed, "{revision}");
            if has {
                assert_eq!(result["structuredContent"], text, "{revision}");
            }
        }
    }
}
