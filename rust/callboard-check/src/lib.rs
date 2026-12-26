//! Starts a local MCP server over stdio and checks what it answers.
//!
//! A check is a `Fail` when the protocol says otherwise, and a `Warn` when
//! only the kit's conventions do. Nothing here calls a tool that exists on
//! its own account: the checker never changes what the server looks after.
//! The calls that need a real tool are the product's to supply, as
//! [`Probes`].

mod probes;

pub use probes::Probes;

use std::io::{BufRead, BufReader, Write};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError};
use std::thread;
use std::time::{Duration, Instant};

use serde_json::{Value, json};

const VERSION_KEY: &str = "io.modelcontextprotocol/protocolVersion";
const CAPABILITIES_KEY: &str = "io.modelcontextprotocol/clientCapabilities";
const CLIENT_KEY: &str = "io.modelcontextprotocol/clientInfo";
const SUBSCRIPTION_KEY: &str = "io.modelcontextprotocol/subscriptionId";
const STATELESS: &str = "2026-07-28";
const SESSIONED: &str = "2025-06-18";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Verdict {
    Pass,
    Warn,
    Fail,
    /// Not checked, because the server does not offer it.
    Skip,
}

#[derive(Debug, Clone)]
pub struct Finding {
    pub check: String,
    pub verdict: Verdict,
    pub detail: String,
}

pub struct Options {
    /// The server's command line.
    pub command: Vec<String>,
    /// How long to wait for any one answer.
    pub wait: Duration,
    /// How long the server has to exit once its input closes.
    pub patience: Duration,
    /// The product's own calls and what they must answer, if it has any.
    pub probes: Option<Probes>,
}

#[derive(Default)]
pub struct Report {
    pub findings: Vec<Finding>,
}

impl Report {
    fn add(&mut self, check: impl Into<String>, verdict: Verdict, detail: impl Into<String>) {
        self.findings.push(Finding {
            check: check.into(),
            verdict,
            detail: detail.into(),
        });
    }

    fn expect(&mut self, check: impl Into<String>, ok: bool, detail: impl Into<String>) {
        let detail = detail.into();
        self.add(
            check,
            if ok { Verdict::Pass } else { Verdict::Fail },
            if ok { String::new() } else { detail },
        );
    }

    fn prefer(&mut self, check: impl Into<String>, ok: bool, detail: impl Into<String>) {
        let detail = detail.into();
        self.add(
            check,
            if ok { Verdict::Pass } else { Verdict::Warn },
            if ok { String::new() } else { detail },
        );
    }

    pub fn count(&self, verdict: Verdict) -> usize {
        self.findings
            .iter()
            .filter(|finding| finding.verdict == verdict)
            .count()
    }

    pub fn passed(&self) -> bool {
        self.count(Verdict::Fail) == 0
    }

    pub fn to_json(&self) -> Value {
        let findings: Vec<Value> = self
            .findings
            .iter()
            .map(|f| {
                let verdict = match f.verdict {
                    Verdict::Pass => "pass",
                    Verdict::Warn => "warn",
                    Verdict::Fail => "fail",
                    Verdict::Skip => "skip",
                };
                json!({ "check": f.check, "verdict": verdict, "detail": f.detail })
            })
            .collect();
        json!({ "passed": self.passed(), "findings": findings })
    }
}

/// One line the server wrote, or the end of its output.
enum Line {
    Json(Value),
    NotJson(String),
}

struct Session {
    child: Child,
    input: Option<ChildStdin>,
    lines: Receiver<Line>,
    wait: Duration,
    /// Lines on stdout that were not JSON: a server may write nothing else there.
    stray: Vec<String>,
    /// Requests the server sent us; they are not answers.
    asked: usize,
}

