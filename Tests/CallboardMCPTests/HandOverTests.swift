// Hand-over (SPEC §5.5): one server holds, a value is taken, and another
// server made from it goes on where the first stopped. How the value gets
// from one build to the next is a product's, so here it is simply passed.

import os
import Testing
import CallboardJSON
@testable import CallboardMCP

private let versionKey = "io.modelcontextprotocol/protocolVersion"
private let capabilitiesKey = "io.modelcontextprotocol/clientCapabilities"
private let subscriptionKey = "io.modelcontextprotocol/subscriptionId"

/// An engine whose one tool waits until it is let go.
private actor GatedEngine: EngineClient {
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private(set) var started = 0

    func open() {
        waiting.forEach { $0.resume() }
        waiting = []
    }

    func catalogue() -> JSON { FakeEngine.catalogue }
    func call(name: String, arguments: JSON) async -> JSON {
        started += 1
        await withCheckedContinuation { waiting.append($0) }
        return ["ok": true]
    }
    func read(uri: String) throws -> JSON { throw EngineError("no resource") }
    func prompt(name: String, arguments: JSON) throws -> JSON { throw EngineError("no prompt") }
    func drainUpdates() -> [String] { [] }
}

private let otherTools: [JSON] = [["name": "look", "description": "Look, differently.", "inputSchema": ["type": "object"]]]

