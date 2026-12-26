// What the engine hands over when asked (PD1). The server answers
// tools/list, resources/list and prompts/list out of this and knows no tool
// by name — adding a tool touches the engine only. That was the rule when
// the engine was in another process and it is still the rule now that it is
// not (D54): the day the MCP layer learns a tool's name is the day a tool
// can be added in one place and forgotten in the other.

import CallboardJSON

public struct Catalogue: Sendable, Equatable {
    /// `{name, version}` as the engine gives it, if it gave one.
    public let server: JSON?
    public let instructions: String
    public let tools: [JSON]
    public let resources: [JSON]
    public let prompts: [JSON]
    private let mimeTypes: [String: String]
    private let toolNames: Set<String>

    /// Each entry is rebuilt rather than passed through: MCP's listings
    /// have a shape, a host may be strict about it, and an engine that one
    /// day carries a private field beside `inputSchema` should not publish
    /// it by accident. The keys go out in MCP's customary order; what is
    /// *inside* a schema keeps the order the engine wrote it in.
    ///
    /// A tool's `title`, `outputSchema` and `annotations` are MCP's own
    /// and go out when the engine gave them: the annotations are how a
    /// host learns that a tool only reads, and a host that is not told
    /// must assume it does not.
    public init(_ raw: JSON) {
        server = raw["server"]?.objectValue == nil ? nil : raw["server"]
        instructions = raw["instructions"]?.stringValue ?? ""

        tools = (raw["tools"]?.arrayValue ?? []).map { tool in
            var entry: [(String, JSON)] = [("name", tool["name"] ?? "")]
            if let title = tool["title"], title.stringValue != nil { entry.append(("title", title)) }
            entry.append(("description", tool["description"] ?? ""))
            entry.append(("inputSchema", tool["inputSchema"] ?? ["type": "object"]))
            for key in ["outputSchema", "annotations"] {
                if let value = tool[key], value.objectValue != nil { entry.append((key, value)) }
            }
            if let icons = Self.icons(of: tool) { entry.append(("icons", icons)) }
            return .object(JSONObject(entry))
        }
        toolNames = Set((raw["tools"]?.arrayValue ?? []).compactMap { $0["name"]?.stringValue })
        let listed = raw["resources"]?.arrayValue ?? []
        resources = listed.map { resource in
            var entry: [(String, JSON)] = [
                ("uri", resource["uri"] ?? ""),
                ("name", resource["name"] ?? ""),
                ("mimeType", resource["mimeType"] ?? "application/json"),
                ("description", resource["description"] ?? ""),
            ]
            if let icons = Self.icons(of: resource) { entry.append(("icons", icons)) }
            return .object(JSONObject(entry))
        }
        var types: [String: String] = [:]
        for resource in listed {
            guard let uri = resource["uri"]?.stringValue else { continue }
            types[uri] = resource["mimeType"]?.stringValue ?? "application/json"
        }
        mimeTypes = types
        prompts = (raw["prompts"]?.arrayValue ?? []).map { prompt in
            var entry: [(String, JSON)] = [
                ("name", prompt["name"] ?? ""),
                ("description", prompt["description"] ?? ""),
                ("arguments", prompt["arguments"] ?? []),
            ]
            if let icons = Self.icons(of: prompt) { entry.append(("icons", icons)) }
            return .object(JSONObject(entry))
        }
    }

    /// Icons for a tool, a resource or a prompt, which revision 2025-11-25
    /// lets a server give: a list, passed on when the engine gave one. A
    /// host on an earlier revision finds a field it does not know and
    /// leaves it.
    private static func icons(of entry: JSON) -> JSON? {
        guard let icons = entry["icons"], icons.arrayValue != nil else { return nil }
        return icons
    }

    /// Whether the engine listed a tool by this name.
    public func hasTool(_ name: String) -> Bool { toolNames.contains(name) }

    public func mimeType(for uri: String) -> String { mimeTypes[uri] ?? "application/json" }
}