impl Session {
    fn start(options: &Options) -> Result<Self, String> {
        let (program, arguments) = options.command.split_first().ok_or("no command given")?;
        let mut child = Command::new(program)
            .args(arguments)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|error| format!("could not start {program}: {error}"))?;
        let output = child.stdout.take().ok_or("no stdout")?;
        let (send, lines) = mpsc::channel();
        thread::spawn(move || {
            for line in BufReader::new(output).lines() {
                let Ok(line) = line else { break };
                if line.trim().is_empty() {
                    continue;
                }
                let parsed = match serde_json::from_str::<Value>(&line) {
                    Ok(value) => Line::Json(value),
                    Err(_) => Line::NotJson(line),
                };
                if send.send(parsed).is_err() {
                    break;
                }
            }
        });
        Ok(Self {
            input: child.stdin.take(),
            child,
            lines,
            wait: options.wait,
            stray: Vec::new(),
            asked: 0,
        })
    }

    fn send(&mut self, line: &str) {
        if let Some(input) = self.input.as_mut() {
            let _ = writeln!(input, "{line}");
            let _ = input.flush();
        }
    }

    /// The next message of any kind: an answer, a notification, or a
    /// request of the server's own.
    fn message(&mut self, wait: Duration) -> Option<Value> {
        let until = Instant::now() + wait;
        loop {
            let left = until.checked_duration_since(Instant::now())?;
            match self.lines.recv_timeout(left) {
                Ok(Line::Json(value)) => {
                    self.asked +=
                        usize::from(value.get("method").is_some() && value.get("id").is_some());
                    return Some(value);
                }
                Ok(Line::NotJson(line)) => self.stray.push(line),
                Err(RecvTimeoutError::Timeout | RecvTimeoutError::Disconnected) => return None,
            }
        }
    }

    /// The next answer: a message with a result or an error. Notifications
    /// and the server's own requests are passed over.
    fn answer(&mut self, wait: Duration) -> Option<Value> {
        let until = Instant::now() + wait;
        loop {
            let message = self.message(until.checked_duration_since(Instant::now())?)?;
            if message.get("method").is_none() {
                return Some(message);
            }
        }
    }

    fn ask(&mut self, id: i64, method: &str, params: Value) -> Option<Value> {
        self.send(
            &json!({ "jsonrpc": "2.0", "id": id, "method": method, "params": params }).to_string(),
        );
        let wait = self.wait;
        loop {
            let answer = self.answer(wait)?;
            if answer.get("id") == Some(&json!(id)) {
                return Some(answer);
            }
        }
    }

    /// Closes the server's input and says whether it exited in time.
    fn close(mut self, patience: Duration) -> (bool, Vec<String>) {
        drop(self.input.take());
        let until = Instant::now() + patience;
        let exited = loop {
            match self.child.try_wait() {
                Ok(Some(_)) => break true,
                Ok(None) if Instant::now() < until => thread::sleep(Duration::from_millis(20)),
                _ => break false,
            }
        };
        if !exited {
            let _ = self.child.kill();
            let _ = self.child.wait();
        }
        while let Ok(line) = self.lines.try_recv() {
            if let Line::NotJson(line) = line {
                self.stray.push(line);
            }
        }
        (exited, self.stray)
    }
}

fn code(answer: Option<&Value>) -> Option<i64> {
    answer?.get("error")?.get("code")?.as_i64()
}

fn describe(answer: Option<&Value>) -> String {
    match answer {
        None => "no answer".to_owned(),
        Some(value) => {
            let text = value.to_string();
            match text.char_indices().nth(200) {
                Some((cut, _)) => format!("{}…", &text[..cut]),
                None => text,
            }
        }
    }
}

/// Runs every check against a server started from `options.command`.
pub fn check(options: &Options) -> Result<Report, String> {
    let mut report = Report::default();
    sessioned(options, &mut report)?;
    revisions(options, &mut report)?;
    large_line(options, &mut report)?;
    stateless(options, &mut report)?;
    if let Some(probes) = &options.probes {
        probes::run(options, probes, &mut report)?;
    }
    Ok(report)
}

/// Every sessioned revision, oldest last. A server need not speak them all:
/// asked for one it does not, it answers with one it does.
const SESSIONED_REVISIONS: [&str; 4] = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"];

fn opening(revision: &str) -> Value {
    json!({
        "protocolVersion": revision,
        "capabilities": {},
        "clientInfo": { "name": "callboard-check", "version": env!("CARGO_PKG_VERSION") },
    })
}

