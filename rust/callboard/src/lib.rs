//! Callboard for Rust: what a local MCP server needs besides its tools.
//!
//! A product hands a [`Server`] a table of [`Tool`]s and calls
//! [`Server::serve_stdio`]. The kit speaks the protocol, publishes each tool's
//! schema and applies that same schema to every call, keeps path arguments
//! inside their root, and answers every tool call in one shape: the Envelope.
//!
//! ```no_run
//! use callboard::{Kind, Product, Schema, Server, Tool};
//! use serde_json::json;
//!
//! let mut server = Server::new(Product::new("Example", "example", "EXAMPLE"))
//!     .version("1.0.0")
//!     .instructions("Lists things.");
//! server.tool(
//!     Tool::new("example_list", "List items", "Lists the items in a folder.", Kind::Read)
//!         .input(Schema::object().required("folder", Schema::string())),
//!     |args, _call| Ok(json!({ "folder": args.require_str("folder")?, "items": [] })),
//! );
//! server.serve_stdio().unwrap();
//! ```
//!
//! The behaviour is the one written in `docs/SPEC.html` (§5–§7, §9). There is
//! no async runtime here: lines are read on the calling thread and tools run
//! on others, so `ping` and cancellation are answered while a tool is busy.

mod confine;
mod handover;
mod product;
mod protocol;
mod resource;
mod schema;
mod server;
mod tool;

pub use confine::{Roots, confine};
pub use handover::{Carried, Listener};
pub use product::Product;
pub use protocol::{SESSIONED_REVISIONS, STATELESS_REVISIONS};
pub use resource::{Prompt, PromptArgument, Resource};
pub use schema::Schema;
pub use server::{Calls, HandOver, Server, Updates};
pub use tool::{Args, Call, Hints, Kind, Outcome, Refusal, Reply, Tool, code};

pub use serde_json::{Map, Value, json};
