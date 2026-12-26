//! The protocol layer and the stdio loop (SPEC §5, §9.4).
//!
//! Lines are read on the calling thread and never wait on a tool: a tool call
//! is handed to a dispatcher, which runs it on a thread of its own and waits
//! for it up to the deadline. That is what lets `ping` and cancellation be
//! answered while a tool is busy, with no async runtime.

use std::collections::HashMap;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError};
use std::sync::{Arc, Condvar, Mutex};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use serde_json::{Map, Value, json};

use crate::confine::Roots;
use crate::handover::{Carried, Listener};
use crate::product::Product;
use crate::protocol::{
    self as rpc, CAPABILITIES_KEY, SERVER_INFO_KEY, SUBSCRIPTION_KEY, VERSION_KEY,
};
use crate::resource::{Prompt, Resource};
use crate::schema::Schema;
use crate::tool::{Args, Call, Outcome, Refusal, Reply, Tool, code};

type Handler = Arc<dyn Fn(&Args, &Call) -> Reply + Send + Sync>;

/// How tool calls run (SPEC §5.4).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Calls {
    /// One at a time, in arrival order.
    InTurn,
    /// Up to this many at once; replies leave as they finish.
    Together(usize),
}

type Lister = Arc<dyn Fn() -> Vec<Resource> + Send + Sync>;
type Reader = Arc<dyn Fn(&str, &Call) -> Option<Result<String, Refusal>> + Send + Sync>;
type Writer = Arc<dyn Fn(&Map<String, Value>, &Call) -> Result<String, Refusal> + Send + Sync>;

struct Entry {
    tool: Tool,
    schema: Arc<Schema>,
    handler: Handler,
}

/// A local MCP server: a product, its tools, and the protocol around them.
pub struct Server {
    product: Product,
    version: String,
    instructions: String,
    roots: Roots,
    entries: Vec<Entry>,
    calls: Calls,
    deadline: Duration,
    patience: Duration,
    line_limit: usize,
    reply_limit: usize,
    exports: Option<PathBuf>,
    stamp: bool,
    bare_names: bool,
    resources: Option<(Lister, Reader)>,
    prompts: Vec<(Prompt, Writer)>,
    updates: Updates,
    /// Set once a product has taken the handle it announces changes with.
    announces: bool,
    hand_over: HandOver,
    /// Set once a product has taken the handle it hands over with.
    hands_over: bool,
    /// One line is taken at a time, whoever has it: the loop that reads
    /// them, or a hand-over called off giving back what it held.
    turn: Mutex<()>,
}

/// One open `subscriptions/listen` request: its id, which is the
/// subscription's, and the resources it asked to hear about.
struct Stream {
    key: String,
    id: Value,
    uris: Vec<String>,
    /// Whether it was told that a changed tool list is announced.
    tools: bool,
}

/// Writes one line to the host.
type Sink = Box<dyn Fn(&Value) + Send>;

#[derive(Default)]
struct Listening {
    streams: Vec<Stream>,
    /// There only while a host is served.
    sink: Option<Sink>,
}

/// How a product says that a resource changed (revision 2026-07-28,
/// `subscriptions/listen`). Taken from [`Server::updates`] before the server
/// is served, and kept by whatever in the product notices the change.
///
/// A host that sent a listening request naming the resource is sent
/// `notifications/resources/updated`, once per such request; a host that did
/// not is sent nothing. Nothing is kept for later: a change announced while
/// nobody listens is not announced again.
#[derive(Clone, Default)]
pub struct Updates {
    state: Arc<Mutex<Listening>>,
}

impl Updates {
    /// Announces that the resource at `uri` is no longer what a host read.
    pub fn resource_updated(&self, uri: &str) {
        let Ok(listening) = self.state.lock() else {
            return;
        };
        let Some(sink) = &listening.sink else { return };
        for stream in &listening.streams {
            if stream.uris.iter().any(|watched| watched == uri) {
                sink(&json!({
                    "jsonrpc": "2.0",
                    "method": "notifications/resources/updated",
                    "params": { "_meta": { SUBSCRIPTION_KEY: stream.id }, "uri": uri },
                }));
            }
        }
    }

    /// Opens a subscription and acknowledges it. The acknowledgement must be
    /// the first thing said of a subscription, so it is written under the
    /// same lock an announcement takes. With no host attached it is handed
    /// back for the caller to deliver.
    fn open(
        &self,
        id: &Value,
        uris: Vec<String>,
        tools: bool,
        acknowledgement: Value,
    ) -> Option<Value> {
        let Ok(mut listening) = self.state.lock() else {
            return Some(acknowledgement);
        };
        let key = id.to_string();
        listening.streams.retain(|stream| stream.key != key);
        listening.streams.push(Stream {
            key,
            id: id.clone(),
            uris,
            tools,
        });
        match &listening.sink {
            Some(sink) => {
                sink(&acknowledgement);
                None
            }
            None => Some(acknowledgement),
        }
    }

    /// Ends the subscription a cancelled request opened, if it opened one.
    fn close(&self, id: &Value) {
        if let Ok(mut listening) = self.state.lock() {
            let key = id.to_string();
            listening.streams.retain(|stream| stream.key != key);
        }
    }

    fn attach(&self, sink: Sink) {
        if let Ok(mut listening) = self.state.lock() {
            listening.sink = Some(sink);
        }
    }

    /// The host has gone: its subscriptions go with it (the transport
    /// closing ends them, and nothing is sent), and its output is let go.
    fn detach(&self) {
        if let Ok(mut listening) = self.state.lock() {
            listening.streams.clear();
            listening.sink = None;
        }
    }
}

/// How long a host may keep a listing that only changes with the build.
/// What a session agreed, kept so that it can be carried to another server.
struct Session {
    revision: String,
    client: Value,
    capabilities: Value,
    announces_tools: bool,
}

/// Gives back what a called-off hand-over held, through the loop that
/// serves the host.
type Feed = Arc<dyn Fn() + Send + Sync>;

#[derive(Default)]
struct Passing {
    /// Set while holding: how many messages may be held.
    holding: Option<usize>,
    held: Vec<Value>,
    /// Held messages this server is to answer itself.
    backlog: Vec<Value>,
    session: Option<Session>,
    /// The digest of the tool list the host was last given.
    listed: Option<String>,
    /// Whether `listed` came from another server and is yet to be compared.
    carried: bool,
    /// Calls accepted and not yet answered.
    busy: usize,
    /// Tools past their deadline that have not returned.
    lingering: usize,
    /// There only while a host is served.
    feed: Option<Feed>,
}

