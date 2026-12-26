//! Two servers for the checker's own tests: one built on the kit, and one
//! that gets the protocol wrong in the ways the checker exists to catch.

use std::io::{BufRead, Write};

use callboard::{Kind, Product, Schema, Server, Tool, json};

fn main() {
    match std::env::args().nth(1).as_deref() {
        Some("good") => good(),
        Some("bad") => bad(),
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
