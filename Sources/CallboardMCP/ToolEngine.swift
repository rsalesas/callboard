// A product that does its own work in the process a host launches: its
// tools are a `ToolTable`, and this is the engine the MCP layer sees.

import CallboardJSON
import CallboardTools

public struct ToolEngine: EngineClient {
    public let table: ToolTable
    public let name: String
    public let version: String
    public let instructions: String

    public init(_ table: ToolTable, name: String, version: String, instructions: String) {
        self.table = table
        self.name = name
        self.version = version
        self.instructions = instructions
    }

    public func catalogue() async throws -> JSON {
        ["server": ["name": .string(name), "version": .string(version)],
         "instructions": .string(instructions),
         "tools": table.listing,
         "resources": [],
         "prompts": []]
    }

    public func call(name: String, arguments: JSON) async throws -> JSON {
        guard let envelope = await table.call(name, arguments: arguments) else {
            throw EngineError("there is no tool called \(name)", code: Code.invalidArguments)
        }
        return envelope
    }

    public func read(uri: String) async throws -> JSON {
        throw EngineError("there is no resource at \(uri)", code: Code.invalidArguments)
    }

    public func prompt(name: String, arguments: JSON) async throws -> JSON {
        throw EngineError("there is no prompt called \(name)", code: Code.invalidArguments)
    }

    public func drainUpdates() async -> [String] { [] }

    public func isSettled() async -> Bool { table.isSettled }
}