/// How a product hands a connection to a newer build of itself (SPEC §8.5).
/// Taken from [`Server::hand_over`] before the server is served.
///
/// The product's updater owns the hand-over. This is what it asks the server
/// on the way: to [`hold`](HandOver::hold) what arrives, whether the moment
/// [is quiet](HandOver::is_quiet), and for the [`Carried`] value to start the
/// new build with ([`Server::resume`]). Nothing here knows about updates,
/// files or processes.
#[derive(Clone, Default)]
pub struct HandOver {
    state: Arc<Mutex<Passing>>,
    updates: Updates,
}

/// What became of a message that arrived at a server that may be holding.
enum Kept {
    No,
    Held,
    Full,
}

impl HandOver {
    /// From now on, what arrives is kept and not answered, up to `limit`
    /// messages. Past the limit a request is refused with `-32000`, so that
    /// the host is not left waiting, and a notification is dropped. What is
    /// already being answered is answered.
    pub fn hold(&self, limit: usize) {
        if let Ok(mut state) = self.state.lock() {
            state.holding.get_or_insert(limit);
        }
    }

    /// Whether nothing would be lost by stopping now: no call is waiting or
    /// running, and no tool is still running past its deadline.
    pub fn is_quiet(&self) -> bool {
        self.state
            .lock()
            .is_ok_and(|state| state.busy == 0 && state.lingering == 0)
    }

    /// Waits for a quiet moment. False if none came in time.
    pub fn wait_quiet(&self, patience: Duration) -> bool {
        let until = Instant::now() + patience;
        while !self.is_quiet() {
            if Instant::now() >= until {
                return false;
            }
            thread::sleep(Duration::from_millis(5));
        }
        true
    }

    /// The state of the connection, for the server that takes it over. None
    /// unless the server is holding and the moment is quiet. Taking it
    /// changes nothing: the server goes on holding, and a later value holds
    /// whatever arrived in between.
    pub fn take(&self) -> Option<Carried> {
        let state = self.state.lock().ok()?;
        if state.holding.is_none() || state.busy != 0 || state.lingering != 0 {
            return None;
        }
        let listening = self.updates.state.lock().ok()?;
        let session = state.session.as_ref();
        Some(Carried {
            revision: session.map(|session| session.revision.clone()),
            client: session.map_or(Value::Null, |session| session.client.clone()),
            capabilities: session.map_or(Value::Null, |session| session.capabilities.clone()),
            announces_tools: session.is_some_and(|session| session.announces_tools),
            listening: listening
                .streams
                .iter()
                .map(|stream| Listener {
                    id: stream.id.clone(),
                    resources: stream.uris.clone(),
                    tools: stream.tools,
                })
                .collect(),
            fingerprint: state.listed.clone(),
            held: state.held.iter().chain(&state.backlog).cloned().collect(),
        })
    }

    /// The hand-over is off: the server answers what it held, and carries on.
    pub fn release(&self) {
        let feed = self.state.lock().ok().and_then(|state| state.feed.clone());
        match feed {
            Some(feed) => feed(),
            // Nobody is being served: what was held waits for
            // `Server::handle_resumed`.
            None => drop(self.let_go()),
        }
    }

    /// Stops holding, and makes what was held this server's to answer.
    fn let_go(&self) -> Vec<Value> {
        let Ok(mut state) = self.state.lock() else {
            return Vec::new();
        };
        state.holding = None;
        let held = std::mem::take(&mut state.held);
        state.backlog.extend(held);
        if state.feed.is_some() {
            std::mem::take(&mut state.backlog)
        } else {
            Vec::new()
        }
    }

    fn keep(&self, message: &Value) -> Kept {
        let Ok(mut state) = self.state.lock() else {
            return Kept::No;
        };
        match state.holding {
            None => Kept::No,
            Some(limit) if state.held.len() < limit => {
                state.held.push(message.clone());
                Kept::Held
            }
            Some(_) => Kept::Full,
        }
    }

    fn with<T: Default>(&self, change: impl FnOnce(&mut Passing) -> T) -> T {
        self.state
            .lock()
            .map(|mut state| change(&mut state))
            .unwrap_or_default()
    }
}

const LISTING_TTL: Option<u64> = Some(300_000);
/// A listing that can change between two calls is not kept at all.
const CHANGING_TTL: Option<u64> = Some(0);

/// What a job is to do.
enum Work {
    Tool {
        entry: usize,
        arguments: Map<String, Value>,
    },
    Read {
        uri: String,
    },
    Prompt {
        index: usize,
        arguments: Map<String, Value>,
    },
}

/// What a job produced: a tool's reply, or a plain result or protocol error.
enum Done {
    Tool(Reply),
    Plain(Result<Value, (i64, String)>),
}

/// What became of one call.
struct Ran {
    /// The line to send; none when the host cancelled the call.
    reply: Option<Value>,
    /// Set when the call passed its deadline and its tool has not returned.
    left_running: Option<Receiver<Done>>,
}

/// What one line asks for.
enum Asked {
    /// Nothing to say: a notification, or a blank line.
    Nothing,
    /// Answer now.
    Reply(Value),
    /// Run a tool, then answer.
    Run(Job),
}

struct Job {
    id: Value,
    /// What is running, for a person: the tool's name, or what was read.
    name: String,
    work: Work,
    stateless: bool,
    call: Call,
}

impl Server {
    pub fn new(product: Product) -> Self {
        let updates = Updates::default();
        Self {
            product,
            version: "0.0.0".to_owned(),
            instructions: String::new(),
            roots: Roots::default(),
            entries: Vec::new(),
            calls: Calls::InTurn,
            deadline: Duration::from_secs(200),
            patience: Duration::from_secs(2),
            line_limit: 16 * 1024 * 1024,
            reply_limit: 60_000,
            exports: None,
            stamp: false,
            bare_names: false,
            resources: None,
            prompts: Vec::new(),
            hand_over: HandOver {
                state: Arc::default(),
                updates: updates.clone(),
            },
            updates,
            announces: false,
            hands_over: false,
            turn: Mutex::new(()),
        }
    }

    /// The handle a product hands a connection over with. Taking it is what
    /// makes the server say that a changed tool list is announced, to a
    /// session at its handshake and to a listening request that asks: after
    /// a hand-over the list may be another build's.
    pub fn hand_over(&mut self) -> HandOver {
        self.hands_over = true;
        self.hand_over.clone()
    }

