//! Product probes (SPEC §10.2): the calls only a product can supply.
//!
//! The checker never calls a tool on its own account, so whatever needs a
//! real call — that a path out of the root is refused, that a read-only tool
//! changes nothing, that a misspelt argument is turned away — is asked by the
//! product, in a file it ships beside its server:
//!
//! ```json
//! {
//!   "probes": [
//!     { "name": "a parent path is refused",
//!       "params": { "name": "example_read", "arguments": { "file": "../x" } },
//!       "expect": { "result": { "isError": true,
//!                               "structuredContent": { "code": "E_PATH_OUTSIDE_ROOT" } } } }
//!   ],
//!   "slow": { "name": "example_wait", "arguments": { "seconds": 20 } }
//! }
//! ```
//!
//! Each probe is one request and what its reply must be:
//!
//! - `name`: what the finding is called (`probe.<name>`); no two alike.
//! - `method`: `tools/call` unless given.
//! - `params`: the request's parameters, sent as written.
//! - `expect`: at least one of
//!   - `error`: the reply is a protocol error with this code;
//!   - `result`: the reply is a result holding at least this: every key
//!     written must be there with the value written, to any depth; keys
//!     not written are not looked at; an array or a plain value must match
//!     whole;
//!   - `text`: one of the result's text blocks contains this.
//!
//! Probes run in the order written, in one session, after an opening
//! exchange. That is what makes a read-only probe possible: read the state,
//! make the call that must not change it, read the state again and expect
//! the same.
//!
//! `slow` names a call that takes long enough to be overtaken. With it the
//! checker asks whether `ping` is answered while that call runs, and whether
//! the call, once cancelled, is left unanswered. The tool must be one that
//! is safe to start and abandon.
//!
//! A key the checker does not know is an error, not something to ignore: a
//! probe that says `expects` would otherwise pass by expecting nothing.

use std::time::Duration;

use serde_json::{Map, Value, json};

use crate::{Options, Report, SESSIONED, Session, Verdict, code, describe, opening};

/// A product's probes, read and found to mean something.
#[derive(Debug, Clone)]
pub struct Probes {
    probes: Vec<Probe>,
    /// The parameters of a `tools/call` that takes a while.
    slow: Option<Value>,
}

#[derive(Debug, Clone)]
struct Probe {
    name: String,
    method: String,
    params: Value,
    expect: Expect,
}

#[derive(Debug, Clone)]
struct Expect {
    error: Option<i64>,
    result: Option<Value>,
    text: Option<String>,
}

/// The keys of `object`, none of them outside `known`.
fn only<'a>(
    object: &'a Value,
    known: &[&str],
    what: &str,
) -> Result<&'a Map<String, Value>, String> {
    let object = object
        .as_object()
        .ok_or(format!("{what} must be an object"))?;
    match object.keys().find(|key| !known.contains(&key.as_str())) {
        Some(key) => Err(format!(
            "{what} has the unknown key \"{key}\" (known: {})",
            known.join(", ")
        )),
        None => Ok(object),
    }
}

impl Probes {
    /// Reads a file of probes.
    pub fn read(path: &str) -> Result<Self, String> {
        let text = std::fs::read_to_string(path)
            .map_err(|error| format!("could not read {path}: {error}"))?;
        Self::parse(&text).map_err(|problem| format!("{path}: {problem}"))
    }

