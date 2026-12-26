//! The tool contract (SPEC §6, §7): what a tool declares, how its code reads
//! its arguments, and the one shape its answer takes.

use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use serde_json::{Map, Value, json};

use crate::confine::Roots;
use crate::schema::Schema;

/// The codes the kit itself produces (SPEC Appendix B). A product adds its
/// own with the same two prefixes.
pub mod code {
    pub const INVALID_ARGUMENTS: &str = "E_INVALID_ARGUMENTS";
    pub const PATH_OUTSIDE_ROOT: &str = "E_PATH_OUTSIDE_ROOT";
    pub const TIMEOUT: &str = "E_TIMEOUT";
    pub const INTERNAL: &str = "E_INTERNAL";
    pub const BUSY: &str = "E_BUSY";
    pub const OUTPUT_TRUNCATED: &str = "W_OUTPUT_TRUNCATED";
}

/// A tool could not do what was asked. A refusal is an answer: it reaches the
/// host as a tool result marked as an error, where the model can read it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Refusal {
    /// A stable word a program can match.
    pub code: String,
    /// One sentence, for the model.
    pub error: String,
    /// What to do next; may be empty.
    pub hint: String,
}

impl Refusal {
    pub fn new(code: &str, error: &str) -> Self {
        Self {
            code: code.to_owned(),
            error: error.to_owned(),
            hint: String::new(),
        }
    }

    pub fn hint(mut self, hint: &str) -> Self {
        self.hint = hint.to_owned();
        self
    }

    /// `{ok: false, code, error, hint}`, in that order.
    pub fn envelope(&self) -> Value {
        json!({ "ok": false, "code": self.code, "error": self.error, "hint": self.hint })
    }
}

impl std::fmt::Display for Refusal {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}: {}", self.code, self.error)
    }
}

impl std::error::Error for Refusal {}

/// What a tool returns: its own fields, or a refusal.
pub type Outcome = Result<Value, Refusal>;

/// A tool's answer in the product's own fields, for a product whose results
/// are richer than a refusal's three: a list of diagnostics, say, or a text
/// meant to be read as it is. The kit still puts `ok` first, so every reply
/// can be told apart the same way.
#[derive(Debug, Clone, PartialEq)]
pub struct Reply {
    /// The product's fields. `ok` is the kit's and is set from `failed`.
    pub fields: Map<String, Value>,
    /// What the host shows as text; the fields, printed, when absent.
    pub text: Option<String>,
    /// True marks the result as an error for the host.
    pub failed: bool,
}

impl Reply {
    fn with(fields: Value, failed: bool) -> Self {
        let fields = match fields {
            Value::Object(fields) => fields,
            other => Map::from_iter([("value".to_owned(), other)]),
        };
        Self {
            fields,
            text: None,
            failed,
        }
    }

    /// The tool did what was asked.
    pub fn done(fields: Value) -> Self {
        Self::with(fields, false)
    }

    /// The tool could not; `fields` say why, in the product's own shape.
    pub fn failed(fields: Value) -> Self {
        Self::with(fields, true)
    }

    /// The text a host shows, instead of the fields printed.
    pub fn text(mut self, text: &str) -> Self {
        self.text = Some(text.to_owned());
        self
    }
}

impl From<Outcome> for Reply {
    fn from(outcome: Outcome) -> Self {
        match outcome {
            Ok(fields) => Reply::done(fields),
            Err(refusal) => Reply::failed(
                json!({ "code": refusal.code, "error": refusal.error, "hint": refusal.hint }),
            ),
        }
    }
}

/// The four declarations a tool makes about itself. Hosts use them to decide
/// what to run without asking, so each is a promise the product must keep.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Hints {
    pub read_only: bool,
    pub destructive: bool,
    pub idempotent: bool,
    pub open_world: bool,
}

impl Hints {
    pub fn to_json(self) -> Value {
        json!({
            "readOnlyHint": self.read_only,
            "destructiveHint": self.destructive,
            "idempotentHint": self.idempotent,
            "openWorldHint": self.open_world,
        })
    }
}

/// The common combinations of hints, by meaning (SPEC §6.2).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    /// Looks at the product's own state.
    Read,
    /// Looks at something outside it: a web page, someone else's message.
    ReadWorld,
    /// Alters the product's own state, recoverably.
    Change,
    /// Does something in the world: a click, a send.
    Act,
    /// Cannot be taken back.
    Destroy,
}

impl Kind {
    pub fn hints(self) -> Hints {
        let (read_only, destructive, idempotent, open_world) = match self {
            Kind::Read => (true, false, true, false),
            Kind::ReadWorld => (true, false, true, true),
            Kind::Change => (false, false, false, false),
            Kind::Act => (false, false, false, true),
            Kind::Destroy => (false, true, false, false),
        };
        Hints {
            read_only,
            destructive,
            idempotent,
            open_world,
        }
    }
}

/// One entry in a server's catalogue. There is no default for the hints: a
/// tool that does not say what kind it is cannot be built.
#[derive(Debug, Clone, PartialEq)]
pub struct Tool {
    pub name: String,
    pub title: String,
    pub description: String,
    pub hints: Hints,
    pub input: Schema,
}

impl Tool {
    /// A tool with no arguments; add them with [`Tool::input`].
    pub fn new(name: &str, title: &str, description: &str, kind: Kind) -> Self {
        Self::with_hints(name, title, description, kind.hints())
    }

    /// For a combination the named kinds do not cover.
    pub fn with_hints(name: &str, title: &str, description: &str, hints: Hints) -> Self {
        assert!(!title.trim().is_empty(), "tool {name} needs a title");
        assert!(
            !description.trim().is_empty(),
            "tool {name} needs a description"
        );
        Self {
            name: name.to_owned(),
            title: title.to_owned(),
            description: description.to_owned(),
            hints,
            input: Schema::object(),
        }
    }