    /// Starts from what another server left: its session, its open listening
    /// requests, and what it held, which this server answers before anything
    /// it reads. The host sends no new `initialize`, and needs none.
    pub fn resume(self, carried: Carried) -> Self {
        if let Ok(mut listening) = self.updates.state.lock() {
            listening.streams = carried
                .listening
                .into_iter()
                .map(|one| Stream {
                    key: one.id.to_string(),
                    id: one.id,
                    uris: one.resources,
                    tools: one.tools,
                })
                .collect();
        }
        let (client, capabilities, announces_tools) = (
            carried.client,
            carried.capabilities,
            carried.announces_tools,
        );
        let session = carried.revision.map(|revision| Session {
            revision,
            client,
            capabilities,
            announces_tools,
        });
        self.hand_over.with(|state| {
            state.session = session;
            state.listed = carried.fingerprint;
            state.carried = true;
            state.backlog = carried.held;
        });
        self
    }

    /// The handle a product announces changed resources with. Taking it is
    /// what makes the server say it can: a host asking statelessly is told
    /// that resource subscriptions are served, and a listening request that
    /// names resources is agreed to (SPEC §5.2).
    pub fn updates(&mut self) -> Updates {
        self.announces = true;
        self.updates.clone()
    }

    /// The product's version, as a host is told it.
    pub fn version(mut self, version: &str) -> Self {
        self.version = version.to_owned();
        self
    }

    /// What a host should know before using the tools.
    pub fn instructions(mut self, text: &str) -> Self {
        self.instructions = text.to_owned();
        self
    }

    /// A directory that path arguments naming `name` are confined to.
    pub fn root(mut self, name: &str, directory: &Path) -> Self {
        self.roots.insert(name, directory);
        self
    }

    pub fn calls(mut self, calls: Calls) -> Self {
        if let Calls::Together(limit) = calls {
            assert!(
                limit > 0,
                "Calls::Together needs at least one call at a time"
            );
        }
        self.calls = calls;
        self
    }

    /// How long a call may run before the host is told it timed out.
    pub fn deadline(mut self, deadline: Duration) -> Self {
        self.deadline = deadline;
        self
    }

    /// How long calls in flight are given to finish once input closes.
    pub fn patience(mut self, patience: Duration) -> Self {
        self.patience = patience;
        self
    }

    /// The longest line accepted from a host, in bytes.
    pub fn line_limit(mut self, bytes: usize) -> Self {
        self.line_limit = bytes;
        self
    }

    /// Replies longer than `characters` are written whole to `directory` and
    /// cut in the reply, with `W_OUTPUT_TRUNCATED` (SPEC §7.3).
    pub fn exports(mut self, directory: &Path, characters: usize) -> Self {
        self.exports = Some(directory.to_owned());
        self.reply_limit = characters;
        self
    }

    /// Ends every tool description with the product's name and version, for
    /// hosts that drop a server's own name and instructions.
    pub fn stamp_descriptions(mut self, stamp: bool) -> Self {
        self.stamp = stamp;
        self
    }

    /// Lets tools keep names without the product's prefix. For a product
    /// whose tool names are already published; a new product takes the prefix.
    pub fn bare_tool_names(mut self) -> Self {
        self.bare_names = true;
        self
    }

    /// Adds a tool. Panics on a name without the product's prefix, a name
    /// used twice, or a path argument naming a root that is not set: a table
    /// that breaks the contract is not built.
    pub fn tool<F>(&mut self, tool: Tool, handler: F) -> &mut Self
    where
        F: Fn(&Args, &Call) -> Outcome + Send + Sync + 'static,
    {
        self.tool_reply(tool, move |args, call| handler(args, call).into())
    }

    /// Adds a tool that answers in the product's own fields ([`Reply`]).
    /// Checked as [`Server::tool`] checks.
    pub fn tool_reply<F>(&mut self, tool: Tool, handler: F) -> &mut Self
    where
        F: Fn(&Args, &Call) -> Reply + Send + Sync + 'static,
    {
        let prefix = self.product.tool_prefix();
        assert!(
            self.bare_names || (tool.name.starts_with(&prefix) && tool.name.len() > prefix.len()),
            "tool \"{}\" must be named {prefix}*",
            tool.name
        );
        assert!(
            self.entries
                .iter()
                .all(|entry| entry.tool.name != tool.name),
            "tool \"{}\" is registered twice",
            tool.name
        );
        if let Schema::Object { properties, .. } = &tool.input {
            for (name, schema) in properties {
                if let Schema::Path { root, .. } = schema {
                    assert!(
                        self.roots.get(root).is_some(),
                        "tool \"{}\": argument \"{name}\" names the root \"{root}\", which is not set; call Server::root first",
                        tool.name
                    );
                }
            }
        }
        let schema = Arc::new(tool.input.clone());
        self.entries.push(Entry {
            tool,
            schema,
            handler: Arc::new(handler),
        });
        self
    }

    /// Serves resources: `list` says what there is now, and `read` returns
    /// one's text, or `None` for an address it does not know. What is
    /// listed may change between calls; nothing is cached here.
    pub fn resources<L, R>(mut self, list: L, read: R) -> Self
    where
        L: Fn() -> Vec<Resource> + Send + Sync + 'static,
        R: Fn(&str, &Call) -> Option<Result<String, Refusal>> + Send + Sync + 'static,
    {
        self.resources = Some((Arc::new(list), Arc::new(read)));
        self
    }

    /// Adds a prompt: `write` returns the message for the arguments given.
    pub fn prompt<F>(&mut self, prompt: Prompt, write: F) -> &mut Self
    where
        F: Fn(&Map<String, Value>, &Call) -> Result<String, Refusal> + Send + Sync + 'static,
    {
        assert!(
            self.prompts
                .iter()
                .all(|(existing, _)| existing.name != prompt.name),
            "prompt \"{}\" is registered twice",
            prompt.name
        );
        self.prompts.push((prompt, Arc::new(write)));
        self
    }

    /// A short digest of the tool list as published. It changes whenever what
    /// a host would be told changes.
    pub fn fingerprint(&self) -> String {
        let listed = self.tools_json().to_string();
        let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
        for byte in listed.bytes() {
            hash ^= u64::from(byte);
            hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
        }
        format!("{hash:016x}")
    }

    fn tools_json(&self) -> Value {
        let stamp = self
            .stamp
            .then(|| format!("{} {}", self.product.name, self.version));
        Value::Array(
            self.entries
                .iter()
                .map(|entry| entry.tool.to_json(stamp.as_deref()))
                .collect(),
        )
    }

    fn server_info(&self) -> Value {
        json!({ "name": self.product.command, "title": self.product.name, "version": self.version })
    }

