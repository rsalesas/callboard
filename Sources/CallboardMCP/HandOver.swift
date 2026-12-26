// Hand-over: what one build of a product's server leaves for the next, so
// that a host notices nothing but a pause.
//
// The kit offers a hook and nothing more. A product that replaces itself
// while a host is connected asks its server to hold what arrives, waits for
// a quiet moment, takes this value, and starts the new build with it —
// how it does that, and what it does with the value in between, are the
// product's. Nothing here knows about updates, about files on disk, or
// about one process becoming another.

import CallboardJSON

/// The state of a connection, carried from one server to the next.
public struct HandOver: Sendable, Equatable {
    /// One open listening request of the stateless revision.
    public struct Listening: Sendable, Equatable {
        /// The request's id, which is its subscription's.
        public var id: JSON
        /// The resources it asked to hear about.
        public var resources: [String]
        /// Whether it was told that a changed tool list is announced.
        public var tools: Bool

        public init(id: JSON, resources: [String], tools: Bool) {
            self.id = id
            self.resources = resources
            self.tools = tools
        }
    }

    /// The revision a session agreed. None: no session was opened, and the
    /// four fields after this one say nothing.
    public var revision: String?
    /// The host's name and version, as it gave them.
    public var client: JSON
    /// What the host said it can do.
    public var capabilities: JSON
    /// Whether the session was told that a changed tool list is announced.
    public var announcesTools: Bool
    /// The resources the session subscribed to.
    public var subscriptions: [String]
    /// The listening requests still open, oldest first.
    public var listening: [Listening]
    /// The digest of the tool list the host was last given, if it asked.
    public var fingerprint: String?
    /// What arrived while the server was holding, in the order it arrived.
    public var held: [JSON]

    public init(revision: String? = nil, client: JSON = .null, capabilities: JSON = .null,
                announcesTools: Bool = false, subscriptions: [String] = [], listening: [Listening] = [],
                fingerprint: String? = nil, held: [JSON] = []) {
        self.revision = revision
        self.client = client
        self.capabilities = capabilities
        self.announcesTools = announcesTools
        self.subscriptions = subscriptions
        self.listening = listening
        self.fingerprint = fingerprint
        self.held = held
    }

    /// The format of `json`. A value in a format this build does not know
    /// is not read: the new build then starts as if for a new host, and the
    /// host's next request is refused as one outside a session would be.
    public static let format = 1

    public var json: JSON {
        var fields: [(String, JSON)] = [("handOver", .number(Double(Self.format)))]
        if let revision {
            fields.append(("session", ["revision": .string(revision), "client": client,
                                       "capabilities": capabilities, "announcesTools": .bool(announcesTools),
                                       "subscriptions": .array(subscriptions.map(JSON.string))]))
        }
        fields.append(("listening", .array(listening.map {
            ["id": $0.id, "resources": .array($0.resources.map(JSON.string)), "tools": .bool($0.tools)]
        })))
        if let fingerprint { fields.append(("fingerprint", .string(fingerprint))) }
        fields.append(("held", .array(held)))
        return .object(JSONObject(fields))
    }

    public init?(json: JSON) {
        guard json["handOver"]?.numberValue == Double(Self.format) else { return nil }
        let session = json["session"]
        self.init(
            revision: session?["revision"]?.stringValue,
            client: session?["client"] ?? .null,
            capabilities: session?["capabilities"] ?? .null,
            announcesTools: session?["announcesTools"]?.boolValue ?? false,
            subscriptions: session?["subscriptions"]?.arrayValue?.compactMap(\.stringValue) ?? [],
            listening: json["listening"]?.arrayValue?.compactMap { stream in
                guard let id = stream["id"] else { return nil }
                return Listening(id: id, resources: stream["resources"]?.arrayValue?.compactMap(\.stringValue) ?? [],
                                 tools: stream["tools"]?.boolValue ?? false)
            } ?? [],
            fingerprint: json["fingerprint"]?.stringValue,
            held: json["held"]?.arrayValue ?? [])
    }
}