/// A fresh server for each revision, since a session agrees one once.
fn revisions(options: &Options, report: &mut Report) -> Result<(), String> {
    let mut wrong = Vec::new();
    let mut spoken = Vec::new();
    for asked in SESSIONED_REVISIONS.iter().copied().chain(["1999-01-01"]) {
        let mut session = Session::start(options)?;
        let hello = session.ask(1, "initialize", opening(asked));
        let agreed = hello
            .as_ref()
            .and_then(|answer| answer["result"]["protocolVersion"].as_str())
            .map(str::to_string);
        session.close(options.patience);
        match agreed {
            Some(revision)
                if SESSIONED_REVISIONS.contains(&revision.as_str()) || revision == STATELESS =>
            {
                if revision == asked {
                    spoken.push(revision);
                }
            }
            other => wrong.push(format!(
                "asked for {asked}, got {}",
                other.unwrap_or_else(|| "no revision".into())
            )),
        }
    }
    report.expect(
        "initialize.each-revision",
        wrong.is_empty(),
        if wrong.is_empty() {
            format!(
                "speaks {}; any other is answered with one of them",
                spoken.join(", ")
            )
        } else {
            wrong.join("; ")
        },
    );
    Ok(())
}

/// A line far longer than any message: the server may refuse it, but the
/// next request must still be answered.
fn large_line(options: &Options, report: &mut Report) -> Result<(), String> {
    let mut session = Session::start(options)?;
    session.ask(1, "initialize", opening(SESSIONED));
    session.send(r#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#);
    session.send(&"x".repeat(4 * 1024 * 1024));
    // Whatever it says of that line, the next request is what counts.
    let after = session.ask(2, "ping", json!({}));
    report.expect(
        "large-line.survives",
        after.is_some(),
        "after a 4 MiB line that is not a message, the next request went unanswered",
    );
    session.close(options.patience);
    Ok(())
}

fn sessioned(options: &Options, report: &mut Report) -> Result<(), String> {
    let mut session = Session::start(options)?;

    let hello = session.ask(
        1,
        "initialize",
        json!({
            "protocolVersion": SESSIONED,
            "capabilities": {},
            "clientInfo": { "name": "callboard-check", "version": env!("CARGO_PKG_VERSION") },
        }),
    );
    let result = hello
        .as_ref()
        .and_then(|answer| answer.get("result"))
        .cloned()
        .unwrap_or(Value::Null);
    report.expect(
        "initialize.answers",
        result.is_object(),
        describe(hello.as_ref()),
    );
    if !result.is_object() {
        // Nothing else can be judged of a server that does not shake hands.
        session.close(options.patience);
        return Ok(());
    }
    report.expect(
        "initialize.revision",
        result["protocolVersion"] == SESSIONED,
        format!("asked for {SESSIONED}, got {}", result["protocolVersion"]),
    );
    report.expect(
        "initialize.server-info",
        result["serverInfo"]["name"]
            .as_str()
            .is_some_and(|name| !name.is_empty())
            && result["serverInfo"]["version"].is_string(),
        "serverInfo needs a name and a version",
    );
    let capabilities = result["capabilities"].clone();
    report.expect(
        "initialize.capabilities",
        capabilities.is_object(),
        "capabilities is not an object",
    );
    report.prefer(
        "initialize.instructions",
        result["instructions"]
            .as_str()
            .is_some_and(|text| !text.trim().is_empty()),
        "no instructions: a host is told nothing before it uses the tools",
    );

    session.send(&json!({ "jsonrpc": "2.0", "method": "notifications/initialized" }).to_string());

    let ping = session.ask(2, "ping", json!({}));
    report.expect(
        "ping",
        ping.as_ref()
            .and_then(|a| a.get("result"))
            .is_some_and(Value::is_object),
        describe(ping.as_ref()),
    );

    let unknown = session.ask(3, "callboard/no-such-method", json!({}));
    report.expect(
        "unknown-method",
        code(unknown.as_ref()) == Some(-32601),
        describe(unknown.as_ref()),
    );

    // A notification is never answered, known or not.
    session
        .send(&json!({ "jsonrpc": "2.0", "method": "notifications/callboard-check" }).to_string());
    session.send(&json!({ "jsonrpc": "2.0", "id": 4, "method": "ping" }).to_string());
    let wait = session.wait;
    let after = session.answer(wait);
    let answered_ping = after
        .as_ref()
        .is_some_and(|a| a.get("id") == Some(&json!(4)));
    report.expect(
        "notification.unanswered",
        answered_ping,
        format!(
            "the next thing said should answer the ping that followed: {}",
            describe(after.as_ref())
        ),
    );
    if !answered_ping {
        // Take the ping's own answer off the line before going on.
        let _ = session.answer(wait);
    }

    session.send("{ this is not json");
    let parse = session.answer(wait);
    report.expect(
        "parse-error",
        code(parse.as_ref()) == Some(-32700) && parse.as_ref().is_some_and(|a| a["id"].is_null()),
        describe(parse.as_ref()),
    );

    session.send(&json!([{ "jsonrpc": "2.0", "id": 5, "method": "ping" }]).to_string());
    let batch = session.answer(wait);
    report.prefer(
        "batch.refused",
        code(batch.as_ref()) == Some(-32600),
        format!(
            "a batch should be refused with -32600: {}",
            describe(batch.as_ref())
        ),
    );

    let listed = session.ask(6, "tools/list", json!({}));
    let tools = listed
        .as_ref()
        .and_then(|a| a.get("result"))
        .and_then(|r| r.get("tools"))
        .and_then(Value::as_array)
        .cloned();
    if capabilities.get("tools").is_none() {
        report.add(
            "tools.listed",
            Verdict::Skip,
            "the server declares no tools",
        );
    } else {
        report.expect("tools.listed", tools.is_some(), describe(listed.as_ref()));
    }
    if let Some(tools) = &tools {
        tool_checks(tools, report);

        let missing = session.ask(
            7,
            "tools/call",
            json!({ "name": "callboard_check_no_such_tool", "arguments": {} }),
        );
        report.expect(
            "tools.unknown-tool",
            code(missing.as_ref()) == Some(-32602),
            format!(
                "an unknown tool is the protocol error -32602: {}",
                describe(missing.as_ref())
            ),
        );
        let nameless = session.ask(8, "tools/call", json!({ "arguments": {} }));
        report.expect(
            "tools.nameless-call",
            code(nameless.as_ref()) == Some(-32602),
            describe(nameless.as_ref()),
        );
    }

    for (capability, method, key) in [
        ("resources", "resources/list", "resources"),
        ("prompts", "prompts/list", "prompts"),
    ] {
        let check: &'static str = if capability == "resources" {
            "resources.listed"
        } else {
            "prompts.listed"
        };
        let answer = session.ask(9, method, json!({}));
        if capabilities.get(capability).is_some() {
            report.expect(
                check,
                answer
                    .as_ref()
                    .and_then(|a| a.get("result"))
                    .and_then(|r| r.get(key))
                    .is_some_and(Value::is_array),
                describe(answer.as_ref()),
            );
        } else {
            // Not declared, so not served: -32601, not an empty list.
            report.prefer(
                check,
                code(answer.as_ref()) == Some(-32601),
                format!("{capability} is not declared but {method} is answered"),
            );
        }
    }
    if capabilities.get("resources").is_some() {
        let read = session.ask(
            10,
            "resources/read",
            json!({ "uri": "callboard-check://no-such-resource" }),
        );
        report.expect(
            "resources.unknown",
            read.as_ref().is_some_and(|a| a.get("error").is_some()),
            format!(
                "an unknown resource is an error: {}",
                describe(read.as_ref())
            ),
        );
    }

    // Still alive after all that.
    let alive = session.ask(11, "ping", json!({}));
    report.expect(
        "survives",
        alive.is_some(),
        "the server stopped answering during the checks",
    );

    let asked = session.asked;
    let (exited, stray) = session.close(options.patience);
    report.expect(
        "exits-on-close",
        exited,
        format!(
            "still running {} s after its input closed",
            options.patience.as_secs_f32()
        ),
    );
    report.expect(
        "stdout.only-json",
        stray.is_empty(),
        format!(
            "{} line(s) on stdout were not JSON, the first: {}",
            stray.len(),
            stray.first().map_or("", String::as_str)
        ),
    );
    report.prefer(
        "unprompted-requests",
        asked == 0,
        format!("the server sent {asked} request(s) of its own"),
    );
    Ok(())
}