    /// Whether a change to a resource can reach a host: resources are
    /// served, and the product took the handle that announces them.
    fn announces_resources(&self) -> bool {
        self.resources.is_some() && self.announces
    }

    /// Capabilities are derived from what is served, never declared by hand.
    /// Changes are announced on a listening request, which only the stateless
    /// revision has, so only a host asking statelessly is told of them.
    fn capabilities(&self, stateless: bool) -> Value {
        let mut capabilities = Map::new();
        capabilities.insert("tools".into(), json!({ "listChanged": self.hands_over }));
        if self.resources.is_some() {
            capabilities.insert(
                "resources".into(),
                json!({ "subscribe": stateless && self.announces_resources(), "listChanged": false }),
            );
        }
        if !self.prompts.is_empty() {
            capabilities.insert("prompts".into(), json!({ "listChanged": false }));
        }
        Value::Object(capabilities)
    }

    // ── One line in ─────────────────────────────────────────────────────

    fn ask(&self, line: &str, in_flight: Option<&InFlight>) -> Asked {
        if line.trim().is_empty() {
            return Asked::Nothing;
        }
        let request: Value = match serde_json::from_str(line) {
            Ok(request) => request,
            Err(error) => {
                return Asked::Reply(rpc::error(
                    &Value::Null,
                    rpc::PARSE_ERROR,
                    &format!("Parse error: {error}"),
                ));
            }
        };
        // A batch is an array, and so not a request, in every revision.
        let Some(object) = request.as_object() else {
            return Asked::Reply(rpc::error(
                &Value::Null,
                rpc::INVALID_REQUEST,
                "Invalid request",
            ));
        };
        let id = object.get("id");
        // Holding (SPEC §8.5): kept for whoever serves this host next, and
        // not answered here.
        match self.hand_over.keep(&request) {
            Kept::No => {}
            Kept::Held => return Asked::Nothing,
            Kept::Full => {
                return match id {
                    Some(id) if object.contains_key("method") => Asked::Reply(rpc::error(
                        id,
                        rpc::HANDING_OVER,
                        "The server is handing over to a new build and is holding all it can; ask again",
                    )),
                    _ => Asked::Nothing,
                };
            }
        }
        let Some(method) = object.get("method").and_then(Value::as_str) else {
            return Asked::Reply(rpc::error(
                id.unwrap_or(&Value::Null),
                rpc::INVALID_REQUEST,
                "Invalid request",
            ));
        };
        let empty = Value::Object(Map::new());
        let params = object.get("params").unwrap_or(&empty);

        // No id: a notification. Never answered, and never does work.
        let Some(id) = id else {
            if method == "notifications/cancelled"
                && let Some(request_id) = params.get("requestId")
            {
                // A listening request is cancelled as any request is, and
                // that ends its subscription; no reply is owed for either.
                self.updates.close(request_id);
                if let Some(in_flight) = in_flight {
                    in_flight.cancel(request_id);
                }
            }
            return Asked::Nothing;
        };

        let named = params
            .get("_meta")
            .and_then(|meta| meta.get(VERSION_KEY))
            .and_then(Value::as_str);
        if let Some(revision) = named
            && !rpc::STATELESS_REVISIONS.contains(&revision)
        {
            return Asked::Reply(rpc::error_with(
                id,
                rpc::UNSUPPORTED_REVISION,
                "Unsupported protocol version",
                json!({ "supported": rpc::all_revisions(), "requested": revision }),
            ));
        }
        // A stateless request missing a required field is malformed, and the
        // client's capabilities are required on every one (revision
        // 2026-07-28, which exempts no method).
        if named.is_some()
            && !params
                .get("_meta")
                .and_then(|meta| meta.get(CAPABILITIES_KEY))
                .is_some_and(Value::is_object)
        {
            return Asked::Reply(rpc::error(
                id,
                rpc::INVALID_PARAMS,
                &format!("Every request must carry {CAPABILITIES_KEY} in _meta"),
            ));
        }
        // A probe without a revision is answered in the stateless shape.
        let stateless = named.is_some() || method == "server/discover";
        let finish = |value: Value, ttl_ms: Option<u64>| {
            Asked::Reply(rpc::result(
                id,
                if stateless {
                    self.complete(value, ttl_ms)
                } else {
                    value
                },
            ))
        };

        match method {
            // The stateless revision has no opening exchange, so there
            // `initialize` is a method that does not exist. The revisions
            // that do exist are named, for a host with nothing else to go on.
            "initialize" if named.is_some() => Asked::Reply(rpc::error_with(
                id,
                rpc::METHOD_NOT_FOUND,
                "Method not found: initialize (this revision has no opening exchange)",
                json!({ "supported": rpc::all_revisions() }),
            )),
            "initialize" => {
                let asked = params.get("protocolVersion").and_then(Value::as_str);
                let session = Session {
                    revision: rpc::agreed(asked).to_owned(),
                    client: params.get("clientInfo").cloned().unwrap_or(Value::Null),
                    capabilities: params.get("capabilities").cloned().unwrap_or(Value::Null),
                    announces_tools: self.hands_over,
                };
                self.hand_over.with(|state| state.session = Some(session));
                finish(
                    json!({
                        "protocolVersion": rpc::agreed(asked),
                        "capabilities": self.capabilities(false),
                        "serverInfo": self.server_info(),
                        "instructions": self.instructions,
                    }),
                    None,
                )
            }
            "server/discover" => finish(
                json!({
                    "supportedVersions": rpc::all_revisions(),
                    "capabilities": self.capabilities(true),
                    "instructions": self.instructions,
                }),
                LISTING_TTL,
            ),
            // The stateless revision removed ping; it is answered only before it.
            "ping" if !stateless => finish(json!({}), None),
            // The stateless revision's one long-lived request: it is
            // acknowledged with a notification, not answered, and stays open
            // until the host cancels it or goes. The acknowledgement names
            // only what will be sent: no list changes while the server runs,
            // and the tool list is agreed to only by a server whose product
            // hands over, since the build that takes over may list others.
            "subscriptions/listen" if named.is_some() => {
                let Some(filter) = params.get("notifications").and_then(Value::as_object) else {
                    return Asked::Reply(rpc::error(
                        id,
                        rpc::INVALID_PARAMS,
                        "subscriptions/listen needs notifications",
                    ));
                };
                let mut agreed = Map::new();
                let tools = self.hands_over
                    && filter.get("toolsListChanged").and_then(Value::as_bool) == Some(true);
                if tools {
                    agreed.insert("toolsListChanged".into(), json!(true));
                }
                let mut uris = Vec::new();
                if self.announces_resources()
                    && let Some(asked) = filter
                        .get("resourceSubscriptions")
                        .and_then(Value::as_array)
                {
                    uris = asked
                        .iter()
                        .filter_map(|uri| uri.as_str().map(str::to_owned))
                        .collect();
                    agreed.insert("resourceSubscriptions".into(), json!(uris));
                }
                let acknowledgement = json!({
                    "jsonrpc": "2.0",
                    "method": "notifications/subscriptions/acknowledged",
                    "params": { "_meta": { SUBSCRIPTION_KEY: id }, "notifications": agreed },
                });
                match self.updates.open(id, uris, tools, acknowledgement) {
                    Some(acknowledgement) => Asked::Reply(acknowledgement),
                    None => Asked::Nothing,
                }
            }
            "tools/list" => {
                let listed = self.fingerprint();
                self.hand_over.with(|state| state.listed = Some(listed));
                finish(json!({ "tools": self.tools_json() }), LISTING_TTL)
            }
            "tools/call" => {
                let Some(name) = params.get("name").and_then(Value::as_str) else {
                    return Asked::Reply(rpc::error(
                        id,
                        rpc::INVALID_PARAMS,
                        "tools/call needs a name",
                    ));
                };
                let Some(entry) = self
                    .entries
                    .iter()
                    .position(|entry| entry.tool.name == name)
                else {
                    return Asked::Reply(rpc::error(
                        id,
                        rpc::INVALID_PARAMS,
                        &format!("Unknown tool: {name}"),
                    ));
                };
                // Arguments that are not an object are refused, not treated as empty.
                let arguments = match params.get("arguments") {
                    None | Some(Value::Null) => Map::new(),
                    Some(Value::Object(arguments)) => arguments.clone(),
                    Some(_) => {
                        let refusal =
                            Refusal::new(code::INVALID_ARGUMENTS, "arguments: expected an object");
                        return Asked::Reply(rpc::result(
                            id,
                            self.tool_result(Err(refusal).into(), stateless),
                        ));
                    }
                };
                Asked::Run(Job {
                    id: id.clone(),
                    name: name.to_owned(),
                    work: Work::Tool { entry, arguments },
                    stateless,
                    call: Call::new(),
                })
            }
            "resources/list" if self.resources.is_some() => {
                let listed = self
                    .resources
                    .as_ref()
                    .map(|(list, _)| list())
                    .unwrap_or_default();
                let listed: Vec<Value> = listed.iter().map(Resource::to_json).collect();
                finish(json!({ "resources": listed }), CHANGING_TTL)
            }
            "resources/templates/list" if self.resources.is_some() => {
                finish(json!({ "resourceTemplates": [] }), LISTING_TTL)
            }
            "resources/read" if self.resources.is_some() => {
                let Some(uri) = params.get("uri").and_then(Value::as_str) else {
                    return Asked::Reply(rpc::error(
                        id,
                        rpc::INVALID_PARAMS,
                        "resources/read needs a uri",
                    ));
                };
                Asked::Run(Job {
                    id: id.clone(),
                    name: uri.to_owned(),
                    work: Work::Read {
                        uri: uri.to_owned(),
                    },
                    stateless,
                    call: Call::new(),
                })
            }
            "prompts/list" if !self.prompts.is_empty() => {
                let listed: Vec<Value> = self
                    .prompts
                    .iter()
                    .map(|(prompt, _)| prompt.to_json())
                    .collect();
                finish(json!({ "prompts": listed }), LISTING_TTL)
            }
            "prompts/get" if !self.prompts.is_empty() => {
                let name = params
                    .get("name")
                    .and_then(Value::as_str)
                    .unwrap_or_default();
                let Some(index) = self
                    .prompts
                    .iter()
                    .position(|(prompt, _)| prompt.name == name)
                else {
                    return Asked::Reply(rpc::error(
                        id,
                        rpc::INVALID_PARAMS,
                        &format!("Unknown prompt: {name}"),
                    ));
                };
                let arguments = params
                    .get("arguments")
                    .and_then(Value::as_object)
                    .cloned()
                    .unwrap_or_default();
                if let Some(missing) = self.prompts[index]
                    .0
                    .arguments
                    .iter()
                    .find(|a| a.required && !arguments.contains_key(&a.name))
                {
                    return Asked::Reply(rpc::error(
                        id,
                        rpc::INVALID_PARAMS,
                        &format!("{name} needs \"{}\"", missing.name),
                    ));
                }
                Asked::Run(Job {
                    id: id.clone(),
                    name: name.to_owned(),
                    work: Work::Prompt { index, arguments },
                    stateless,
                    call: Call::new(),
                })
            }
            _ => Asked::Reply(rpc::error(
                id,
                rpc::METHOD_NOT_FOUND,
                &format!("Method not found: {method}"),
            )),
        }
    }

