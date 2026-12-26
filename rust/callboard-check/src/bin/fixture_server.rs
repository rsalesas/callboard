//! Servers for the checker's own tests: one built on the kit, one that gets
//! the protocol wrong in the ways the checker exists to catch, and one that
//! speaks the stateless revision but gets its listening request wrong.

use std::io::{BufRead, Write};

use callboard::{Kind, Product, Schema, Server, Tool, json};

fn main() {
    match std::env::args().nth(1).as_deref() {
        Some("good") => good(),
        Some("bad") => bad(),
        Some("mislistens") => mislistens(),
        _ => std::process::exit(2),
    }
}

fn good() {
    let mut server = Server::new(Product::new("Example", "example", "EXAMPLE"))
        .version("1.0.0")
        .instructions("An example server.");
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
