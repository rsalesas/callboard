// A tool's arguments, already checked against its schema, read by type. An
// accessor that is asked for a type the schema does not promise refuses
// rather than guessing, so a schema and its handler cannot drift apart
// silently.

import CallboardJSON

public struct Arguments: Sendable {
    public let values: JSONObject
    private let schema: Schema
    private let roots: Roots

    init(_ values: JSONObject, schema: Schema, roots: Roots) {
        self.values = values
        self.schema = schema
        self.roots = roots
    }

    public func has(_ key: String) -> Bool { values[key] != nil }
    public subscript(key: String) -> JSON? { values[key] }

    private func wrong(_ key: String, _ expected: String) -> Refusal {
        Refusal(Code.invalidArguments, "arguments.\(key): expected \(expected)")
    }

    private func missing(_ key: String) -> Refusal {
        Refusal(Code.invalidArguments, "arguments: missing \"\(key)\"")
    }

    public func string(_ key: String) throws(Refusal) -> String? {
        guard let value = values[key] else { return nil }
        guard let text = value.stringValue else { throw wrong(key, "a string") }
        return text
    }

    public func integer(_ key: String) throws(Refusal) -> Int? {
        guard let value = values[key] else { return nil }
        guard let number = value.numberValue, number == number.rounded(), let exact = Int(exactly: number) else {
            throw wrong(key, "an integer")
        }
        return exact
    }

    public func number(_ key: String) throws(Refusal) -> Double? {
        guard let value = values[key] else { return nil }
        guard let number = value.numberValue else { throw wrong(key, "a number") }
        return number
    }

    public func bool(_ key: String) throws(Refusal) -> Bool? {
        guard let value = values[key] else { return nil }
        guard let flag = value.boolValue else { throw wrong(key, "true or false") }
        return flag
    }

    public func strings(_ key: String) throws(Refusal) -> [String]? {
        guard let value = values[key] else { return nil }
        guard let elements = value.arrayValue else { throw wrong(key, "an array of strings") }
        var out: [String] = []
        for element in elements {
            guard let text = element.stringValue else { throw wrong(key, "an array of strings") }
            out.append(text)
        }
        return out
    }

    /// A path argument, resolved inside the root its schema names.
    public func path(_ key: String) throws(Refusal) -> String? {
        guard case .path(_, let root)? = schema.property(key) else {
            throw Refusal(Code.internal, "\"\(key)\" is not declared as a path")
        }
        guard let relative = try string(key) else { return nil }
        return try roots.confine(root, relative)
    }

    public func requireString(_ key: String) throws(Refusal) -> String {
        guard let value = try string(key) else { throw missing(key) }
        return value
    }

    public func requireInteger(_ key: String) throws(Refusal) -> Int {
        guard let value = try integer(key) else { throw missing(key) }
        return value
    }

    public func requirePath(_ key: String) throws(Refusal) -> String {
        guard let value = try path(key) else { throw missing(key) }
        return value
    }
}
