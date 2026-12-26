// The stateless revision (SPEC §5.1): no opening exchange, the revision
// named on every request, and every result saying what it is. These mirror
// the Rust kit's tests of the same behaviour, so that P1 — one behaviour,
// two kits — is something a test run says and not something hoped.

import Foundation
import Testing
import CallboardJSON
@testable import CallboardMCP

private let versionKey = "io.modelcontextprotocol/protocolVersion"
private let serverInfoKey = "io.modelcontextprotocol/serverInfo"

/// The parameters of a stateless request: the revision in `_meta`, and
/// whatever the method itself takes beside it.
private func stateless(_ revision: String = "2026-07-28", extra: [(String, JSON)] = []) -> JSON {
    .object(JSONObject([("_meta", [versionKey: .string(revision)] as JSON)] + extra))
}

@Suite("the stateless revision")
struct StatelessTests {
    @Test("a stateless request is answered without an opening exchange")
    func noOpeningExchange() async throws {
        let engine = FakeEngine()
        await engine.answer("place", with: ["ok": true, "data": ["id": "hero"]])
        // No initialize: the server has only just been made.
        let server = MCPServer(engine: engine)

        let listed = try #require(await server.handle(line: request(1, "tools/list", stateless())))
        #expect(listed["result"]?["resultType"] == "complete")
        #expect(listed["result"]?["_meta"]?[serverInfoKey]?["name"] == "example")
        #expect(listed["result"]?["tools"]?.arrayValue?.count == 4)

        let refused = try #require(await server.handle(line: request(2, "tools/list", stateless("2031-01-01"))))
        #expect(refused["error"]?["code"]?.numberValue == -32022)
        #expect(refused["error"]?["data"]?["requested"] == "2031-01-01")
        #expect(refused["error"]?["data"]?["supported"]?[0] == "2026-07-28")
        #expect(refused["result"] == nil)

        // Discovery is answered with or without a revision.
        let found = try #require(await server.handle(line: request(3, "server/discover")))
        #expect(found["result"]?["supportedVersions"]
                == .array((MCP_STATELESS_VERSIONS + MCP_PROTOCOL_VERSIONS).map(JSON.string)))
        #expect(found["result"]?["capabilities"]?["tools"]?["listChanged"] == false)
        #expect(found["result"]?["instructions"] == "Example is a shot-score server.")
        #expect(found["result"]?["resultType"] == "complete")
        #expect(found["result"]?["_meta"]?[serverInfoKey]?["version"] == "9.9")

        let called = try #require(await server.handle(line: request(4, "tools/call",
            stateless(extra: [("name", "place"), ("arguments", ["kind": "capsule"])]))))
        #expect(called["result"]?["resultType"] == "complete")
        #expect(called["result"]?["isError"] == false)
        let text = try #require(called["result"]?["content"]?[0]?["text"]?.stringValue)
        #expect(try JSON.parse(text)["data"]?["id"] == "hero")
    }

    @Test("the stateless revision has no ping, and says how long a result may be kept")
    func noPingAndCachingHints() async throws {
        let engine = FakeEngine()
        await engine.serve("example://project", body: ["title": "Rooftop"])
        let server = MCPServer(engine: engine)

        let ping = try #require(await server.handle(line: request(1, "ping", stateless())))
        #expect(ping["error"]?["code"]?.numberValue == -32601, "ping was removed in 2026-07-28")
        // Before that revision it is still answered.
        #expect(try #require(await server.handle(line: request(2, "ping")))["result"] == [:])

        func kept(_ method: String, _ extra: [(String, JSON)] = []) async throws -> [JSON?] {
            let reply = try #require(await server.handle(line: request(3, method, stateless(extra: extra))))
            let result = try #require(reply["result"], "\(method): \(reply)")
            #expect(result["resultType"] == "complete", "\(method)")
            return [result["ttlMs"], result["cacheScope"]]
        }
        for method in ["server/discover", "tools/list", "prompts/list", "resources/templates/list"] {
            #expect(try await kept(method) == [300_000, "private"], "\(method)")
        }
        // What can change between two calls is not to be kept.
        #expect(try await kept("resources/list") == [0, "private"])
        #expect(try await kept("resources/read", [("uri", "example://project")]) == [0, "private"])
        // A call and a prompt carry no caching hints at all.
        #expect(try await kept("tools/call", [("name", "look")]) == [JSON?.none, JSON?.none])
        #expect(try await kept("prompts/get", [("name", "start_a_scene"), ("arguments", ["note": "x"])])
                == [JSON?.none, JSON?.none])
    }

    @Test("what the stateless revision removed is refused there, and still answered before it")
    func removedMethods() async throws {
        let server = MCPServer(engine: FakeEngine())
        for (method, extra) in [("logging/setLevel", [("level", "info" as JSON)]),
                                ("resources/subscribe", [("uri", "example://project")]),
                                ("resources/unsubscribe", [("uri", "example://project")])] {
            let refused = try #require(await server.handle(line: request(1, method, stateless(extra: extra))))
            #expect(refused["error"]?["code"]?.numberValue == -32601, "\(method)")
            let answered = try #require(await server.handle(line: request(2, method, .object(JSONObject(extra)))))
            #expect(answered["result"] == [:], "\(method)")
        }
        // A refused subscription is not a subscription.
        #expect(await server.hasSubscriptions == false)
    }

    @Test("a sessioned reply is what it was: no result type, no lifetime, no name in _meta")
    func sessionedUnchanged() async throws {
        let server = await initialisedServer(FakeEngine())
        let listed = try #require(await server.handle(line: request(1, "tools/list")))
        #expect(listed["result"]?.objectValue?.keys == ["tools"])
        let hello = try #require(await server.handle(line: request(2, "initialize", ["protocolVersion": "2025-03-26"])))
        #expect(hello["result"]?.objectValue?.keys == ["protocolVersion", "capabilities", "serverInfo", "instructions"])
        #expect(hello["result"]?["protocolVersion"] == "2025-03-26")
    }

    @Test("a stateless listing is answered when the engine is not there to name itself")
    func engineAbsent() async throws {
        let server = MCPServer(engine: FakeEngine(ready: false), name: "example", version: "1.0")
        let found = try #require(await server.handle(line: request(1, "server/discover", stateless())))
        #expect(found["result"]?["resultType"] == "complete")
        #expect(found["result"]?["_meta"]?[serverInfoKey] == ["name": "example", "version": "1.0"])
        #expect(found["result"]?["supportedVersions"]?[0] == "2026-07-28")
        // A name the server made up for want of the engine's is not one to keep.
        #expect(found["result"]?["ttlMs"] == 0)
    }
}
