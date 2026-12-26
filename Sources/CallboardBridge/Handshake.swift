// The first exchange on the Channel (SPEC §8.3): the Bridge says hello, and
// the App answers welcome or refused. One JSON object per line, like
// everything else on the Channel.

import CallboardJSON

public enum Handshake {
    public struct Hello: Sendable, Equatable {
        /// The Bridge's own version.
        public var version: String
        /// The Host's name, from its first line; empty if it gave none.
        public var host: String
        /// The Fingerprint the Host last listed, if it has listed.
        public var fingerprint: String?
        /// Set when the Bridge is the product's own command line.
        public var role: String?

        public init(version: String, host: String, fingerprint: String? = nil, role: String? = nil) {
            self.version = version
            self.host = host
            self.fingerprint = fingerprint
            self.role = role
        }

        public var json: JSON {
            var fields: [(String, JSON)] = [("version", .string(version)), ("host", .string(host))]
            if let fingerprint { fields.append(("fingerprint", .string(fingerprint))) }
            if let role { fields.append(("role", .string(role))) }
            return ["hello": .object(JSONObject(fields))]
        }

        public init?(json: JSON) {
            guard let hello = json["hello"], let version = hello["version"]?.stringValue else { return nil }
            self.init(version: version, host: hello["host"]?.stringValue ?? "",
                      fingerprint: hello["fingerprint"]?.stringValue, role: hello["role"]?.stringValue)
        }
    }

    public struct Welcome: Sendable, Equatable {
        public var version: String
        /// The App's handle for this Connection.
        public var connection: String
        /// The Fingerprint of the tool list the App serves now.
        public var fingerprint: String

        public init(version: String, connection: String, fingerprint: String) {
            self.version = version
            self.connection = connection
            self.fingerprint = fingerprint
        }

        public var json: JSON {
            ["welcome": ["version": .string(version), "connection": .string(connection),
                         "fingerprint": .string(fingerprint)]]
        }
    }

    public struct Refused: Sendable, Equatable, Error {
        public var code: String
        public var error: String
        public var hint: String

        public init(code: String, error: String, hint: String = "") {
            self.code = code
            self.error = error
            self.hint = hint
        }

        public var json: JSON {
            ["refused": ["code": .string(code), "error": .string(error), "hint": .string(hint)]]
        }

        /// The failure as a tool reads it.
        public var envelope: JSON {
            ["ok": false, "code": .string(code), "error": .string(error), "hint": .string(hint)]
        }
    }

    public enum Answer: Sendable, Equatable {
        case welcome(Welcome)
        case refused(Refused)

        public var json: JSON {
            switch self {
            case .welcome(let welcome): welcome.json
            case .refused(let refused): refused.json
            }
        }

        /// Nil for a line that is neither: the App said something else first.
        public init?(line: String) {
            guard let json = try? JSON.parse(line) else { return nil }
            if let welcome = json["welcome"], let version = welcome["version"]?.stringValue {
                self = .welcome(Welcome(version: version, connection: welcome["connection"]?.stringValue ?? "",
                                        fingerprint: welcome["fingerprint"]?.stringValue ?? ""))
            } else if let refused = json["refused"], let code = refused["code"]?.stringValue {
                self = .refused(Refused(code: code, error: refused["error"]?.stringValue ?? "",
                                        hint: refused["hint"]?.stringValue ?? ""))
            } else {
                return nil
            }
        }
    }

    public static let versionMismatch = "E_VERSION_MISMATCH"
    public static let peerRefused = "E_PEER"

    /// The App's side: welcome, unless the two differ in major version.
    public static func answer(_ hello: Hello, version: String, connection: String, fingerprint: String) -> Answer {
        guard major(hello.version) == major(version) else {
            return .refused(Refused(code: versionMismatch,
                                    error: "This helper is version \(hello.version) and the app is version \(version).",
                                    hint: "Restart the host so that it starts the current helper."))
        }
        return .welcome(Welcome(version: version, connection: connection, fingerprint: fingerprint))
    }

    /// What a peer the policy turned away is sent, once, before it is closed.
    public static func refusal(for verdict: PeerPolicy.Verdict) -> Refused? {
        switch verdict {
        case .allowed, .allowedEarlierHelper: nil
        case .otherUser:
            Refused(code: peerRefused, error: "This helper runs as another user.")
        case .refused(let reason):
            Refused(code: peerRefused, error: "This helper is not one the app accepts (\(reason)).",
                    hint: "Use the helper inside the app.")
        }
    }

    static func major(_ version: String) -> Substring { version.split(separator: ".", maxSplits: 1).first ?? "" }
}