    /// A stateless result says it is complete and who answered, and a
    /// listing or a read says how long it may be kept (revision 2026-07-28:
    /// `resultType` on every result; `ttlMs` and `cacheScope` on discover,
    /// the listings and `resources/read`, and on nothing else).
    fn complete(&self, value: Value, ttl_ms: Option<u64>) -> Value {
        let mut object = match value {
            Value::Object(object) => object,
            _ => Map::new(),
        };
        object.insert("resultType".into(), json!("complete"));
        let meta = object.entry("_meta").or_insert_with(|| json!({}));
        if let Some(meta) = meta.as_object_mut() {
            meta.insert(SERVER_INFO_KEY.into(), self.server_info());
        }
        if let Some(ttl_ms) = ttl_ms {
            object.insert("ttlMs".into(), json!(ttl_ms));
            object.insert("cacheScope".into(), json!("private"));
        }
        Value::Object(object)
    }

    // ── One tool call ───────────────────────────────────────────────────

    /// Turns what a job produced into the line to send.
    fn answer(&self, job: &Job, done: Done) -> Value {
        match done {
            Done::Tool(reply) => rpc::result(&job.id, self.tool_result(reply, job.stateless)),
            Done::Plain(Ok(value)) => {
                // A read may be kept no time at all: what it reads can change.
                let ttl = matches!(job.work, Work::Read { .. }).then_some(0);
                rpc::result(
                    &job.id,
                    if job.stateless {
                        self.complete(value, ttl)
                    } else {
                        value
                    },
                )
            }
            Done::Plain(Err((code, message))) => rpc::error(&job.id, code, &message),
        }
    }