    /// Reads probes from the text of a file. Anything that could not mean
    /// what its writer intended is an error here, before a server is started.
    pub fn parse(text: &str) -> Result<Self, String> {
        let file: Value =
            serde_json::from_str(text).map_err(|error| format!("not JSON: {error}"))?;
        let top = only(&file, &["probes", "slow"], "the file")?;

        let mut probes: Vec<Probe> = Vec::new();
        let listed = match top.get("probes") {
            None => &Vec::new(),
            Some(listed) => listed.as_array().ok_or("\"probes\" must be an array")?,
        };
        for (index, entry) in listed.iter().enumerate() {
            let what = format!("probe {}", index + 1);
            let entry = only(entry, &["name", "method", "params", "expect"], &what)?;
            let name = entry
                .get("name")
                .and_then(Value::as_str)
                .filter(|name| !name.trim().is_empty())
                .ok_or(format!("{what} needs a name"))?;
            let what = format!("probe \"{name}\"");
            if probes.iter().any(|probe| probe.name == name) {
                return Err(format!("{what} is named twice"));
            }
            let method = match entry.get("method") {
                None => "tools/call",
                Some(method) => method
                    .as_str()
                    .ok_or(format!("{what}: \"method\" must be a string"))?,
            };
            let params = match entry.get("params") {
                None => json!({}),
                Some(params) if params.is_object() => params.clone(),
                Some(_) => return Err(format!("{what}: \"params\" must be an object")),
            };
            let expect = entry
                .get("expect")
                .ok_or(format!("{what} needs \"expect\": what its reply must be"))?;
            let expect = only(
                expect,
                &["error", "result", "text"],
                &format!("{what}: \"expect\""),
            )?;
            let error = match expect.get("error") {
                None => None,
                Some(code) => Some(code.as_i64().ok_or(format!(
                    "{what}: \"error\" must be a whole number, the code expected"
                ))?),
            };
            let text = match expect.get("text") {
                None => None,
                Some(text) => Some(
                    text.as_str()
                        .ok_or(format!("{what}: \"text\" must be a string"))?
                        .to_owned(),
                ),
            };
            let result = expect.get("result").cloned();
            if error.is_none() && result.is_none() && text.is_none() {
                return Err(format!("{what} expects nothing"));
            }
            if error.is_some() && (result.is_some() || text.is_some()) {
                return Err(format!(
                    "{what} expects both an error and a result; a reply is one or the other"
                ));
            }
            probes.push(Probe {
                name: name.to_owned(),
                method: method.to_owned(),
                params,
                expect: Expect {
                    error,
                    result,
                    text,
                },
            });
        }

        let slow = match top.get("slow") {
            None => None,
            Some(slow) => {
                let slow = only(slow, &["name", "arguments"], "\"slow\"")?;
                if !slow.get("name").is_some_and(Value::is_string) {
                    return Err("\"slow\" needs the name of a tool".to_owned());
                }
                if slow
                    .get("arguments")
                    .is_some_and(|arguments| !arguments.is_object())
                {
                    return Err("\"slow\": \"arguments\" must be an object".to_owned());
                }
                Some(Value::Object(slow.clone()))
            }
        };
        Ok(Self { probes, slow })
    }
}

/// Where `actual` does not hold what `expected` asks, if anywhere: every key
/// of an expected object, to any depth; anything else whole.
fn differs(actual: Option<&Value>, expected: &Value, at: &str) -> Option<String> {
    let Some(actual) = actual else {
        return Some(format!("{at}: expected {expected}, got nothing"));
    };
    match (actual, expected) {
        (Value::Object(actual), Value::Object(expected)) => expected
            .iter()
            .find_map(|(key, value)| differs(actual.get(key), value, &format!("{at}.{key}"))),
        _ if actual == expected => None,
        _ => Some(format!("{at}: expected {expected}, got {actual}")),
    }
}

/// The text blocks of a result.
fn texts(result: &Value) -> Vec<&str> {
    result["content"]
        .as_array()
        .map(|blocks| {
            blocks
                .iter()
                .filter(|block| block["type"] == "text")
                .filter_map(|block| block["text"].as_str())
                .collect()
        })
        .unwrap_or_default()
}

/// Why a reply is not what a probe expects, if it is not.
fn judge(expect: &Expect, answer: Option<&Value>) -> Option<String> {
    let Some(reply) = answer else {
        return Some("no answer".to_owned());
    };
    if let Some(expected) = expect.error {
        return (code(answer) != Some(expected))
            .then(|| format!("expected the error {expected}: {}", describe(answer)));
    }
    let Some(result) = reply.get("result") else {
        return Some(format!("expected a result: {}", describe(answer)));
    };
    if let Some(expected) = &expect.result
        && let Some(difference) = differs(Some(result), expected, "result")
    {
        return Some(difference);
    }
    if let Some(expected) = &expect.text
        && !texts(result)
            .iter()
            .any(|text| text.contains(expected.as_str()))
    {
        return Some(format!(
            "no text block contains {expected:?}: {}",
            describe(answer)
        ));
    }
    None
}

