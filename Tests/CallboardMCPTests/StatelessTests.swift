// The stateless revision (SPEC §5.1): no opening exchange, the revision
// named on every request, and every result saying what it is. These mirror
// the Rust kit's tests of the same behaviour, so that P1 — one behaviour,
// two kits — is something a test run says and not something hoped.

import Foundation
import Testing
import CallboardJSON
@testable import CallboardMCP

private let versionKey = "io.modelcontextprotocol/protocolVersion"
private let capabilitiesKey = "io.modelcontextprotocol/clientCapabilities"
private let serverInfoKey = "io.modelcontextprotocol/serverInfo"

/// The parameters of a stateless request: the revision in `_meta`, and
/// whatever the method itself takes beside it.
private func stateless(_ revision: String = "2026-07-28", extra: [(String, JSON)] = []) -> JSON {
    .object(JSONObject([("_meta", [versionKey: .string(revision), capabilitiesKey: [:]] as JSON)] + extra))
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

    @Test("a stateless request must say what its client can do")
    func clientCapabilitiesRequired() async throws {
        let server = MCPServer(engine: FakeEngine())
        // The revision requires the client's capabilities on every request,
        // and exempts none: not discovery, and not a listening request.
        for method in ["tools/list", "server/discover", "subscriptions/listen"] {
            let reply = try #require(await server.handle(line: request(1, method,
                ["_meta": [versionKey: "2026-07-28"], "notifications": [:]])))
            #expect(reply["error"]?["code"]?.numberValue == -32602, "\(method)")
            #expect(reply["error"]?["message"]?.stringValue?.contains(capabilitiesKey) == true, "\(method)")
        }
        #expect(await server.hasSubscriptions == false)
        // Capabilities that are not an object are not capabilities.
        let odd = try #require(await server.handle(line: request(2, "tools/list",
            ["_meta": [versionKey: "2026-07-28", capabilitiesKey: true]])))
        #expect(odd["error"]?["code"]?.numberValue == -32602)
        // A revision the kit does not speak is still what is said first.
        let unknown = try #require(await server.handle(line: request(3, "tools/list",
            ["_meta": [versionKey: "2031-01-01"]])))
        #expect(unknown["error"]?["code"]?.numberValue == -32022)
        // A session's request has no such metadata and needs none.
        let sessioned = try #require(await server.handle(line: request(4, "tools/list")))
        #expect(sessioned["result"]?["tools"]?.arrayValue != nil)
    }

    @Test("the stateless revision has no opening exchange to answer")
    func noInitialize() async throws {
        let engine = FakeEngine()
        let server = MCPServer(engine: engine)
        _ = await server.handle(line: request(1, "resources/subscribe", ["uri": "example://project"]))

        let reply = try #require(await server.handle(line:
            request(2, "initialize", stateless(extra: [("protocolVersion", "2025-06-18")]))))
        #expect(reply["error"]?["code"]?.numberValue == -32601)
        #expect(reply["error"]?["data"]?["supported"]?[0] == "2026-07-28")
        #expect(reply["result"] == nil)
        // Its notice is a notification like any other: never answered.
        let notice: JSON = ["jsonrpc": "2.0", "method": "notifications/initialized", "params": stateless()]
        #expect(await server.handle(line: notice.stringified()) == nil)
        // Neither began a session: the subscription made before a
        // handshake is still waiting for one.
        #expect(await server.hasSubscriptions == false)

        // A session's opening exchange is answered as it always was.
        let hello = try #require(await server.handle(line: request(3, "initialize", ["protocolVersion": "2025-06-18"])))
        #expect(hello["result"]?["protocolVersion"] == "2025-06-18")
        #expect(await server.hasSubscriptions)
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

private let subscriptionKey = "io.modelcontextprotocol/subscriptionId"

private func listen(_ id: JSON, _ notifications: JSON) -> String {
    (["jsonrpc": "2.0", "id": id, "method": "subscriptions/listen",
      "params": stateless(extra: [("notifications", notifications)])] as JSON).stringified()
}

private func cancel(_ id: JSON) -> String {
    (["jsonrpc": "2.0", "method": "notifications/cancelled", "params": ["requestId": id]] as JSON).stringified()
}