    /// A failure of the kit's own, in the shape of what was asked: a refusal
    /// for a tool call, a protocol error for anything else.
    fn failure(job: &Job, refusal: Refusal) -> Done {
        match job.work {
            Work::Tool { .. } => Done::Tool(Err(refusal).into()),
            _ => Done::Plain(Err((rpc::INTERNAL_ERROR, refusal.to_string()))),
        }
    }

    /// Checks a tool's arguments, runs the work on a thread of its own, and
    /// waits for it up to the deadline.
    fn run(self: &Arc<Self>, job: &Job) -> Ran {
        let finished_now = |done: Done| Ran {
            reply: Some(self.answer(job, done)),
            left_running: None,
        };
        let call = job.call.clone();
        let work: Box<dyn FnOnce() -> Done + Send> = match &job.work {
            Work::Tool { entry, arguments } => {
                let entry = &self.entries[*entry];
                if let Err(refusal) = entry
                    .schema
                    .validate(&Value::Object(arguments.clone()), "arguments")
                {
                    return finished_now(Done::Tool(Err(refusal).into()));
                }
                let args = Args::new(
                    arguments.clone(),
                    entry.schema.clone(),
                    Arc::new(self.roots.clone()),
                );
                let handler = entry.handler.clone();
                Box::new(move || Done::Tool(handler(&args, &call)))
            }
            Work::Read { uri } => {
                let Some((list, read)) = self.resources.clone() else {
                    return finished_now(Done::Plain(Err((
                        rpc::METHOD_NOT_FOUND,
                        "No resources".into(),
                    ))));
                };
                let uri = uri.clone();
                Box::new(move || {
                    Done::Plain(match read(&uri, &call) {
                        None => Err((rpc::INVALID_PARAMS, format!("Unknown resource: {uri}"))),
                        Some(Err(refusal)) => Err((rpc::INTERNAL_ERROR, refusal.to_string())),
                        Some(Ok(text)) => {
                            let mime = list()
                                .into_iter()
                                .find(|resource| resource.uri == uri)
                                .map_or_else(
                                    || "text/plain".to_owned(),
                                    |resource| resource.mime_type,
                                );
                            Ok(
                                json!({ "contents": [{ "uri": uri, "mimeType": mime, "text": text }] }),
                            )
                        }
                    })
                })
            }
            Work::Prompt { index, arguments } => {
                let (prompt, write) = &self.prompts[*index];
                let (description, write, arguments) =
                    (prompt.description.clone(), write.clone(), arguments.clone());
                Box::new(move || {
                    Done::Plain(match write(&arguments, &call) {
                        Err(refusal) => Err((rpc::INTERNAL_ERROR, refusal.to_string())),
                        Ok(text) => Ok(json!({
                            "description": description,
                            "messages": [{ "role": "user", "content": { "type": "text", "text": text } }],
                        })),
                    })
                })
            }
        };

        let (done, finished) = mpsc::channel();
        let name = job.name.clone();
        thread::Builder::new()
            .name(name.clone())
            .spawn(move || {
                // A panic is caught and answered, not the end of the session.
                let _ = done.send(catch_unwind(AssertUnwindSafe(work)).map_err(|panic| {
                    panic
                        .downcast_ref::<String>()
                        .map(String::as_str)
                        .or_else(|| panic.downcast_ref::<&str>().copied())
                        .unwrap_or("a panic")
                        .to_owned()
                }));
            })
            .expect("a thread for the call");

        match finished.recv_timeout(self.deadline) {
            // A cancelled call sends no reply.
            Ok(_) if job.call.is_cancelled() => Ran {
                reply: None,
                left_running: None,
            },
            Ok(Ok(done)) => finished_now(done),
            Ok(Err(why)) => finished_now(Self::failure(
                job,
                Refusal::new(
                    code::INTERNAL,
                    &format!("{} failed unexpectedly ({why})", job.name),
                ),
            )),
            Err(RecvTimeoutError::Timeout) => {
                // Tell the work to stop. If the flag was already set, the host
                // cancelled first and wants no reply.
                let cancelled_first = job.call.cancelled.swap(true, Ordering::SeqCst);
                let refusal = Refusal::new(
                    code::TIMEOUT,
                    &format!(
                        "{} did not finish within {} s",
                        job.name,
                        self.deadline.as_secs()
                    ),
                );
                let (relay, left_running) = mpsc::channel();
                // Answered, and yet not over: no moment is quiet until the
                // tool has returned.
                let hand_over = self.hand_over.clone();
                hand_over.with(|state| state.lingering += 1);
                thread::spawn(move || {
                    let done = finished.recv();
                    hand_over.with(|state| state.lingering -= 1);
                    if let Ok(Ok(done)) = done {
                        let _ = relay.send(done);
                    }
                });
                Ran {
                    reply: (!cancelled_first)
                        .then(|| self.answer(job, Self::failure(job, refusal))),
                    left_running: Some(left_running),
                }
            }
            Err(RecvTimeoutError::Disconnected) => finished_now(Self::failure(
                job,
                Refusal::new(
                    code::INTERNAL,
                    &format!("{} ended without an answer", job.name),
                ),
            )),
        }
    }

    /// The Envelope, sent twice on purpose: as structured content and as text,
    /// because hosts differ in which they pass to the model (SPEC §7.1).
    fn tool_result(&self, reply: Reply, stateless: bool) -> Value {
        let is_error = reply.failed;
        let mut fields = Map::new();
        fields.insert("ok".into(), json!(!is_error));
        fields.extend(reply.fields.into_iter().filter(|(key, _)| key != "ok"));
        let mut envelope = Value::Object(fields);
        let printed = serde_json::to_string_pretty(&envelope).unwrap_or_default();
        let mut text = reply.text.unwrap_or_else(|| printed.clone());
        if !is_error
            && let Some(directory) = &self.exports
            && text.chars().count() > self.reply_limit
            && let Some(path) = self.export(directory, &printed)
        {
            let kept: String = text.chars().take(self.reply_limit).collect();
            envelope = json!({
                "ok": true,
                "warnings": [{ "code": code::OUTPUT_TRUNCATED, "path": path, "characters": text.chars().count() }],
                "truncated": kept,
            });
            text = serde_json::to_string_pretty(&envelope).unwrap_or_default();
        }
        // Structured content came with revision 2025-06-18: a session that
        // agreed an earlier one is sent the text alone. Outside a session the
        // newest revision answers, and it has the field.
        let structured = stateless
            || self.hand_over.state.lock().is_ok_and(|state| {
                state
                    .session
                    .as_ref()
                    .is_none_or(|session| session.revision.as_str() >= "2025-06-18")
            });
        let mut result = json!({ "content": [{ "type": "text", "text": text }] });
        if structured {
            result["structuredContent"] = envelope;
        }
        result["isError"] = json!(is_error);
        if stateless {
            self.complete(result, None)
        } else {
            result
        }
    }

