// The shape of a tool's arguments (SPEC §6.3): a small, closed subset of
// JSON Schema that every host accepts, built with one builder and enforced
// by the same value that is published. What is not in the schema is refused,
// so a misspelt argument is an error and never a silent no-op.

import CallboardJSON

public indirect enum Schema: Sendable, Equatable {
    case string(description: String?, choices: [String]?)
    case integer(description: String?, minimum: Int?, maximum: Int?)
    case number(description: String?, minimum: Double?, maximum: Double?)
    case boolean(description: String?)
    case array(description: String?, items: Schema, maxItems: Int?)
    /// Closed: a property the schema does not name is refused.
    case object(description: String?, properties: [Property])
    case oneOf(description: String?, options: [Schema])
    /// An object or an array of any shape: a document the tool reads itself.
    case structure(description: String?)
    case any(description: String?)
    /// A path inside the root of this name; `Arguments.path` resolves it.
    case path(description: String?, root: String)

    public struct Property: Sendable, Equatable {
        public let name: String
        public let schema: Schema
        public let required: Bool
    }

    public static var string: Schema { .string(description: nil, choices: nil) }
    public static func choice(_ values: [String]) -> Schema { .string(description: nil, choices: values) }
    public static var integer: Schema { .integer(description: nil, minimum: nil, maximum: nil) }
    public static func integer(in range: ClosedRange<Int>) -> Schema {
        .integer(description: nil, minimum: range.lowerBound, maximum: range.upperBound)
    }
    public static var number: Schema { .number(description: nil, minimum: nil, maximum: nil) }
    public static func number(in range: ClosedRange<Double>) -> Schema {
        .number(description: nil, minimum: range.lowerBound, maximum: range.upperBound)
    }
    public static var boolean: Schema { .boolean(description: nil) }
    public static func array(of items: Schema, maxItems: Int? = nil) -> Schema {
        .array(description: nil, items: items, maxItems: maxItems)
    }
    public static var object: Schema { .object(description: nil, properties: []) }
    public static func oneOf(_ options: [Schema]) -> Schema { .oneOf(description: nil, options: options) }
    public static var structure: Schema { .structure(description: nil) }
    public static var any: Schema { .any(description: nil) }
    public static func path(in root: String) -> Schema { .path(description: nil, root: root) }

    /// The same schema, with what a model is told about it.
    public func described(_ text: String) -> Schema {
        switch self {
        case .string(_, let choices): .string(description: text, choices: choices)
        case .integer(_, let low, let high): .integer(description: text, minimum: low, maximum: high)
        case .number(_, let low, let high): .number(description: text, minimum: low, maximum: high)
        case .boolean: .boolean(description: text)
        case .array(_, let items, let most): .array(description: text, items: items, maxItems: most)
        case .object(_, let properties): .object(description: text, properties: properties)
        case .oneOf(_, let options): .oneOf(description: text, options: options)
        case .structure: .structure(description: text)
        case .any: .any(description: text)
        case .path(_, let root): .path(description: text, root: root)
        }
    }

    public func required(_ name: String, _ schema: Schema) -> Schema { adding(name, schema, required: true) }
    public func optional(_ name: String, _ schema: Schema) -> Schema { adding(name, schema, required: false) }

    private func adding(_ name: String, _ schema: Schema, required: Bool) -> Schema {
        guard case .object(let description, var properties) = self else {
            preconditionFailure("only an object schema has properties")
        }
        precondition(!properties.contains { $0.name == name }, "property \"\(name)\" is declared twice")
        properties.append(Property(name: name, schema: schema, required: required))
        return .object(description: description, properties: properties)
    }

    /// The property of this name, when this is an object that declares it.
    public func property(_ name: String) -> Schema? {
        guard case .object(_, let properties) = self else { return nil }
        return properties.first { $0.name == name }?.schema
    }

    // MARK: - Published form

    public var json: JSON {
        var out: [(String, JSON)] = []
        func describe(_ text: String?) { if let text { out.append(("description", .string(text))) } }
        switch self {
        case .string(let text, let choices):
            out.append(("type", "string"))
            if let choices { out.append(("enum", .array(choices.map(JSON.string)))) }
            describe(text)
        case .integer(let text, let low, let high):
            out.append(("type", "integer"))
            if let low { out.append(("minimum", .number(Double(low)))) }
            if let high { out.append(("maximum", .number(Double(high)))) }
            describe(text)
        case .number(let text, let low, let high):
            out.append(("type", "number"))
            if let low { out.append(("minimum", .number(low))) }
            if let high { out.append(("maximum", .number(high))) }
            describe(text)
        case .boolean(let text):
            out.append(("type", "boolean"))
            describe(text)
        case .array(let text, let items, let most):
            out.append(("type", "array"))
            out.append(("items", items.json))
            if let most { out.append(("maxItems", .number(Double(most)))) }
            describe(text)
        case .object(let text, let properties):
            out.append(("type", "object"))
            out.append(("properties", .object(JSONObject(properties.map { ($0.name, $0.schema.json) }))))
            out.append(("required", .array(properties.filter(\.required).map { .string($0.name) })))
            out.append(("additionalProperties", false))
            describe(text)
        case .oneOf(let text, let options):
            out.append(("oneOf", .array(options.map(\.json))))
            describe(text)
        case .structure(let text):
            out.append(("type", ["object", "array"]))
            describe(text)
        case .any(let text):
            describe(text)
        case .path(let text, let root):
            out.append(("type", "string"))
            out.append(("description", .string(text ?? "A path inside the \(root) folder, relative to it.")))
        }
        return .object(JSONObject(out))
    }

    // MARK: - Enforcement

    /// Refuses a value this schema does not accept, naming where it is.
    public func validate(_ value: JSON, at path: String = "arguments") throws(Refusal) {
        func fail(_ what: String) -> Refusal { Refusal(Code.invalidArguments, "\(path): \(what)") }
        switch self {
        case .string(_, let choices):
            guard let text = value.stringValue else { throw fail("expected a string") }
            if let choices, !choices.contains(text) {
                throw fail("expected one of \(choices.map { "\"\($0)\"" }.joined(separator: ", "))")
            }
        case .integer(_, let low, let high):
            // Exact types: a boolean is not a number, and 1.5 is not an integer.
            guard let number = value.numberValue, number.isFinite, number == number.rounded(),
                  abs(number) <= 9_007_199_254_740_992 else { throw fail("expected an integer") }
            if let low, number < Double(low) { throw fail("expected at least \(low)") }
            if let high, number > Double(high) { throw fail("expected at most \(high)") }
        case .number(_, let low, let high):
            guard let number = value.numberValue, number.isFinite else { throw fail("expected a number") }
            if let low, number < low { throw fail("expected at least \(JS.string(low))") }
            if let high, number > high { throw fail("expected at most \(JS.string(high))") }
        case .boolean:
            guard value.boolValue != nil else { throw fail("expected true or false") }
        case .array(_, let items, let most):
            guard let elements = value.arrayValue else { throw fail("expected an array") }
            if let most, elements.count > most { throw fail("expected at most \(most) items") }
            for (index, element) in elements.enumerated() {
                try items.validate(element, at: "\(path)[\(index)]")
            }
        case .object(_, let properties):
            guard let object = value.objectValue else { throw fail("expected an object") }
            for key in object.keys where !properties.contains(where: { $0.name == key }) {
                throw fail("unknown property \"\(key)\"")
            }
            for property in properties {
                if let given = object[property.name] {
                    try property.schema.validate(given, at: "\(path).\(property.name)")
                } else if property.required {
                    throw fail("missing \"\(property.name)\"")
                }
            }
        case .oneOf(_, let options):
            for option in options where (try? option.validate(value, at: path)) != nil { return }
            throw fail("matches none of the accepted shapes")
        case .structure:
            guard value.objectValue != nil || value.arrayValue != nil else {
                throw fail("expected an object or an array")
            }
        case .any:
            break
        case .path:
            guard let text = value.stringValue, !text.isEmpty else { throw fail("expected a path") }
        }
    }
}