fn tool_checks(tools: &[Value], report: &mut Report) {
    let names: Vec<&str> = tools
        .iter()
        .filter_map(|tool| tool["name"].as_str())
        .collect();
    let well_named = |name: &&str| {
        (1..=64).contains(&name.len())
            && name
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-')
    };
    report.expect(
        "tools.names",
        names.len() == tools.len() && names.iter().all(well_named),
        "every tool needs a name of 1 to 64 letters, digits, _ or -",
    );
    let mut sorted = names.clone();
    sorted.sort_unstable();
    sorted.dedup();
    report.expect(
        "tools.names-unique",
        sorted.len() == names.len(),
        "two tools share a name",
    );

    let undescribed: Vec<&str> = tools
        .iter()
        .filter(|tool| {
            !tool["description"]
                .as_str()
                .is_some_and(|text| !text.trim().is_empty())
        })
        .filter_map(|tool| tool["name"].as_str())
        .collect();
    report.expect(
        "tools.described",
        undescribed.is_empty(),
        format!("no description: {}", undescribed.join(", ")),
    );

    let shapeless: Vec<&str> = tools
        .iter()
        .filter(|tool| tool["inputSchema"]["type"] != "object")
        .filter_map(|tool| tool["name"].as_str())
        .collect();
    report.expect(
        "tools.input-schema",
        shapeless.is_empty(),
        format!(
            "inputSchema is not an object schema: {}",
            shapeless.join(", ")
        ),
    );

    const HINTS: [&str; 4] = [
        "readOnlyHint",
        "destructiveHint",
        "idempotentHint",
        "openWorldHint",
    ];
    let unhinted: Vec<&str> = tools
        .iter()
        .filter(|tool| {
            !HINTS
                .iter()
                .all(|hint| tool["annotations"][hint].is_boolean())
        })
        .filter_map(|tool| tool["name"].as_str())
        .collect();
    report.prefer(
        "tools.hints",
        unhinted.is_empty(),
        format!(
            "not all four hints stated ({} of {}): {}",
            unhinted.len(),
            tools.len(),
            unhinted.join(", ")
        ),
    );
    let contradictory: Vec<&str> = tools
        .iter()
        .filter(|tool| {
            tool["annotations"]["readOnlyHint"] == true
                && tool["annotations"]["destructiveHint"] == true
        })
        .filter_map(|tool| tool["name"].as_str())
        .collect();
    report.expect(
        "tools.hints-consistent",
        contradictory.is_empty(),
        format!(
            "read-only and destructive at once: {}",
            contradictory.join(", ")
        ),
    );

    let untitled = tools
        .iter()
        .filter(|tool| !tool["title"].is_string() && !tool["annotations"]["title"].is_string())
        .count();
    report.prefer(
        "tools.titled",
        untitled == 0,
        format!("{untitled} tool(s) have no title for a person to read"),
    );

    // One prefix, so a host with many servers can tell whose tool is whose.
    let prefix = names
        .first()
        .and_then(|name| name.split_once('_'))
        .map(|(prefix, _)| prefix);
    let shared = names.len() < 2
        || prefix.is_some_and(|prefix| {
            names.iter().all(|name| {
                name.strip_prefix(prefix)
                    .is_some_and(|rest| rest.starts_with('_'))
            })
        });
    report.prefer(
        "tools.prefix",
        shared,
        "tool names do not share one prefix (product_…)",
    );

    let open: Vec<&str> = tools
        .iter()
        .filter(|tool| tool["inputSchema"]["additionalProperties"] != false)
        .filter_map(|tool| tool["name"].as_str())
        .collect();
    report.prefer(
        "tools.closed-schemas",
        open.is_empty(),
        format!(
            "{} tool(s) accept properties their schema does not name: {}",
            open.len(),
            open.join(", ")
        ),
    );
}