    fn export(&self, directory: &Path, text: &str) -> Option<String> {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        std::fs::create_dir_all(directory).ok()?;
        let stamp = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .ok()?
            .as_millis();
        let number = NEXT.fetch_add(1, Ordering::Relaxed);
        let path = directory.join(format!(
            "{}-reply-{stamp}-{number}.json",
            self.product.command
        ));
        std::fs::write(&path, text).ok()?;
        Some(path.to_string_lossy().into_owned())
    }

    // ── Serving ─────────────────────────────────────────────────────────

    /// Answers one line, running any tool call before returning. For tests
    /// and for a product's own command line; a host is served by [`serve`].
    ///
    /// [`serve`]: Server::serve
    pub fn handle_line(self: &Arc<Self>, line: &str) -> Option<String> {
        match self.ask(line, None) {
            Asked::Nothing => None,
            Asked::Reply(reply) => Some(reply.to_string()),
            Asked::Run(job) => {
                self.hand_over.with(|state| state.busy += 1);
                let ran = self.run(&job);
                self.hand_over.with(|state| state.busy -= 1);
                ran.reply.map(|reply| reply.to_string())
            }
        }
    }

    /// What a server says before it is asked anything more: that the tool
    /// list changed, if it took over from a server whose host was given a
    /// different one, and then the answers to what was held. Empty for a
    /// server that took nothing over and held nothing. For tests and for a
    /// product's own command line, beside [`handle_line`]; [`serve`] says
    /// the same by itself.
    ///
    /// [`handle_line`]: Server::handle_line
    /// [`serve`]: Server::serve
    pub fn handle_resumed(self: &Arc<Self>) -> Vec<String> {
        let mut lines: Vec<String> = self.notices().iter().map(Value::to_string).collect();
        let waiting = self
            .hand_over
            .with(|state| std::mem::take(&mut state.backlog));
        lines.extend(
            waiting
                .iter()
                .filter_map(|message| self.handle_line(&message.to_string())),
        );
        lines
    }

    /// Tells the host that the tool list is not the one it was given, on the
    /// paths its revision allows: a session that was told at its handshake
    /// that this is announced, and each listening request that asked for it
    /// and was told the same. A host that never asked for the list holds none
    /// to be stale, and is told nothing.
    fn notices(&self) -> Vec<Value> {
        let now = self.fingerprint();
        let (stale, session) = self.hand_over.with(|state| {
            let carried = std::mem::take(&mut state.carried);
            let stale = carried && state.listed.as_ref().is_some_and(|was| *was != now);
            let session = state
                .session
                .as_ref()
                .is_some_and(|session| session.announces_tools);
            (stale, session)
        });
        if !stale {
            return Vec::new();
        }
        let mut notices = Vec::new();
        if session {
            notices.push(json!({ "jsonrpc": "2.0", "method": "notifications/tools/list_changed" }));
        }
        if let Ok(listening) = self.updates.state.lock() {
            notices.extend(
                listening
                    .streams
                    .iter()
                    .filter(|stream| stream.tools)
                    .map(|stream| {
                        json!({
                            "jsonrpc": "2.0",
                            "method": "notifications/tools/list_changed",
                            "params": { "_meta": { SUBSCRIPTION_KEY: stream.id } },
                        })
                    }),
            );
        }
        // Told once. A host that could not be told still holds the old list.
        if !notices.is_empty() {
            self.hand_over.with(|state| state.listed = Some(now));
        }
        notices
    }

    /// Serves a host on standard input and output until input closes.
    /// Nothing but protocol is ever written to standard output.
    pub fn serve_stdio(self) -> io::Result<()> {
        self.serve(io::stdin(), io::stdout())
    }

    /// Serves a host on any pair of streams until `input` ends.
    pub fn serve<R, W>(self, input: R, output: W) -> io::Result<()>
    where
        R: Read,
        W: Write + Send + 'static,
    {
        let server = Arc::new(self);
        let output = Arc::new(Mutex::new(output));
        // Announcements leave by the same lock as replies, a line at a time.
        server.updates.attach(Box::new({
            let output = output.clone();
            move |line| {
                let _ = write_line(&output, line);
            }
        }));
        let in_flight = InFlight::default();
        let (queue, jobs) = mpsc::channel::<Job>();
        let jobs = Arc::new(Mutex::new(jobs));

        let dispatchers = match server.calls {
            Calls::InTurn => 1,
            Calls::Together(limit) => limit,
        };
        for number in 0..dispatchers {
            let (server, jobs, output, in_flight) = (
                server.clone(),
                jobs.clone(),
                output.clone(),
                in_flight.clone(),
            );
            thread::Builder::new()
                .name(format!("dispatch-{number}"))
                .spawn(move || dispatch(&server, &jobs, &output, &in_flight))?;
        }

        // What one line asked for is done here, whoever read the line.
        let accept: Arc<dyn Fn(Asked) -> io::Result<()> + Send + Sync> = Arc::new({
            let (server, output, in_flight) = (server.clone(), output.clone(), in_flight.clone());
            move |asked| {
                match asked {
                    Asked::Nothing => {}
                    Asked::Reply(reply) => write_line(&output, &reply)?,
                    Asked::Run(job) => {
                        in_flight.begin(&job);
                        server.hand_over.with(|state| state.busy += 1);
                        // The dispatchers live as long as the queue; a failed
                        // send means none is left, which cannot happen here.
                        let _ = queue.send(job);
                    }
                }
                Ok(())
            }
        });

        // A server that took a connection over has things to say before it
        // reads anything; one that did not says nothing here.
        for notice in server.notices() {
            write_line(&output, &notice)?;
        }
        let waiting = server
            .hand_over
            .with(|state| std::mem::take(&mut state.backlog));
        for message in waiting {
            accept(server.ask(&message.to_string(), Some(&in_flight)))?;
        }
        // A hand-over called off gives back what it held, in order and
        // ahead of whatever is read next.
        let feed: Feed = Arc::new({
            let (server, accept, in_flight) = (server.clone(), accept.clone(), in_flight.clone());
            move || {
                let _turn = server.turn.lock();
                for message in server.hand_over.let_go() {
                    let _ = accept(server.ask(&message.to_string(), Some(&in_flight)));
                }
            }
        });
        server.hand_over.with(|state| state.feed = Some(feed));

        let mut input = BufReader::new(input);
        let mut buffer = Vec::new();
        let mut read = || -> io::Result<()> {
            loop {
                let line = read_line(&mut input, &mut buffer, server.line_limit)?;
                let _turn = server.turn.lock();
                let asked = match line {
                    Line::End => return Ok(()),
                    Line::TooLong => Asked::Reply(rpc::error(
                        &Value::Null,
                        rpc::PARSE_ERROR,
                        &format!(
                            "Parse error: a line is limited to {} bytes",
                            server.line_limit
                        ),
                    )),
                    Line::Text => match std::str::from_utf8(&buffer) {
                        Ok(line) => server.ask(line, Some(&in_flight)),
                        Err(_) => Asked::Reply(rpc::error(
                            &Value::Null,
                            rpc::PARSE_ERROR,
                            "Parse error: not UTF-8",
                        )),
                    },
                };
                accept(asked)?;
            }
        };
        let read = read();

        // Input closed: the host is going. Calls in flight get a moment to
        // finish, then are told to stop, and the server returns either way.
        // Letting go of the two things that hold the queue ends it.
        server.hand_over.with(|state| state.feed = None);
        drop(accept);
        read?;
        in_flight.wait_until_idle(server.patience);
        in_flight.cancel_all();
        server.updates.detach();
        Ok(())
    }
}