/// What the kit's conventions say of a tool's result and this one does not
/// (SPEC §7.1): the Envelope goes out as structured content and as text, and
/// the two agree; a refusal carries a code and a sentence.
fn unconventional(result: &Value) -> Option<&'static str> {
    if !result["isError"].is_boolean() {
        return Some("does not say whether it is an error");
    }
    let structured = &result["structuredContent"];
    if structured.is_object()
        && let Some(printed) = texts(result).first()
        && let Ok(printed) = serde_json::from_str::<Value>(printed)
        && printed.is_object()
        && printed != *structured
    {
        return Some("says one thing as text and another as structured content");
    }
    if result["isError"] == true
        && !(structured["code"].is_string()
            && structured["error"]
                .as_str()
                .is_some_and(|sentence| !sentence.trim().is_empty()))
    {
        return Some("is a refusal without a code and a sentence");
    }
    None
}

fn open(options: &Options) -> Result<Session, String> {
    let mut session = Session::start(options)?;
    session.ask(1, "initialize", opening(SESSIONED));
    session.send(r#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#);
    Ok(session)
}

pub(crate) fn run(options: &Options, probes: &Probes, report: &mut Report) -> Result<(), String> {
    if !probes.probes.is_empty() {
        let mut session = open(options)?;
        let mut called = 0;
        let mut odd = Vec::new();
        for (index, probe) in probes.probes.iter().enumerate() {
            let answer = session.ask(100 + index as i64, &probe.method, probe.params.clone());
            let problem = judge(&probe.expect, answer.as_ref());
            report.expect(
                format!("probe.{}", probe.name),
                problem.is_none(),
                problem.unwrap_or_default(),
            );
            if probe.method == "tools/call"
                && let Some(result) = answer.as_ref().and_then(|answer| answer.get("result"))
            {
                called += 1;
                if let Some(why) = unconventional(result) {
                    odd.push(format!("{} {why}", probe.name));
                }
            }
        }
        if called > 0 {
            report.prefer("probes.envelopes", odd.is_empty(), odd.join("; "));
        }
        session.close(options.patience);
    }
    if let Some(slow) = &probes.slow {
        liveness(options, slow, report)?;
    }
    Ok(())
}

/// With a call that takes a while: `ping` overtakes it, and once cancelled
/// it is never answered (SPEC §5.4).
fn liveness(options: &Options, slow: &Value, report: &mut Report) -> Result<(), String> {
    const CALL: i64 = 2;
    let mut session = open(options)?;
    let wait = session.wait;
    session.send(
        &json!({ "jsonrpc": "2.0", "id": CALL, "method": "tools/call", "params": slow })
            .to_string(),
    );
    session.send(&json!({ "jsonrpc": "2.0", "id": 3, "method": "ping" }).to_string());
    let first = session.answer(wait);
    let overtook = first
        .as_ref()
        .is_some_and(|answer| answer["id"] == json!(3));
    report.prefer(
        "probes.ping-during-call",
        overtook,
        format!(
            "ping was not answered while the slow call ran (the call blocks the reader, or is not slow enough): {}",
            describe(first.as_ref())
        ),
    );
    if !overtook {
        report.add(
            "probes.cancelled-call",
            Verdict::Skip,
            "the slow call was not caught running",
        );
        session.close(options.patience);
        return Ok(());
    }

    session.send(
        &json!({ "jsonrpc": "2.0", "method": "notifications/cancelled", "params": { "requestId": CALL } })
            .to_string(),
    );
    session.send(&json!({ "jsonrpc": "2.0", "id": 4, "method": "ping" }).to_string());
    let mut answered = false;
    let mut alive = false;
    // Up to the ping that followed, and a moment beyond it for a late reply.
    while let Some(answer) = session.answer(if alive {
        wait.min(Duration::from_millis(300))
    } else {
        wait
    }) {
        answered |= answer["id"] == json!(CALL);
        alive |= answer["id"] == json!(4);
    }
    report.prefer(
        "probes.cancelled-call",
        alive && !answered,
        if answered {
            "a cancelled call was answered; no reply is owed and none should be sent"
        } else {
            "after a call was cancelled, the next request went unanswered"
        },
    );
    session.close(options.patience);
    Ok(())
}
