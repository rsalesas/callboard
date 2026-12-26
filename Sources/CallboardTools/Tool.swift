// A tool as a host is told of it (SPEC §6.1–§6.2), and the way one says no
// (§7). All four hints are stated on every tool; most tools state them by
// naming their kind.

import CallboardJSON

/// The codes the tool layer itself uses. A product adds its own.
public enum Code {
    public static let invalidArguments = "E_INVALID_ARGUMENTS"
    public static let pathOutsideRoot = "E_PATH_OUTSIDE_ROOT"
    public static let timeout = "E_TIMEOUT"
    /// A tool that was told to stop has not stopped yet (SPEC §5.4).
    public static let busy = "E_BUSY"
    public static let `internal` = "E_INTERNAL"
    public static let outputTruncated = "W_OUTPUT_TRUNCATED"
}

/// A tool that would not, or could not: a code a program can match, a
/// sentence a person can read, and what to try instead.
public struct Refusal: Error, Sendable, Equatable, CustomStringConvertible {
    public var code: String
    public var error: String
    public var hint: String

    public init(_ code: String, _ error: String, hint: String = "") {
        self.code = code
        self.error = error
        self.hint = hint
    }

    public var description: String { "\(code): \(error)" }

    public var envelope: JSON {
        var fields: [(String, JSON)] = [("ok", false), ("code", .string(code)), ("error", .string(error))]
        if !hint.isEmpty { fields.append(("hint", .string(hint))) }
        return .object(JSONObject(fields))
    }
}

/// What a host may assume about a tool before running it.
public struct Hints: Sendable, Equatable {
    public var readOnly: Bool
    public var destructive: Bool
    public var idempotent: Bool
    public var openWorld: Bool

    public init(readOnly: Bool, destructive: Bool, idempotent: Bool, openWorld: Bool) {
        precondition(!(readOnly && destructive), "a tool cannot be read-only and destructive")
        self.readOnly = readOnly
        self.destructive = destructive
        self.idempotent = idempotent
        self.openWorld = openWorld
    }

    public var json: JSON {
        ["readOnlyHint": .bool(readOnly), "destructiveHint": .bool(destructive),
         "idempotentHint": .bool(idempotent), "openWorldHint": .bool(openWorld)]
    }
}

/// The five things a tool can be, each with its hints.
public enum Kind: Sendable, Equatable {
    /// Reads what the product holds.
    case read
    /// Reads something outside the product: a page, a service.
    case readWorld
    /// Changes what the product holds, in a way that can be put back.
    case change
    /// Acts on the outside world: sends, buys, publishes.
    case act
    /// Removes or overwrites, and cannot be put back.
    case destroy

    public var hints: Hints {
        switch self {
        case .read: Hints(readOnly: true, destructive: false, idempotent: true, openWorld: false)
        case .readWorld: Hints(readOnly: true, destructive: false, idempotent: true, openWorld: true)
        case .change: Hints(readOnly: false, destructive: false, idempotent: false, openWorld: false)
        case .act: Hints(readOnly: false, destructive: false, idempotent: false, openWorld: true)
        case .destroy: Hints(readOnly: false, destructive: true, idempotent: false, openWorld: false)
        }
    }
}

public struct Tool: Sendable, Equatable {
    public let name: String
    public let title: String
    public let description: String
    public let hints: Hints
    public private(set) var input: Schema = .object

    public init(_ name: String, title: String, description: String, kind: Kind) {
        self.init(name, title: title, description: description, hints: kind.hints)
    }

    public init(_ name: String, title: String, description: String, hints: Hints) {
        precondition((1...64).contains(name.utf8.count)
                        && name.unicodeScalars.allSatisfy { $0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0) || $0 == "_" || $0 == "-") },
                     "a tool's name is 1 to 64 letters, digits, _ or -: \"\(name)\"")
        precondition(!title.isEmpty && !description.isEmpty, "\(name) needs a title and a description")
        self.name = name
        self.title = title
        self.description = description
        self.hints = hints
    }

    /// The arguments this tool takes. An object, always.
    public func input(_ schema: Schema) -> Tool {
        guard case .object = schema else { preconditionFailure("\(name): a tool's arguments are an object") }
        var copy = self
        copy.input = schema
        return copy
    }

    /// The entry a host is shown in `tools/list`.
    public var json: JSON {
        ["name": .string(name), "title": .string(title), "description": .string(description),
         "inputSchema": input.json, "annotations": hints.json]
    }
}
