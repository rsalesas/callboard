//! Hand-over: what one build of a product's server leaves for the next, so
//! that a host notices nothing but a pause.
//!
//! The kit offers a hook and nothing more. A product that replaces itself
//! while a host is connected asks its server to hold what arrives, waits for
//! a quiet moment, takes a [`Carried`], and starts the new build with it. How
//! it does that, and what it does with the value in between, are the
//! product's: nothing here knows about updates, files or processes.

use serde_json::{Map, Value, json};

/// The format of [`Carried::to_json`].
const FORMAT: u64 = 1;

/// One open listening request of the stateless revision.
#[derive(Debug, Clone, PartialEq)]
pub struct Listener {
    /// The request's id, which is its subscription's.
    pub id: Value,
    /// The resources it asked to hear about.
    pub resources: Vec<String>,
    /// Whether it was told that a changed tool list is announced.
    pub tools: bool,
}

/// The state of a connection, carried from one server to the next.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct Carried {
    /// The revision a session agreed. None: no session was opened, and the
    /// three fields after this one say nothing.
    pub revision: Option<String>,
    /// The host's name and version, as it gave them.
    pub client: Value,
    /// What the host said it can do.
    pub capabilities: Value,
    /// Whether the session was told that a changed tool list is announced.
    pub announces_tools: bool,
    /// The listening requests still open, oldest first.
    pub listening: Vec<Listener>,
    /// The digest of the tool list the host was last given, if it asked.
    pub fingerprint: Option<String>,
    /// What arrived while the server was holding, in the order it arrived.
    pub held: Vec<Value>,
}

impl Carried {
    /// The value as JSON, for a product to keep wherever it likes.
    pub fn to_json(&self) -> Value {
        let mut fields = Map::new();
        fields.insert("handOver".into(), json!(FORMAT));
        if let Some(revision) = &self.revision {
            fields.insert(
                "session".into(),
                json!({
                    "revision": revision,
                    "client": self.client,
                    "capabilities": self.capabilities,
                    "announcesTools": self.announces_tools,
                    "subscriptions": [],
                }),
            );
        }
        let listening: Vec<Value> = self
            .listening
            .iter()
            .map(|one| json!({ "id": one.id, "resources": one.resources, "tools": one.tools }))
            .collect();
        fields.insert("listening".into(), json!(listening));
        if let Some(fingerprint) = &self.fingerprint {
            fields.insert("fingerprint".into(), json!(fingerprint));
        }
        fields.insert("held".into(), json!(self.held));
        Value::Object(fields)
    }

    /// Reads a value back. None if it is in a format this build does not
    /// know: the new build then starts as if for a new host.
    pub fn from_json(value: &Value) -> Option<Self> {
        if value.get("handOver")?.as_u64()? != FORMAT {
            return None;
        }
        let session = value.get("session");
        let field = |name: &str| session.and_then(|session| session.get(name));
        let strings = |list: Option<&Value>| -> Vec<String> {
            list.and_then(Value::as_array)
                .map(|list| {
                    list.iter()
                        .filter_map(|one| one.as_str().map(str::to_owned))
                        .collect()
                })
                .unwrap_or_default()
        };
        let listening = value
            .get("listening")
            .and_then(Value::as_array)
            .map(|list| {
                list.iter()
                    .filter_map(|one| {
                        Some(Listener {
                            id: one.get("id")?.clone(),
                            resources: strings(one.get("resources")),
                            tools: one.get("tools").and_then(Value::as_bool).unwrap_or(false),
                        })
                    })
                    .collect()
            })
            .unwrap_or_default();
        Some(Self {
            revision: field("revision").and_then(Value::as_str).map(str::to_owned),
            client: field("client").cloned().unwrap_or(Value::Null),
            capabilities: field("capabilities").cloned().unwrap_or(Value::Null),
            announces_tools: field("announcesTools")
                .and_then(Value::as_bool)
                .unwrap_or(false),
            listening,
            fingerprint: value
                .get("fingerprint")
                .and_then(Value::as_str)
                .map(str::to_owned),
            held: value
                .get("held")
                .and_then(Value::as_array)
                .cloned()
                .unwrap_or_default(),
        })
    }
}