/// A session that has shaken hands, subscribed and listed its tools.
private func session(_ engine: FakeEngine, handsOver: Bool = true, lists: Bool = true) async -> MCPServer {
    let server = MCPServer(engine: engine, handsOver: handsOver)
    _ = await server.handle(line: request(1, "initialize", [
        "protocolVersion": "2025-06-18", "capabilities": ["roots": [:]],
        "clientInfo": ["name": "TestHost", "version": "3"]]))
    _ = await server.handle(line: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
    _ = await server.handle(line: request(2, "resources/subscribe", ["uri": "example://project"]))
    if lists { _ = await server.handle(line: request(3, "tools/list")) }
    return server
}

/// The value as a product would carry it: written out and read back.
private func carried(from server: MCPServer) async throws -> HandOver {
    await server.hold()
    let state = try #require(await server.handOver())
    let read = try #require(HandOver(json: try JSON.parse(state.json.stringified())))
    #expect(read == state)
    return read
}

@Suite("hand-over")
struct HandOverTests {
    @Test("a session carried to another server answers the next request with no new handshake")
    func carriedAcross() async throws {
        let first = await session(FakeEngine())
        let state = try await carried(from: first)
        #expect(state.revision == "2025-06-18")
        #expect(state.client["name"] == "TestHost")
        #expect(state.capabilities["roots"] != nil)
        #expect(state.subscriptions == ["example://project"])
        #expect(state.announcesTools)
        #expect(state.fingerprint?.count == 16)

        let engine = FakeEngine()
        await engine.answer("look", with: ["ok": true])
        let second = MCPServer(engine: engine, handsOver: true, resuming: state)
        #expect(await second.resume() == false)
        // The same tools: nothing to say.
        #expect(await second.flushNotifications().isEmpty)
        let called = try #require(await second.handle(line: request(4, "tools/call", ["name": "look"])))
        #expect(called["result"]?["isError"] == false)
        // The subscription came too, and is the session's as it was.
        #expect(await second.hasSubscriptions)
        await engine.changed("example://project")
        #expect(await second.flushNotifications() == [
            ["jsonrpc": "2.0", "method": "notifications/resources/updated", "params": ["uri": "example://project"]]])
    }

    @Test("what arrives during a hand-over is held, and answered by the server that takes over")
    func heldAndAnswered() async throws {
        let first = await session(FakeEngine())
        await first.hold()
        #expect(await first.handle(line: request(7, "tools/call", ["name": "look"])) == nil)
        #expect(await first.handle(line: request(8, "ping")) == nil)
        let state = try #require(await first.handOver())
        #expect(state.held.count == 2)
        // Taking the value changes nothing: a later one holds what came since.
        #expect(await first.handle(line: request(9, "ping")) == nil)
        #expect(await first.handOver()?.held.count == 3)

        let engine = FakeEngine()
        await engine.answer("look", with: ["ok": true])
        let second = MCPServer(engine: engine, resuming: state)
        #expect(await second.resume())
        let replies = await second.flushNotifications()
        #expect(replies.map { $0["id"]?.numberValue } == [7, 8])
        #expect(replies[0]["result"]?["isError"] == false)
        #expect(await engine.calls.count == 1)
        // Answered once.
        await second.resume()
        #expect(await second.flushNotifications().isEmpty)
    }

    @Test("past its limit a holding server refuses a request and drops a notification; let go, it answers what it held")
    func limitAndRelease() async throws {
        let server = await session(FakeEngine())
        let woken = Woken()
        await server.whenOwed { woken.note() }
        await server.hold(limit: 2)
        #expect(await server.handle(line: request(5, "ping")) == nil)
        #expect(await server.handle(line: request(6, "tools/list")) == nil)
        let refused = try #require(await server.handle(line: request(7, "ping")))
        #expect(refused["error"]?["code"]?.numberValue == -32000)
        #expect(await server.handle(line: #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":5}}"#) == nil)
        #expect(await server.handOver()?.held.count == 2)

        await server.release()
        #expect(woken.count == 1)
        #expect(await server.flushNotifications().map { $0["id"]?.numberValue } == [5, 6])
        #expect(await server.handOver() == nil)
        #expect(await server.handle(line: request(8, "ping")) != nil)
    }

    @Test("a call still running is not a safe moment, and no value is given until it is")
    func notSafeYet() async throws {
        let engine = GatedEngine()
        let server = MCPServer(engine: engine)
        _ = await server.handle(line: request(1, "initialize", ["protocolVersion": "2025-06-18"]))
        #expect(await server.isQuiet)
        // Not holding: no value, however quiet.
        #expect(await server.handOver() == nil)

        let call = Task { await server.handle(line: request(2, "tools/call", ["name": "look"])) }
        while await engine.started < 1 { try await Task.sleep(for: .milliseconds(2)) }
        await server.hold()
        #expect(await server.isQuiet == false)
        #expect(await server.handOver() == nil)
        #expect(await server.quiet(within: .milliseconds(30)) == false)

        await engine.open()
        // The call that was running is answered by the server it was sent to.
        #expect(await call.value?["id"] == 2)
        #expect(await server.quiet(within: .seconds(2)))
        #expect(await server.handOver() != nil)
    }

    @Test("a session is told the tool list changed when it did, once, and only if it was told it would be")
    func sessionNotice() async throws {
        let state = try await carried(from: await session(FakeEngine()))
        let changed = FakeEngine()
        await changed.offer(tools: otherTools)

        let second = MCPServer(engine: changed, handsOver: true, resuming: state)
        await second.resume()
        #expect(await second.flushNotifications() == [["jsonrpc": "2.0", "method": "notifications/tools/list_changed"]])
        // Told once: a third server with the same list as the second says nothing.
        let again = try await carried(from: second)
        let third = MCPServer(engine: changed, handsOver: true, resuming: again)
        await third.resume()
        #expect(await third.flushNotifications().isEmpty)

        // A host that never asked for the list holds none to be stale.
        let unlisted = try await carried(from: await session(FakeEngine(), lists: false))
        #expect(unlisted.fingerprint == nil)
        let quiet = MCPServer(engine: changed, handsOver: true, resuming: unlisted)
        await quiet.resume()
        #expect(await quiet.flushNotifications().isEmpty)

        // A session told at its handshake that nothing is announced is not
        // sent what it was told it would not be.
        let plain = await session(FakeEngine(), handsOver: false)
        let hello = try #require(await plain.handle(line: request(9, "initialize", ["protocolVersion": "2025-06-18"])))
        #expect(hello["result"]?["capabilities"]?["tools"]?["listChanged"] == false)
        let untold = try await carried(from: plain)
        #expect(untold.announcesTools == false)
        let silent = MCPServer(engine: changed, handsOver: true, resuming: untold)
        await silent.resume()
        #expect(await silent.flushNotifications().isEmpty)
    }

    @Test("without a session the notice goes to the listening requests that asked for it, and to no other")
    func listeningNotice() async throws {
        let meta: JSON = [versionKey: "2026-07-28", capabilitiesKey: [:]]
        let first = MCPServer(engine: FakeEngine(), handsOver: true)
        let asked = try #require(await first.handle(line: request(1, "subscriptions/listen",
            ["_meta": meta, "notifications": ["toolsListChanged": true, "resourceSubscriptions": ["example://project"]]])))
        #expect(asked["params"]?["notifications"]?["toolsListChanged"] == true)
        _ = await first.handle(line: request(2, "subscriptions/listen",
            ["_meta": meta, "notifications": ["resourceSubscriptions": ["example://script"]]]))
        let listed = try #require(await first.handle(line: request(3, "tools/list", ["_meta": meta])))
        #expect(listed["result"]?["tools"]?.arrayValue != nil)
        let discovered = try #require(await first.handle(line: request(4, "server/discover", ["_meta": meta])))
        #expect(discovered["result"]?["capabilities"]?["tools"]?["listChanged"] == true)

        let state = try await carried(from: first)
        #expect(state.revision == nil)
        #expect(state.listening.map(\.tools) == [true, false])

        let engine = FakeEngine()
        await engine.offer(tools: otherTools)
        let second = MCPServer(engine: engine, handsOver: true, resuming: state)
        await second.resume()
        #expect(await second.flushNotifications() == [
            ["jsonrpc": "2.0", "method": "notifications/tools/list_changed",
             "params": ["_meta": [subscriptionKey: 1]]]])
        // The subscriptions are still open on the new server.
        await engine.changed("example://script")
        let updates = await second.flushNotifications()
        #expect(updates.count == 1)
        #expect(updates.first?["params"]?["_meta"]?[subscriptionKey] == 2)

        // A server whose product does not hand over agrees to no such notice.
        let plain = MCPServer(engine: FakeEngine())
        let ack = try #require(await plain.handle(line: request(1, "subscriptions/listen",
            ["_meta": meta, "notifications": ["toolsListChanged": true]])))
        #expect(ack["params"]?["notifications"]?.objectValue?.keys == [])
    }

    @Test("a value in a format this build does not know is not read")
    func unknownFormat() throws {
        #expect(HandOver(json: ["handOver": 2, "held": []]) == nil)
        #expect(HandOver(json: ["held": []]) == nil)
        #expect(HandOver(json: "nonsense") == nil)
        #expect(HandOver(json: ["handOver": 1]) == HandOver())
    }
}

/// Counts the times a server said something was owed.
private final class Woken: Sendable {
    private let times = OSAllocatedUnfairLock(initialState: 0)
    func note() { times.withLock { $0 += 1 } }
    var count: Int { times.withLock { $0 } }
}
