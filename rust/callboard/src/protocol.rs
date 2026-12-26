//! JSON-RPC shapes and the revisions the kit speaks (SPEC §5.1, Appendix B).

use serde_json::{Value, json};

/// Revisions agreed by an `initialize` exchange, preferred first.
pub const SESSIONED_REVISIONS: [&str; 4] = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"];

/// Revisions with no opening exchange: every request names its revision.
pub const STATELESS_REVISIONS: [&str; 1] = ["2026-07-28"];

/// Where a stateless request names its revision, under `params._meta`.
pub(crate) const VERSION_KEY: &str = "io.modelcontextprotocol/protocolVersion";
/// Where a stateless request says what its client can do; required beside
/// the revision on every such request.
pub(crate) const CAPABILITIES_KEY: &str = "io.modelcontextprotocol/clientCapabilities";
pub(crate) const SERVER_INFO_KEY: &str = "io.modelcontextprotocol/serverInfo";
/// Where a notification names the listening request it belongs to.
pub(crate) const SUBSCRIPTION_KEY: &str = "io.modelcontextprotocol/subscriptionId";

pub(crate) const PARSE_ERROR: i64 = -32700;
pub(crate) const INVALID_REQUEST: i64 = -32600;
pub(crate) const METHOD_NOT_FOUND: i64 = -32601;
pub(crate) const INVALID_PARAMS: i64 = -32602;
pub(crate) const INTERNAL_ERROR: i64 = -32603;
pub(crate) const UNSUPPORTED_REVISION: i64 = -32022;
/// A request refused because the server is holding all it can while its
/// product hands over. The kit's own, from the range JSON-RPC leaves to
/// implementations.
pub(crate) const HANDING_OVER: i64 = -32000;

pub(crate) fn result(id: &Value, value: Value) -> Value {
    json!({ "jsonrpc": "2.0", "id": id, "result": value })
}

pub(crate) fn error(id: &Value, code: i64, message: &str) -> Value {
    json!({ "jsonrpc": "2.0", "id": id, "error": { "code": code, "message": message } })
}

pub(crate) fn error_with(id: &Value, code: i64, message: &str, data: Value) -> Value {
    json!({ "jsonrpc": "2.0", "id": id, "error": { "code": code, "message": message, "data": data } })
}

/// The revision a sessioned host is answered with: its own if the kit speaks
/// it, otherwise the newest the kit speaks.
pub(crate) fn agreed(asked: Option<&str>) -> &'static str {
    SESSIONED_REVISIONS
        .into_iter()
        .find(|revision| Some(*revision) == asked)
        .unwrap_or(SESSIONED_REVISIONS[0])
}

pub(crate) fn all_revisions() -> Vec<&'static str> {
    STATELESS_REVISIONS
        .into_iter()
        .chain(SESSIONED_REVISIONS)
        .collect()
}
