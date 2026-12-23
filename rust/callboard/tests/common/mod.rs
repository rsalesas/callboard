//! A neutral example product, shared by the tests.
#![allow(dead_code)]

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU32, Ordering};
use std::thread::sleep;
use std::time::Duration;

use callboard::{Kind, Product, Refusal, Reply, Schema, Server, Tool, Value, json};

pub static WROTE: AtomicU32 = AtomicU32::new(0);

pub fn product() -> Product {
    Product::new("Example", "example", "EXAMPLE")
}

pub fn scratch(name: &str) -> PathBuf {
    static NEXT: AtomicU32 = AtomicU32::new(0);
    let directory = std::env::temp_dir().join(format!(
        "callboard-{name}-{}-{}",
        std::process::id(),
        NEXT.fetch_add(1, Ordering::Relaxed)
    ));
    std::fs::create_dir_all(&directory).unwrap();
    directory
}

pub fn server(project: &Path) -> Server {
    let mut server = Server::new(product())
        .version("1.2.3")
        .instructions("An example.")
        .root("project", project);
    server.tool(
        Tool::new("example_echo", "Echo", "Returns the text it is given.", Kind::Read).input(
            Schema::object()
                .required("text", Schema::string().describe("What to say back."))
                .optional("count", Schema::integer_in(1, 3)),
        ),
        |args, _| Ok(json!({ "text": args.require_str("text")?, "count": args.i64("count")?.unwrap_or(1) })),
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
                sleep(Duration::from_millis(5));
                left -= 5;
            }
            Ok(json!({ "stopped_early": call.is_cancelled() }))
        },
    );
    server.tool(
        Tool::new("example_write", "Write", "Counts a write.", Kind::Change),
        |_, _| {
            WROTE.fetch_add(1, Ordering::SeqCst);
            Ok(json!({}))
        },
    );
    server.tool(
        Tool::new("example_break", "Break", "Fails unexpectedly.", Kind::Read),
        |_, _| panic!("this tool always panics"),
    );
    server.tool(
        Tool::new("example_refuse", "Refuse", "Always refuses.", Kind::Read),
        |_, _| Err(Refusal::new("E_NOT_TODAY", "Not today.").hint("Try tomorrow.")),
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
        Tool::new("example_long", "Long", "Returns a long text.", Kind::Read)
            .input(Schema::object().required("characters", Schema::integer_in(0, 1_000_000))),
        |args, _| Ok(json!({ "text": "x".repeat(args.require_i64("characters")? as usize) })),
    );
    server.tool(
        Tool::new(
            "example_stubborn",
            "Stubborn",
            "Waits and ignores being told to stop.",
            Kind::Read,
        )
        .input(Schema::object().required("ms", Schema::integer_in(0, 60_000))),
        |args, _| {
            sleep(Duration::from_millis(args.require_i64("ms")? as u64));
            Ok(json!({}))
        },
    );
    server.tool_reply(
        Tool::new(
            "example_report",
            "Report",
            "Answers in its own fields.",
            Kind::Read,
        )
        .input(Schema::object().required("document", Schema::structure())),
        |args, _| {
            if args.value("document").is_some_and(Value::is_array) {
                Reply::failed(json!({ "errors": [{ "code": "not_an_object", "path": "/" }] }))
            } else {
                Reply::done(json!({ "lines": 2 })).text("first line\nsecond line")
            }
        },
    );
    server
}

pub fn request(id: i64, method: &str, params: Value) -> String {
    json!({ "jsonrpc": "2.0", "id": id, "method": method, "params": params }).to_string()
}

pub fn call(id: i64, name: &str, arguments: Value) -> String {
    request(
        id,
        "tools/call",
        json!({ "name": name, "arguments": arguments }),
    )
}

pub fn parse(line: &str) -> Value {
    serde_json::from_str(line).unwrap()
}
