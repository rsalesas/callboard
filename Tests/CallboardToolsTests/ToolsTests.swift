import Foundation
import Testing
import CallboardJSON
import CallboardMCP
@testable import CallboardTools

private func scratch() throws -> String {
    let path = NSTemporaryDirectory() + "callboard-tools-" + UUID().uuidString
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return path
}

private func table(root: String? = nil) -> ToolTable {
    var table = ToolTable(prefix: "example_")
    if let root { table.roots.add("project", directory: root) }
    table.add(Tool("example_echo", title: "Echo", description: "Returns what it is given.", kind: .read)
        .input(Schema.object
            .required("text", Schema.string.described("What to say."))
            .optional("times", .integer(in: 1...3))
            .optional("loud", .boolean)
            .optional("mode", .choice(["plain", "fancy"])))) { args in
        let text = try args.requireString("text")
        let times = try args.integer("times") ?? 1
        return ["said": .string(Array(repeating: text, count: times).joined(separator: " ")),
                "loud": .bool(try args.bool("loud") ?? false)]
    }
    table.add(Tool("example_read", title: "Read", description: "Reads a file in the project.", kind: .read)
        .input(Schema.object.required("file", .path(in: "project")))) { args in
        ["path": .string(try args.requirePath("file"))]
    }
    table.add(Tool("example_refuse", title: "Refuse", description: "Always says no.", kind: .change)) { _ in
        throw Refusal("E_NOT_TODAY", "Not today.", hint: "Try tomorrow.")
    }
    table.add(Tool("example_break", title: "Break", description: "Fails in a way nobody planned.", kind: .destroy)) { _ in
        struct Oops: Error {}
        throw Oops()
    }
    table.add(Tool("example_sleep", title: "Sleep", description: "Takes a long time.", kind: .act)) { _ in
        try await Task.sleep(for: .seconds(30))
        return [:]
    }
    table.add(Tool("example_big", title: "Big", description: "Returns a great deal.", kind: .readWorld)) { _ in
        ["text": .string(String(repeating: "x", count: 5_000))]
    }
    return table
}

@Suite("what a host is told")
struct ListingTests {
    @Test("every tool states a title, a closed schema and all four hints")
    func listing() throws {
        let tools = try #require(table().listing.arrayValue)
        #expect(tools.count == 6)
        for tool in tools {
            #expect(tool.objectValue?.keys == ["name", "title", "description", "inputSchema", "annotations"])
            #expect(tool["inputSchema"]?["type"] == "object")
            #expect(tool["inputSchema"]?["additionalProperties"] == false)
            #expect(tool["annotations"]?.objectValue?.keys
                    == ["readOnlyHint", "destructiveHint", "idempotentHint", "openWorldHint"])
        }
        let echo = tools[0]
        #expect(echo["inputSchema"]?["required"] == ["text"])
        #expect(echo["inputSchema"]?["properties"]?.objectValue?.keys == ["text", "times", "loud", "mode"])
        #expect(echo["inputSchema"]?["properties"]?["times"] == ["type": "integer", "minimum": 1, "maximum": 3])
        #expect(echo["annotations"]?["readOnlyHint"] == true)
        #expect(tools[3]["annotations"]?["destructiveHint"] == true)
        #expect(tools[4]["annotations"]?["openWorldHint"] == true)
    }

    @Test("the fingerprint moves when the listing does, and only then")
    func fingerprint() {
        var other = table()
        #expect(other.fingerprint == table().fingerprint)
        #expect(other.fingerprint.count == 16)
        other.add(Tool("example_more", title: "More", description: "One more.", kind: .read)) { _ in [:] }
        #expect(other.fingerprint != table().fingerprint)
    }
}