@Suite("subscriptions/listen")
struct ListenTests {
    @Test("a listening request is acknowledged with what the server will send, and not answered")
    func acknowledged() async throws {
        let server = MCPServer(engine: FakeEngine())
        #expect(await server.hasSubscriptions == false)

        let ack = try #require(await server.handle(line: listen("listen-1",
            ["toolsListChanged": true, "resourceSubscriptions": ["example://project"]])))
        // A notification, carrying the request's id as the subscription's.
        #expect(ack == [
            "jsonrpc": "2.0", "method": "notifications/subscriptions/acknowledged",
            "params": ["_meta": [subscriptionKey: "listen-1"],
                       // The tool list never changes while the server runs,
                       // so that kind is left out.
                       "notifications": ["resourceSubscriptions": ["example://project"]]],
        ])
        // Somebody is waiting now, so the transport has a reason to ask
        // the engine while the host is quiet.
        #expect(await server.hasSubscriptions)

        // Asked for nothing it sends, it agrees to nothing, and says so.
        let none = try #require(await server.handle(line: listen(2, ["promptsListChanged": true])))
        #expect(none["params"] == ["_meta": [subscriptionKey: 2], "notifications": [:]])

        // A listening request with no filter is the caller's mistake.
        let bare = try #require(await server.handle(line: request(3, "subscriptions/listen", stateless())))
        #expect(bare["error"]?["code"]?.numberValue == -32602)

        // Before the stateless revision there is no such method.
        let sessioned = try #require(await server.handle(line:
            request(4, "subscriptions/listen", ["notifications": [:]])))
        #expect(sessioned["error"]?["code"]?.numberValue == -32601)

        // A host asking statelessly is told resource subscriptions are served.
        let found = try #require(await server.handle(line: request(5, "server/discover", stateless())))
        #expect(found["result"]?["capabilities"]?["resources"]?["subscribe"] == true)
    }

    @Test("a change is announced on the subscriptions that asked for it, under each one's id")
    func announced() async throws {
        let engine = FakeEngine()
        let server = MCPServer(engine: engine)
        _ = await server.handle(line: listen(1, ["resourceSubscriptions": ["example://project"]]))
        _ = await server.handle(line: listen("two", ["resourceSubscriptions": ["example://project", "example://script"]]))

        await engine.changed("example://project", "example://warnings", "example://project", "example://script")
        let notifications = await server.flushNotifications()
        func updated(_ id: JSON, _ uri: String) -> JSON {
            ["jsonrpc": "2.0", "method": "notifications/resources/updated",
             "params": ["_meta": [subscriptionKey: id], "uri": .string(uri)]]
        }
        // Once each, however often it changed; nothing for what nobody
        // asked about; nothing on a subscription that did not name it.
        #expect(notifications == [updated(1, "example://project"),
                                  updated("two", "example://project"), updated("two", "example://script")])
        #expect(await server.flushNotifications().isEmpty)

        // Cancelling the request ends its subscription, with no reply.
        #expect(await server.handle(line: cancel(1)) == nil)
        await engine.changed("example://project")
        #expect(await server.flushNotifications() == [updated("two", "example://project")])
        #expect(await server.handle(line: cancel("two")) == nil)
        #expect(await server.hasSubscriptions == false)
        await engine.changed("example://project")
        #expect(await server.flushNotifications().isEmpty)
    }

    @Test("a change nobody was listening for is not kept for whoever listens next")
    func nothingOwedToALaterListener() async throws {
        let engine = FakeEngine()
        let server = MCPServer(engine: engine)
        // Changed with nobody there at all, then with a host that has not
        // asked about it.
        await engine.changed("example://project")
        _ = await server.handle(line: listen(1, ["resourceSubscriptions": ["example://project"]]))
        #expect(await server.flushNotifications().isEmpty)
        #expect(await engine.pendingUpdates == 0)

        // The same for a session: subscribing does not reach back.
        let sessioned = await initialisedServer(engine)
        await engine.changed("example://script")
        _ = await sessioned.handle(line: request(1, "resources/subscribe", ["uri": "example://script"]))
        #expect(await sessioned.flushNotifications().isEmpty)

        // What changes from here on is announced as before.
        await engine.changed("example://project")
        #expect(await server.flushNotifications().count == 1)
    }

    @Test("a session's subscriptions and a listening request are told apart, and neither loses a change")
    func besideASession() async throws {
        let engine = FakeEngine()
        let server = MCPServer(engine: engine)
        // Subscribed before the handshake: nothing may be said yet.
        _ = await server.handle(line: request(1, "resources/subscribe", ["uri": "example://script"]))
        _ = await server.handle(line: listen(2, ["resourceSubscriptions": ["example://project"]]))
        await engine.changed("example://script", "example://project")
        // The listening request is told now, in its own shape…
        #expect(await server.flushNotifications() == [
            ["jsonrpc": "2.0", "method": "notifications/resources/updated",
             "params": ["_meta": [subscriptionKey: 2], "uri": "example://project"]],
        ])
        // …and the session after its handshake, in the session's.
        _ = await server.handle(line: request(3, "initialize", ["protocolVersion": "2025-06-18"]))
        #expect(await server.flushNotifications() == [
            ["jsonrpc": "2.0", "method": "notifications/resources/updated", "params": ["uri": "example://script"]],
        ])
    }
}