    /// The shape of the arguments. Must be an object schema.
    pub fn input(mut self, schema: Schema) -> Self {
        assert!(
            matches!(schema, Schema::Object { .. } | Schema::Given { .. }),
            "tool {}: arguments are an object, so the input schema must be Schema::object()",
            self.name
        );
        self.input = schema;
        self
    }

    /// As listed to a host. `stamp` is appended to the description when set.
    pub(crate) fn to_json(&self, stamp: Option<&str>) -> Value {
        let description = match stamp {
            Some(stamp) => format!("{} ({stamp})", self.description),
            None => self.description.clone(),
        };
        json!({
            "name": self.name,
            "title": self.title,
            "description": description,
            "inputSchema": self.input.to_json(),
            "annotations": self.hints.to_json(),
        })
    }
}

/// One running call. A tool that may take long should look at
/// [`Call::is_cancelled`] between steps and stop when it is true.
#[derive(Debug, Clone)]
pub struct Call {
    pub(crate) cancelled: Arc<AtomicBool>,
}

impl Call {
    pub(crate) fn new() -> Self {
        Self {
            cancelled: Arc::new(AtomicBool::new(false)),
        }
    }

    /// True once the host cancelled the call, went away, or the deadline passed.
    pub fn is_cancelled(&self) -> bool {
        self.cancelled.load(Ordering::SeqCst)
    }
}

/// A call's arguments, already checked against the tool's schema. Every
/// accessor returns a typed value or the refusal the schema check would give.
#[derive(Debug, Clone)]
pub struct Args {
    values: Map<String, Value>,
    schema: Arc<Schema>,
    roots: Arc<Roots>,
}

impl Args {
    pub(crate) fn new(values: Map<String, Value>, schema: Arc<Schema>, roots: Arc<Roots>) -> Self {
        Self {
            values,
            schema,
            roots,
        }
    }

    pub fn has(&self, key: &str) -> bool {
        self.values.contains_key(key)
    }

    /// The raw value, when present.
    pub fn value(&self, key: &str) -> Option<&Value> {
        self.values.get(key)
    }

    fn wrong(key: &str, expected: &str) -> Refusal {
        Refusal::new(
            code::INVALID_ARGUMENTS,
            &format!("arguments.{key}: expected {expected}"),
        )
    }

    fn missing(key: &str) -> Refusal {
        Refusal::new(
            code::INVALID_ARGUMENTS,
            &format!("arguments: missing \"{key}\""),
        )
    }

    pub fn str(&self, key: &str) -> Result<Option<&str>, Refusal> {
        match self.values.get(key) {
            None => Ok(None),
            Some(value) => value
                .as_str()
                .map(Some)
                .ok_or_else(|| Self::wrong(key, "a string")),
        }
    }

    pub fn require_str(&self, key: &str) -> Result<&str, Refusal> {
        self.str(key)?.ok_or_else(|| Self::missing(key))
    }

    pub fn i64(&self, key: &str) -> Result<Option<i64>, Refusal> {
        match self.values.get(key) {
            None => Ok(None),
            Some(value) => value
                .as_i64()
                .map(Some)
                .ok_or_else(|| Self::wrong(key, "an integer")),
        }
    }

    pub fn require_i64(&self, key: &str) -> Result<i64, Refusal> {
        self.i64(key)?.ok_or_else(|| Self::missing(key))
    }

    pub fn f64(&self, key: &str) -> Result<Option<f64>, Refusal> {
        match self.values.get(key) {
            None => Ok(None),
            Some(value) if value.is_number() => Ok(value.as_f64()),
            Some(_) => Err(Self::wrong(key, "a number")),
        }
    }

    pub fn bool(&self, key: &str) -> Result<Option<bool>, Refusal> {
        match self.values.get(key) {
            None => Ok(None),
            Some(value) => value
                .as_bool()
                .map(Some)
                .ok_or_else(|| Self::wrong(key, "true or false")),
        }
    }

    /// A path argument, resolved inside the root its schema names. Only an
    /// argument declared with [`Schema::path`] can be read this way, so a
    /// path is confined by being declared.
    pub fn path(&self, key: &str) -> Result<Option<PathBuf>, Refusal> {
        let Some(Schema::Path { root, .. }) = self.schema.property(key) else {
            return Err(Refusal::new(
                code::INTERNAL,
                &format!("\"{key}\" is not declared as a path in this tool's schema"),
            ));
        };
        match self.str(key)? {
            None => Ok(None),
            Some(relative) => self.roots.confine(root, relative).map(Some),
        }
    }

    /// A path argument resolved inside the root called `root`, for a tool
    /// whose schema was given and so cannot name the root itself.
    pub fn path_in(&self, root: &str, key: &str) -> Result<Option<PathBuf>, Refusal> {
        match self.str(key)? {
            None => Ok(None),
            Some(relative) => self.roots.confine(root, relative).map(Some),
        }
    }

    /// All the arguments as a type of the product's own. A value the type
    /// does not accept is the same refusal a schema check gives.
    pub fn parse<T: serde::de::DeserializeOwned>(&self) -> Result<T, Refusal> {
        serde_json::from_value(Value::Object(self.values.clone()))
            .map_err(|error| Refusal::new(code::INVALID_ARGUMENTS, &format!("arguments: {error}")))
    }

    pub fn require_path(&self, key: &str) -> Result<PathBuf, Refusal> {
        self.path(key)?.ok_or_else(|| Self::missing(key))
    }
}