/// The stateless revision: no handshake, the revision named on every request.
fn stateless(options: &Options, report: &mut Report) -> Result<(), String> {
    let mut session = Session::start(options)?;
    // What the revision requires of every request, and the name it asks for.
    let meta = |revision: &str| {
        json!({ "_meta": {
            VERSION_KEY: revision,
            CAPABILITIES_KEY: {},
            CLIENT_KEY: { "name": "callboard-check", "version": env!("CARGO_PKG_VERSION") },
        } })
    };

    // The probe a host that speaks both kinds of revision sends first.
    let discover = session.ask(1, "server/discover", meta(STATELESS));
    let offered = discover
        .as_ref()
        .and_then(|a| a.get("result"))
        .and_then(|r| r.get("supportedVersions"))
        .and_then(Value::as_array)
        .is_some_and(|versions| versions.iter().any(|v| v == STATELESS));
    if !offered {
        report.add(
            "stateless.offered",
            Verdict::Warn,
            format!(
                "revision {STATELESS} is not offered: {}",
                describe(discover.as_ref())
            ),
        );
        session.close(options.patience);
        return Ok(());
    }
    report.add("stateless.offered", Verdict::Pass, "");

    let hints = |result: &Value| {
        result["ttlMs"].as_u64().is_some()
            && matches!(result["cacheScope"].as_str(), Some("public" | "private"))
    };
    let found = discover
        .as_ref()
        .map(|a| a["result"].clone())
        .unwrap_or(Value::Null);
    report.expect(
        "stateless.discover",
        found["resultType"] == "complete" && found["capabilities"].is_object() && hints(&found),
        format!(
            "server/discover needs resultType, capabilities, ttlMs and cacheScope: {}",
            describe(discover.as_ref())
        ),
    );
    report.prefer(
        "stateless.server-info",
        found["_meta"]["io.modelcontextprotocol/serverInfo"]["name"].is_string(),
        "results should say who answered, in _meta",
    );

    // This revision removed ping.
    let ping = session.ask(2, "ping", meta(STATELESS));
    report.prefer(
        "stateless.no-ping",
        code(ping.as_ref()) == Some(-32601),
        format!(
            "ping was removed in {STATELESS} and should not be answered: {}",
            describe(ping.as_ref())
        ),
    );
    let listed = session.ask(3, "tools/list", meta(STATELESS));
    let listing = listed
        .as_ref()
        .map(|a| a["result"].clone())
        .unwrap_or(Value::Null);
    report.expect(
        "stateless.tools-list",
        listing["tools"].is_array(),
        describe(listed.as_ref()),
    );
    report.expect(
        "stateless.caching-hints",
        listing["resultType"] == "complete" && hints(&listing),
        "a listing needs resultType \"complete\", ttlMs and cacheScope",
    );
    let refused = session.ask(4, "tools/list", meta("1999-01-01"));
    report.expect(
        "stateless.unsupported-revision",
        code(refused.as_ref()) == Some(-32022)
            && refused
                .as_ref()
                .is_some_and(|a| a["error"]["data"]["supported"].is_array()),
        format!(
            "an unsupported revision is -32022 with the supported ones: {}",
            describe(refused.as_ref())
        ),
    );
    // No opening exchange in this revision: asked for one statelessly, a
    // server refuses. The revision leaves the code to the server.
    let mut hello = meta(STATELESS);
    hello["protocolVersion"] = json!(SESSIONED);
    hello["capabilities"] = json!({});
    let hello = session.ask(9, "initialize", hello);
    report.prefer(
        "stateless.no-initialize",
        hello
            .as_ref()
            .is_some_and(|answer| answer.get("error").is_some()),
        format!(
            "{STATELESS} has no opening exchange; initialize naming it should be an error: {}",
            describe(hello.as_ref())
        ),
    );
    // The client's capabilities are required on every request; one without
    // them is malformed.
    let bare = session.ask(
        8,
        "tools/list",
        json!({ "_meta": { VERSION_KEY: STATELESS } }),
    );
    report.expect(
        "stateless.client-capabilities",
        code(bare.as_ref()) == Some(-32602),
        format!(
            "a request without the client's capabilities in _meta is refused with -32602: {}",
            describe(bare.as_ref())
        ),
    );
    let mut call = meta(STATELESS);
    call["name"] = json!("callboard_check_no_such_tool");
    call["arguments"] = json!({});
    let missing = session.ask(5, "tools/call", call);
    report.expect(
        "stateless.unknown-tool",
        code(missing.as_ref()) == Some(-32602),
        describe(missing.as_ref()),
    );

    listening(&mut session, report);

    let (exited, _) = session.close(options.patience);
    report.expect(
        "stateless.exits-on-close",
        exited,
        "still running after its input closed",
    );
    Ok(())
}