fn dispatch<W: Write>(
    server: &Arc<Server>,
    jobs: &Arc<Mutex<Receiver<Job>>>,
    output: &Arc<Mutex<W>>,
    in_flight: &InFlight,
) {
    // A call that passed its deadline while its tool kept running. In turn
    // means no tool starts beside another, so the next call waits for it, and
    // is refused rather than started if it outlasts that call's deadline too.
    let mut runaway: Option<(String, Receiver<Done>)> = None;
    loop {
        // Holding the lock while waiting is the queue: whoever holds it takes
        // the next job, and the others wait their turn for the lock.
        let job = match jobs.lock() {
            Ok(jobs) => jobs.recv(),
            Err(_) => return,
        };
        let Ok(job) = job else { return };
        if let Some((name, finished)) = &runaway {
            if matches!(
                finished.recv_timeout(server.deadline),
                Err(RecvTimeoutError::Timeout)
            ) {
                let refusal = Refusal::new(
                    code::BUSY,
                    &format!("An earlier call to {name} is still running."),
                )
                .hint("Try again later.");
                in_flight.end(&job);
                if !job.call.is_cancelled() {
                    let _ =
                        write_line(output, &server.answer(&job, Server::failure(&job, refusal)));
                }
                server.hand_over.with(|state| state.busy -= 1);
                continue;
            }
            runaway = None;
        }
        let ran = server.run(&job);
        in_flight.end(&job);
        if let Some(reply) = ran.reply {
            let _ = write_line(output, &reply);
        }
        // Quiet only once the reply is on its way: a hand-over must not
        // come between a call and its answer.
        server.hand_over.with(|state| state.busy -= 1);
        if server.calls == Calls::InTurn
            && let Some(finished) = ran.left_running
        {
            runaway = Some((job.name.clone(), finished));
        }
    }
}

fn write_line<W: Write>(output: &Arc<Mutex<W>>, reply: &Value) -> io::Result<()> {
    let mut output = output
        .lock()
        .map_err(|_| io::Error::other("the output lock was poisoned"))?;
    // One write per line, so replies from different calls never interleave.
    let mut line = reply.to_string();
    line.push('\n');
    output.write_all(line.as_bytes())?;
    output.flush()
}

/// Each accepted call's cancellation flag, by request id.
type Flags = HashMap<String, Arc<AtomicBool>>;

/// The calls that have been accepted and not yet answered.
#[derive(Clone, Default)]
struct InFlight {
    state: Arc<(Mutex<Flags>, Condvar)>,
}

impl InFlight {
    fn key(id: &Value) -> String {
        id.to_string()
    }

    fn begin(&self, job: &Job) {
        if let Ok(mut calls) = self.state.0.lock() {
            calls.insert(Self::key(&job.id), job.call.cancelled.clone());
        }
    }

    fn end(&self, job: &Job) {
        if let Ok(mut calls) = self.state.0.lock() {
            calls.remove(&Self::key(&job.id));
            self.state.1.notify_all();
        }
    }

    fn cancel(&self, id: &Value) {
        if let Ok(calls) = self.state.0.lock()
            && let Some(cancelled) = calls.get(&Self::key(id))
        {
            cancelled.store(true, Ordering::SeqCst);
        }
    }

    fn cancel_all(&self) {
        if let Ok(calls) = self.state.0.lock() {
            for cancelled in calls.values() {
                cancelled.store(true, Ordering::SeqCst);
            }
        }
    }

    fn wait_until_idle(&self, patience: Duration) {
        let until = Instant::now() + patience;
        let Ok(mut calls) = self.state.0.lock() else {
            return;
        };
        while !calls.is_empty() {
            let Some(left) = until.checked_duration_since(Instant::now()) else {
                return;
            };
            match self.state.1.wait_timeout(calls, left) {
                Ok((next, _)) => calls = next,
                Err(_) => return,
            }
        }
    }
}

enum Line {
    /// `buffer` holds one line, without its line ending.
    Text,
    /// The line was over the limit and has been skipped whole.
    TooLong,
    End,
}

/// Reads one line into `buffer`, never holding more than `limit` bytes of it.
fn read_line<R: Read>(
    input: &mut BufReader<R>,
    buffer: &mut Vec<u8>,
    limit: usize,
) -> io::Result<Line> {
    buffer.clear();
    let mut too_long = false;
    let mut read_any = false;
    loop {
        let available = match input.fill_buf() {
            Ok(available) => available,
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            Err(error) => return Err(error),
        };
        if available.is_empty() {
            if !read_any {
                return Ok(Line::End);
            }
            break;
        }
        read_any = true;
        let (taken, ended) = match available.iter().position(|byte| *byte == b'\n') {
            Some(at) => (at + 1, true),
            None => (available.len(), false),
        };
        let content = if ended {
            &available[..taken - 1]
        } else {
            &available[..taken]
        };
        if !too_long {
            if buffer.len() + content.len() > limit {
                too_long = true;
                buffer.clear();
            } else {
                buffer.extend_from_slice(content);
            }
        }
        input.consume(taken);
        if ended {
            break;
        }
    }
    if too_long {
        return Ok(Line::TooLong);
    }
    if buffer.last() == Some(&b'\r') {
        buffer.pop();
    }
    Ok(Line::Text)
}