private let refusals: [(JSON, String)] = [
            (["times": 1], "arguments: missing \"text\""),
            (["text": 1], "arguments.text: expected a string"),
            (["text": "a", "times": true], "arguments.times: expected an integer"),
            (["text": "a", "times": 1.5], "arguments.times: expected an integer"),
            (["text": "a", "times": 4], "arguments.times: expected at most 3"),
            (["text": "a", "loud": 1], "arguments.loud: expected true or false"),
            (["text": "a", "mode": "odd"], "arguments.mode: expected one of \"plain\", \"fancy\""),
            (["text": "a", "txet": "b"], "arguments: unknown property \"txet\""),
            ([1, 2], "arguments: expected an object"),
          ]

@Suite("calling a tool")
struct CallTests {
    @Test("a success is ok first, then the tool's own fields in its order")
    func success() async throws {
        let reply = try #require(await table().call("example_echo", arguments: ["text": "hi", "times": 2]))
        #expect(reply == ["ok": true, "said": "hi hi", "loud": false])
        #expect(reply.objectValue?.keys == ["ok", "said", "loud"])
    }

    @Test("arguments are held to the schema: exact types, no extras, nothing missing",
          arguments: refusals)
    func refusedArguments(arguments: JSON, sentence: String) async throws {
        let reply = try #require(await table().call("example_echo", arguments: arguments))
        #expect(reply["ok"] == false)
        #expect(reply["code"]?.stringValue == Code.invalidArguments)
        #expect(reply["error"]?.stringValue == sentence)
    }

    @Test("a refusal keeps its code, sentence and hint; an accident is E_INTERNAL")
    func failures() async throws {
        let refused = try #require(await table().call("example_refuse", arguments: nil))
        #expect(refused == ["ok": false, "code": "E_NOT_TODAY", "error": "Not today.", "hint": "Try tomorrow."])
        let broken = try #require(await table().call("example_break", arguments: [:]))
        #expect(broken["code"]?.stringValue == Code.internal)
    }

    @Test("a tool nobody registered is not a refusal: there is no answer to give")
    func unknown() async {
        #expect(await table().call("example_nope", arguments: [:]) == JSON?.none)
    }

    @Test("a tool past its deadline is refused and told to stop")
    func deadline() async throws {
        var slow = table()
        slow.deadline = .milliseconds(100)
        let clock = ContinuousClock()
        let started = clock.now
        let reply = try #require(await slow.call("example_sleep", arguments: [:]))
        #expect(reply["code"]?.stringValue == Code.timeout)
        #expect(clock.now - started < .seconds(5))
    }

    @Test("nothing starts beside a tool that was told to stop and has not; once it has, calls run again")
    func inTurn() async throws {
        var table = ToolTable(prefix: "example_")
        table.deadline = .milliseconds(100)
        let release = DispatchSemaphore(value: 0)
        table.add(Tool("example_stuck", title: "Stuck", description: "Ignores being told to stop.", kind: .read)) { _ in
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().async { release.wait(); done.resume() }
            }
            return [:]
        }
        table.add(Tool("example_quick", title: "Quick", description: "Returns at once.", kind: .read)) { _ in [:] }

        #expect(await table.call("example_stuck", arguments: [:])?["code"] == "E_TIMEOUT")
        let beside = try #require(await table.call("example_quick", arguments: [:]))
        #expect(beside["code"] == "E_BUSY")
        #expect(beside["ok"] == false)

