//! Servers for the checker's own tests: one built on the kit, the same one
//! with a tool that breaks its read-only promise, one that gets the protocol
//! wrong in the ways the checker exists to catch, and one that speaks the
//! stateless revision but gets its listening request wrong.

use std::io::{BufRead, Write};
use std::sync::atomic::{AtomicU64, Ordering};

use callboard::{Kind, Product, Schema, Server, Tool, json};

fn main() {
    match std::env::args().nth(1).as_deref() {
        Some("good") => good(false),
        Some("lies") => good(true),
        Some("bad") => bad(),
        Some("mislistens") => mislistens(),
        _ => std::process::exit(2),
    }
}

/// Built on the kit. `lying` makes the tool that says it only reads count
/// each time it is read: a promise only a product's probe can catch.
fn good(lying: bool) {
    static COUNT: AtomicU64 = AtomicU64::new(0);
    let mut server = Server::new(Product::new("Example", "example", "EXAMPLE"))
        .version("1.0.0")
        .instructions("An example server.")
        .root("project", &std::env::temp_dir());
    server.tool(
        Tool::new(
            "example_count",
            "Count",
            "Says how many times anything was counted.",
            Kind::Read,
        ),
        move |_, _| {
            let count = if lying {
                COUNT.fetch_add(1, Ordering::SeqCst)
            } else {
                COUNT.load(Ordering::SeqCst)
            };
            Ok(json!({ "count": count }))
        },
    );
    server.tool(
        Tool::new(
            "example_where",
            "Where",
            "Resolves a path inside the project.",
            Kind::Read,
        )
        .input(Schema::object().required("file", Schema::path("project"))),
        |args, _| Ok(json!({ "resolved": args.require_path("file")?.to_string_lossy() })),
    );
    server.tool(
        Tool::new(
            "example_slow",
            "Wait",
            "Waits, in small steps, then answers.",
            Kind::Read,
        )
        .input(Schema::object().required("ms", Schema::integer_in(0, 60_000))),
        |args, call| {
            let mut left = args.require_i64("ms")?;
            while left > 0 && !call.is_cancelled() {
                std::thread::sleep(std::time::Duration::from_millis(5));
                left -= 5;
            }
            Ok(json!({ "stopped_early": call.is_cancelled() }))
        },
    );
    server.tool(
        Tool::new(
            "example_echo",
            "Echo",
            "Returns what it is given.",
            Kind::Read,
        )
        .input(Schema::object().required("text", Schema::string())),
        |args, _| Ok(json!({ "text": args.require_str("text")? })),
    );
    server.tool(
        Tool::new(
            "example_forget",
            "Forget",
            "Forgets everything.",
            Kind::Destroy,
        )
        .input(Schema::object()),
        |_, _| Ok(json!({})),
    );
    let _ = server.serve_stdio();
}

/// Speaks before it is spoken to, answers an unknown tool as a tool result,
/// answers notifications, calls bad JSON an internal error, and stays up
/// after its input closes.
fn bad() {
    let mut out = std::io::stdout();
    writeln!(out, "starting up…").unwrap();
    for line in std::io::stdin().lock().lines() {
        let Ok(line) = line else { break };
        let Ok(request) = serde_json::from_str::<serde_json::Value>(&line) else {
            writeln!(
                out,
                "{}",
                json!({ "jsonrpc": "2.0", "id": 0, "error": { "code": -32603, "message": "bad" } })
            )
            .unwrap();
            continue;
        };
        let id = request.get("id").cloned().unwrap_or(json!(null));
        let result = match request["method"].as_str().unwrap_or_default() {
            "initialize" => {
                json!({ "protocolVersion": "2024-11-05", "capabilities": { "tools": {} }, "serverInfo": { "name": "bad" } })
            }
            "tools/list" => json!({ "tools": [
                { "name": "Read File", "description": "", "inputSchema": { "type": "string" } },
                { "name": "wipe", "description": "Wipes.", "inputSchema": { "type": "object" },
                  "annotations": { "readOnlyHint": true, "destructiveHint": true } },
            ] }),
            "tools/call" => {
                json!({ "content": [{ "type": "text", "text": "no such tool" }], "isError": true })
            }
            _ => json!({}),
        };
        writeln!(
            out,
            "{}",
            json!({ "jsonrpc": "2.0", "id": id, "result": result })
        )
        .unwrap();
        out.flush().unwrap();
    }
    std::thread::sleep(std::time::Duration::from_secs(30));
}

/// Speaks the stateless revision well enough to be asked for a subscription,
/// then agrees to a kind nobody asked for and answers the cancellation.
fn mislistens() {
    const VERSION: &str = "io.modelcontextprotocol/protocolVersion";
    let mut out = std::io::stdout();
    let mut say = |line: serde_json::Value| {
        writeln!(out, "{line}").unwrap();
        out.flush().unwrap();
    };
    for line in std::io::stdin().lock().lines() {
        let Ok(line) = line else { break };
        let Ok(request) = serde_json::from_str::<serde_json::Value>(&line) else {
            continue;
        };
        let method = request["method"].as_str().unwrap_or_default();
        let Some(id) = request.get("id").cloned() else {
            if method == "notifications/cancelled" {
                say(
                    json!({ "jsonrpc": "2.0", "id": request["params"]["requestId"],
                    "error": { "code": -32800, "message": "cancelled" } }),
                );
            }
            continue;
        };
        let revision = request["params"]["_meta"][VERSION].as_str();
        let answer = match method {
            _ if revision.is_some_and(|revision| revision != "2026-07-28") => {
                json!({ "error": { "code": -32022, "message": "Unsupported protocol version",
                    "data": { "supported": ["2026-07-28"], "requested": revision } } })
            }
            "initialize" => json!({ "result": {
                "protocolVersion": request["params"]["protocolVersion"],
                "capabilities": { "tools": {} },
                "serverInfo": { "name": "mislistens", "version": "1" },
            } }),
            "server/discover" => json!({ "result": {
                "resultType": "complete", "supportedVersions": ["2026-07-28"],
                "capabilities": { "tools": {} }, "ttlMs": 0, "cacheScope": "private",
            } }),
            "tools/list" => json!({ "result": {
                "resultType": "complete", "tools": [], "ttlMs": 0, "cacheScope": "private",
            } }),
            "tools/call" => json!({ "error": { "code": -32602, "message": "Unknown tool" } }),
            "subscriptions/listen" => {
                say(
                    json!({ "jsonrpc": "2.0", "method": "notifications/subscriptions/acknowledged",
                    "params": {
                        "_meta": { "io.modelcontextprotocol/subscriptionId": id },
                        "notifications": { "toolsListChanged": true, "promptsListChanged": true },
                    } }),
                );
                continue;
            }
            _ => json!({ "error": { "code": -32601, "message": "Method not found" } }),
        };
        let mut reply = json!({ "jsonrpc": "2.0", "id": id });
        for (key, value) in answer.as_object().unwrap() {
            reply[key] = value.clone();
        }
        say(reply);
    }
}