/// The stateless revision's listening request (`subscriptions/listen`): it
/// is acknowledged by a notification and never answered, the
/// acknowledgement agrees to no more than was asked, and cancelling it ends
/// it without a reply. The resource named does not exist, so nothing is
/// ever announced and nothing the server looks after is touched.
fn listening(session: &mut Session, report: &mut Report) {
    const LISTEN: i64 = 6;
    const AFTER: i64 = 7;
    let asked = json!({
        "toolsListChanged": true,
        "resourceSubscriptions": ["callboard-check://no-such-resource"],
    });
    session.send(
        &json!({ "jsonrpc": "2.0", "id": LISTEN, "method": "subscriptions/listen", "params": {
            "_meta": { VERSION_KEY: STATELESS, CAPABILITIES_KEY: {} },
            "notifications": asked,
        } })
        .to_string(),
    );
    let wait = session.wait;
    let first = session.message(wait);
    if code(first.as_ref()) == Some(-32601) {
        // The revision does not say a server must serve it; one that does
        // not cannot tell a host that anything changed.
        report.add(
            "stateless.listen",
            Verdict::Warn,
            "subscriptions/listen is not served: a host is never told of a change",
        );
        return;
    }
    let acknowledged = first.as_ref().is_some_and(|message| {
        message["method"] == "notifications/subscriptions/acknowledged"
            && message.get("id").is_none()
            && message["params"]["_meta"][SUBSCRIPTION_KEY] == json!(LISTEN)
    });
    report.expect(
        "stateless.listen",
        acknowledged,
        format!(
            "the first thing said of a subscription is its acknowledgement, a notification carrying the request's id: {}",
            describe(first.as_ref())
        ),
    );
    if !acknowledged {
        return;
    }
    let agreed = first
        .as_ref()
        .map(|message| message["params"]["notifications"].clone())
        .unwrap_or(Value::Null);
    let within = agreed.as_object().is_some_and(|agreed| {
        agreed.iter().all(|(kind, value)| match asked.get(kind) {
            // No more resources than were named, and no kind not asked for.
            Some(Value::Array(named)) => value
                .as_array()
                .is_some_and(|uris| uris.iter().all(|uri| named.contains(uri))),
            Some(wanted) => value == wanted,
            None => false,
        })
    });
    report.expect(
        "stateless.listen-filter",
        within,
        format!("the acknowledgement agrees to more than was asked: {agreed}"),
    );

    // Cancelled, a subscription ends without a reply, and the next request
    // is answered as any other.
    session.send(
        &json!({ "jsonrpc": "2.0", "method": "notifications/cancelled", "params": { "requestId": LISTEN } })
            .to_string(),
    );
    session.send(
        &json!({ "jsonrpc": "2.0", "id": AFTER, "method": "tools/list", "params": { "_meta": { VERSION_KEY: STATELESS, CAPABILITIES_KEY: {} } } })
            .to_string(),
    );
    let mut said = Vec::new();
    let quiet = loop {
        match session.message(wait) {
            Some(message) if message.get("id") == Some(&json!(AFTER)) => break said.is_empty(),
            Some(message) => said.push(message),
            None => break false,
        }
    };
    report.expect(
        "stateless.listen-cancelled",
        quiet,
        match said.first() {
            Some(message) => format!(
                "a cancelled subscription says nothing more: {}",
                describe(Some(message))
            ),
            None => "the request after the cancellation went unanswered".to_owned(),
        },
    );
}