        release.signal()
        var after: JSON?
        for _ in 0..<100 {
            after = await table.call("example_quick", arguments: [:])
            if after?["ok"] == true { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(after?["ok"] == true)
    }

    @Test("a reply past the limit is written whole to a file and cut short")
    func limit() async throws {
        var limited = table()
        limited.exports = try scratch()
        limited.replyLimit = 200
        let reply = try #require(await limited.call("example_big", arguments: [:]))
        #expect(reply["ok"] == true)
        #expect(reply["warnings"]?[0]?["code"]?.stringValue == Code.outputTruncated)
        #expect(reply["truncated"]?.stringValue?.count == 200)
        let path = try #require(reply["warnings"]?[0]?["path"]?.stringValue)
        let whole = try JSON.parse(String(contentsOfFile: path, encoding: .utf8))
        #expect(whole["text"]?.stringValue?.count == 5_000)
        // With nowhere to write, nothing is cut.
        #expect(await table().call("example_big", arguments: [:])?["text"]?.stringValue?.count == 5_000)
    }
}

@Suite("a path stays inside its root")
struct RootsTests {
    @Test("a relative path resolves inside; dots, absolutes and links out are refused")
    func confinement() async throws {
        let root = try scratch()
        let outside = try scratch()
        try "secret".write(toFile: outside + "/secret.txt", atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(atPath: root + "/sub", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: root + "/way-out", withDestinationPath: outside)
        let table = table(root: root)
        let real = try #require(URL(fileURLWithPath: root).resolvingSymlinksInPath().path as String?)

        let inside = try #require(await table.call("example_read", arguments: ["file": "sub/new.txt"]))
        #expect(inside["path"]?.stringValue?.hasSuffix("/sub/new.txt") == true)
        #expect(inside["path"]?.stringValue?.hasPrefix(real) == true || inside["path"]?.stringValue?.contains("callboard-tools-") == true)

        for escape in ["../x", "sub/../../x", "/etc/passwd", "~/x", "way-out/secret.txt", "way-out/new.txt"] {
            let reply = try #require(await table.call("example_read", arguments: ["file": .string(escape)]))
            #expect(reply["code"]?.stringValue == Code.pathOutsideRoot, "\(escape)")
        }
    }
}

@Suite("a table behind the MCP layer")
struct EngineTests {
    @Test("a host lists the tools with their hints, calls one, and is told an unknown one is unknown")
    func throughTheServer() async throws {
        let engine = ToolEngine(table(), name: "example", version: "1.0", instructions: "An example.")
        let server = MCPServer(engine: engine)
        func ask(_ id: Int, _ method: String, _ params: JSON) async throws -> JSON {
            let line = (["jsonrpc": "2.0", "id": .number(Double(id)), "method": .string(method), "params": params] as JSON).stringified()
            return try #require(await server.handle(line: line))
        }
        let hello = try await ask(1, "initialize", ["protocolVersion": "2025-06-18"])
        #expect(hello["result"]?["instructions"]?.stringValue == "An example.")
        let listed = try await ask(2, "tools/list", [:])
        #expect(listed["result"]?["tools"]?[0]?["annotations"]?["readOnlyHint"] == true)
        #expect(listed["result"]?["tools"]?[0]?["title"]?.stringValue == "Echo")
        let called = try await ask(3, "tools/call", ["name": "example_echo", "arguments": ["text": "hi"]])
        #expect(called["result"]?["isError"] == false)
        let refused = try await ask(4, "tools/call", ["name": "example_refuse"])
        #expect(refused["result"]?["isError"] == true)
        let unknown = try await ask(5, "tools/call", ["name": "example_nope"])
        #expect(unknown["error"]?["code"]?.numberValue == -32602)
    }
}

@Suite("a tool past its deadline, and hand-over")
struct LingeringTests {
    @Test("a tool still running past its deadline means the moment is not safe, though its call was answered")
    func lingeringIsNotQuiet() async throws {
        var table = ToolTable(prefix: "example_")
        table.deadline = .milliseconds(40)
        table.add(Tool("example_stubborn", title: "Stubborn", description: "Ignores being told to stop.", kind: .read)
            .input(Schema.object)) { _ in
            // Deaf to cancellation, as a tool in the middle of a write may be.
            await withCheckedContinuation { done in
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) { done.resume() }
            }
            return [:]
        }
        let server = MCPServer(engine: ToolEngine(table, name: "example", version: "1", instructions: ""))
        let line = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"example_stubborn"}}"#
        let reply = try #require(await server.handle(line: line))
        #expect(reply["result"]?["content"]?[0]?["text"]?.stringValue?.contains("E_TIMEOUT") == true)

        // Answered, and yet not over.
        await server.hold()
        #expect(await server.isQuiet == false)
        #expect(await server.handOver() == nil)
        #expect(await server.quiet(within: .seconds(3)))
        #expect(await server.handOver() != nil)
    }
}
