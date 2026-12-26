// The pipe, end to end: bytes in one descriptor, lines out of another.
// These are the only tests that go through `StdioTransport`; everything
// about *what* is said is tested against `MCPServer` directly.

import Foundation
import os
import Testing
import CallboardJSON
@testable import CallboardMCP
import CallboardTransport

/// A transport between two pipes, as a host holds one.
private struct Session {
    let input = Pipe()
    let output = Pipe()

    func transport(idleInterval: Duration = .milliseconds(500),
                   maxLineBytes: Int = StdioTransport.defaultMaxLineBytes) -> StdioTransport {
        StdioTransport(input: input.fileHandleForReading.fileDescriptor,
                       output: output.fileHandleForWriting.fileDescriptor,
                       idleInterval: idleInterval, maxLineBytes: maxLineBytes)
    }

    func send(_ text: String) { input.fileHandleForWriting.write(Data(text.utf8)) }

    /// The host going away.
    func hangUp() { try? input.fileHandleForWriting.close() }

    /// Everything the server wrote, one parsed message per line. Anything
    /// on the pipe that is not a JSON object on a line of its own fails
    /// here, which is the "stdout carries protocol lines only" rule.
    func transcript() throws -> [JSON] {
        try? output.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.isEmpty || text.hasSuffix("\n"))
        return try text.split(separator: "\n", omittingEmptySubsequences: false).dropLast().map {
            let message = try JSON.parse(String($0))
            #expect(message.objectValue != nil)
            return message
        }
    }
}

/// An engine whose one tool takes as long as it is told to, and says
/// whether it was stopped.
private actor SlowEngine: EngineClient {
    private(set) var started = 0
    private(set) var stopped = 0
    private(set) var finished = 0
    /// Calls inside the engine at this moment, and the most there ever were.
    private var inside = 0
    private(set) var most = 0

    func catalogue() -> JSON {
        ["server": ["name": "example", "version": "1"], "instructions": "",
         "tools": [["name": "wait", "description": "Waits.", "inputSchema": ["type": "object"]]],
         "resources": [], "prompts": []]
    }

    func call(name: String, arguments: JSON) async -> JSON {
        started += 1
        inside += 1
        most = max(most, inside)
        defer { inside -= 1 }
        do {
            try await Task.sleep(for: .milliseconds(Int(arguments["ms"]?.numberValue ?? 0)))
        } catch {
            stopped += 1
            return ["ok": false, "code": "E_TIMEOUT", "error": "stopped"]
        }
        finished += 1
        return ["ok": true]
    }

    func read(uri: String) throws -> JSON { throw EngineError("no resource") }
    func prompt(name: String, arguments: JSON) throws -> JSON { throw EngineError("no prompt") }
    func drainUpdates() -> [String] { [] }
}

private func wait(_ id: Int, ms: Int) -> String {
    request(id, "tools/call", ["name": "wait", "arguments": ["ms": .number(Double(ms))]]) + "\n"
}

@Suite("lines off the pipe")
struct PipeLinesTests {
    @Test("a line is what lies between two newlines, however the reads fall")
    func splitting() {
        var lines = PipeLines()
        #expect(lines.append(Array("one\ntw".utf8)[...]) == [.text(Array("one".utf8))])
        #expect(lines.append(Array("o".utf8)[...]).isEmpty)
        #expect(lines.append(Array("\n\nthree\r\nfo".utf8)[...]) == [.text(Array("two".utf8)), .text([]), .text(Array("three\r".utf8))])
        #expect(lines.finish() == .text(Array("fo".utf8)))
        #expect(lines.finish() == nil)
        // A slice that does not start at zero is read where it starts.
        let padded = Array("__a\nb\n".utf8)
        #expect(lines.append(padded[2...]) == [.text([0x61]), .text([0x62])])
    }

    @Test("a long line is searched for its newline once, not once per read")
    func oneLookPerByte() {
        // 4 MiB in the 64 KiB reads the transport makes. Looking through
        // everything held on each read would examine some 130 MiB here.
        var lines = PipeLines()
        let chunk = [UInt8](repeating: 0x78, count: 65536)
        for _ in 0..<64 { #expect(lines.append(chunk[...]).isEmpty) }
        let found = lines.append([0x0A, 0x79][...])
        #expect(found == [.text([UInt8](repeating: 0x78, count: 4 << 20))])
        #expect(lines.examined == (4 << 20) + 2)
        #expect(lines.finish() == .text([0x79]))
    }

    @Test("a line of exactly the limit is a line; one byte more and it is too long, and the line after it is read")
    func atTheLimit() {
        var lines = PipeLines(limit: 8)
        #expect(lines.append(Array("12345678\n123456789\nnext\n".utf8)[...])
                == [.text(Array("12345678".utf8)), .tooLong, .text(Array("next".utf8))])
        // The newline is not counted, and neither is how the reads fall.
        #expect(lines.append(Array("1234".utf8)[...]).isEmpty)
        #expect(lines.append(Array("5678".utf8)[...]).isEmpty)
        #expect(lines.append(Array("9".utf8)[...]).isEmpty)
        #expect(lines.append(Array("\nok\n".utf8)[...]) == [.tooLong, .text(Array("ok".utf8))])
        // Too long with no newline after it is still too long, once.
        #expect(lines.append(Array("123456789".utf8)[...]).isEmpty)
        #expect(lines.finish() == .tooLong)
        #expect(lines.finish() == nil)
    }

    @Test("what is held of a line too long does not grow with its length")
    func heldToTheLimit() {
        // 16 MiB of one line against a limit of 1 MiB, in the transport's
        // reads: never more than the limit is held, each byte is still
        // looked at once, and the line after is whole.
        var lines = PipeLines(limit: 1 << 20)
        let chunk = [UInt8](repeating: 0x78, count: 65536)
        for _ in 0..<256 { #expect(lines.append(chunk[...]).isEmpty) }
        #expect(lines.append(Array("\nnext\n".utf8)[...]) == [.tooLong, .text(Array("next".utf8))])
        #expect(lines.mostHeld <= 1 << 20)
        #expect(lines.examined == (16 << 20) + 6)
    }
}

@Suite("the stdio loop while a call runs")
struct OutOfTurnTests {
    @Test("ping is answered while a call runs, and everything else waits its turn behind it")
    func pingOvertakes() async throws {
        let engine = SlowEngine()
        let session = Session()
        session.send(request(1, "initialize", ["protocolVersion": "2025-06-18"]) + "\n"
            + wait(2, ms: 300)
            + request(3, "tools/list") + "\n"
            + request(4, "ping") + "\n"
            + wait(5, ms: 1))
        session.hangUp()
        await session.transport().run(MCPServer(engine: engine))

        let ids = try session.transcript().map { $0["id"]?.numberValue }
        // The ping overtook the call; the listing and the second call,
        // which arrived before the ping, did not.
        #expect(ids == [1, 4, 2, 3, 5])
        // One call at a time: the engine was never asked two things at once.
        #expect(await engine.most == 1)
        #expect(await engine.finished == 2)
    }

    @Test("a cancelled call is told to stop and is not answered, running or still waiting")
    func cancelled() async throws {
        let engine = SlowEngine()
        let session = Session()
        let cancel = { (id: Int) in
            (["jsonrpc": "2.0", "method": "notifications/cancelled",
              "params": ["requestId": .number(Double(id))]] as JSON).stringified() + "\n"
        }
        // The first is cancelled while it runs, the second while it waits
        // behind the first; the third is left alone.
        session.send(wait(1, ms: 30_000) + wait(2, ms: 30_000) + wait(3, ms: 1))
        let transport = session.transport()
        let began = ContinuousClock.now
        let serving = Task { await transport.run(MCPServer(engine: engine)) }
        while await engine.started < 1 { try await Task.sleep(for: .milliseconds(5)) }
        session.send(cancel(2) + cancel(1) + request(4, "ping") + "\n")
        session.hangUp()
        await serving.value
        #expect(ContinuousClock.now - began < .seconds(5))

        let ids = try session.transcript().map { $0["id"]?.numberValue }
        #expect(ids.sorted { ($0 ?? 0) < ($1 ?? 0) } == [3, 4])
        #expect(await engine.started == 2, "the call cancelled while it waited never began")
        #expect(await engine.stopped == 1)
        #expect(await engine.finished == 1)
    }

    @Test("a server that took a connection over answers what was held before it reads anything")
    func resumedOverThePipe() async throws {
        let first = MCPServer(engine: FakeEngine())
        _ = await first.handle(line: request(1, "initialize", ["protocolVersion": "2025-06-18"]))
        await first.hold()
        #expect(await first.handle(line: request(7, "ping")) == nil)
        let state = try #require(await first.handOver())

        let session = Session()
        session.send(request(8, "tools/list") + "\n")
        session.hangUp()
        await session.transport().run(MCPServer(engine: FakeEngine(), resuming: state))
        let replies = try session.transcript()
        // No initialize was sent on this pipe, and none was needed.
        #expect(replies.map { $0["id"]?.numberValue } == [7, 8])
        #expect(replies[1]["result"]?["tools"]?.arrayValue != nil)
    }

    /// A server holding the given lines, and what it leaves.
    private func left(_ lines: [String]) async throws -> HandOver {
        let first = MCPServer(engine: FakeEngine())
        await first.hold()
        for line in lines { #expect(await first.handle(line: line) == nil) }
        return try #require(await first.handOver())
    }

    @Test("a ping sent while a held call is replayed is answered before the call is")
    func pingDuringReplay() async throws {
        let state = try await left([wait(7, ms: 400), request(8, "tools/list")])
        let engine = SlowEngine()
        let session = Session()
        let transport = session.transport()
        let serving = Task { await transport.run(MCPServer(engine: engine, resuming: state)) }
        while await engine.started < 1 { try await Task.sleep(for: .milliseconds(5)) }
        session.send(request(9, "ping") + "\n")
        session.hangUp()
        await serving.value
        // The ping overtook the held call; the held listing kept its place.
        #expect(try session.transcript().map { $0["id"]?.numberValue } == [9, 7, 8])
    }

    @Test("a held call cancelled while it is replayed is stopped and not answered; one cancelled in what was held never starts")
    func cancelledDuringReplay() async throws {
        let cancel = { (id: Int) in
            (["jsonrpc": "2.0", "method": "notifications/cancelled",
              "params": ["requestId": .number(Double(id))]] as JSON).stringified()
        }
        let state = try await left([wait(7, ms: 30_000), wait(8, ms: 30_000), cancel(8)])
        let engine = SlowEngine()
        let session = Session()
        let transport = session.transport()
        let began = ContinuousClock.now
        let serving = Task { await transport.run(MCPServer(engine: engine, resuming: state)) }
        while await engine.started < 1 { try await Task.sleep(for: .milliseconds(5)) }
        session.send(cancel(7) + "\n" + request(9, "ping") + "\n")
        session.hangUp()
        await serving.value
        #expect(ContinuousClock.now - began < .seconds(5))
        #expect(try session.transcript().map { $0["id"]?.numberValue } == [9])
        #expect(await engine.started == 1)
        #expect(await engine.stopped == 1)
    }

    @Test("a server that stops holding answers what it held, though the host says nothing more")
    func releasedOverThePipe() async throws {
        let server = MCPServer(engine: FakeEngine())
        let session = Session()
        let transport = session.transport(idleInterval: .seconds(3600))
        let serving = Task { await transport.run(server) }
        await server.hold()
        session.send(request(1, "ping") + "\n" + wait(2, ms: 1))
        while await server.handOver()?.held.count != 2 { try await Task.sleep(for: .milliseconds(5)) }
        await server.release()
        // Nothing else arrives; the replies must come all the same.
        try await Task.sleep(for: .milliseconds(200))
        session.hangUp()
        await serving.value
        #expect(try session.transcript().map { $0["id"]?.numberValue } == [1, 2])
    }

    @Test("a ping sent while a call let go by a hand-over called off runs is answered before the call is")
    func pingDuringRelease() async throws {
        let engine = SlowEngine()
        let server = MCPServer(engine: engine)
        let session = Session()
        let transport = session.transport(idleInterval: .seconds(3600))
        let serving = Task { await transport.run(server) }
        await server.hold()
        session.send(wait(7, ms: 400) + request(8, "tools/list") + "\n")
        while await server.handOver()?.held.count != 2 { try await Task.sleep(for: .milliseconds(5)) }
        // Letting go does not wait for what was held to be answered.
        let began = ContinuousClock.now
        await server.release()
        #expect(ContinuousClock.now - began < .milliseconds(200))
        while await engine.started < 1 { try await Task.sleep(for: .milliseconds(5)) }
        session.send(request(9, "ping") + "\n")
        session.hangUp()
        await serving.value
        // The ping overtook the held call; the held listing kept its place.
        #expect(try session.transcript().map { $0["id"]?.numberValue } == [9, 7, 8])
        #expect(await server.handOver() == nil)
    }

    @Test("a call let go by a hand-over called off and then cancelled is stopped and not answered; one cancelled while held never starts")
    func cancelledDuringRelease() async throws {
        let cancel = { (id: Int) in
            (["jsonrpc": "2.0", "method": "notifications/cancelled",
              "params": ["requestId": .number(Double(id))]] as JSON).stringified() + "\n"
        }
        let engine = SlowEngine()
        let server = MCPServer(engine: engine)
        let session = Session()
        let transport = session.transport(idleInterval: .seconds(3600))
        let began = ContinuousClock.now
        let serving = Task { await transport.run(server) }
        await server.hold()
        session.send(wait(7, ms: 30_000) + wait(8, ms: 30_000))
        while await server.handOver()?.held.count != 2 { try await Task.sleep(for: .milliseconds(5)) }
        // Once both are held, so that the cancellation is held with them
        // and is not heard while the second is still on its way.
        session.send(cancel(8))
        while await server.handOver()?.held.count != 3 { try await Task.sleep(for: .milliseconds(5)) }
        await server.release()
        while await engine.started < 1 { try await Task.sleep(for: .milliseconds(5)) }
        session.send(cancel(7) + request(9, "ping") + "\n")
        session.hangUp()
        await serving.value
        #expect(ContinuousClock.now - began < .seconds(5))
        #expect(try session.transcript().map { $0["id"]?.numberValue } == [9])
        #expect(await engine.started == 1)
        #expect(await engine.stopped == 1)
    }

    @Test("a line that arrives after a hand-over is called off is answered behind what was held, not before")
    func orderAfterRelease() async throws {
        let server = MCPServer(engine: SlowEngine())
        let session = Session()
        let transport = session.transport(idleInterval: .seconds(3600))
        let serving = Task { await transport.run(server) }
        await server.hold()
        session.send(wait(1, ms: 100) + request(2, "tools/list") + "\n")
        while await server.handOver()?.held.count != 2 { try await Task.sleep(for: .milliseconds(5)) }
        await server.release()
        session.send(request(3, "tools/list") + "\n" + wait(4, ms: 1))
        session.hangUp()
        await serving.value
        #expect(try session.transcript().map { $0["id"]?.numberValue } == [1, 2, 3, 4])
    }

    @Test("a 4 MiB line that is not a message is answered, and the next request with it, in well under a second each")
    func hugeLine() async throws {
        let session = Session()
        let transport = session.transport()
        let serving = Task { await transport.run(MCPServer(engine: FakeEngine())) }
        // Written from another thread: a pipe holds far less than this, so
        // the writer has to be read from while it writes.
        let began = ContinuousClock.now
        let writing = Task.detached {
            session.send(String(repeating: "x", count: 4 << 20) + "\n" + request(2, "ping") + "\n")
            session.hangUp()
        }
        await writing.value
        await serving.value
        let took = ContinuousClock.now - began
        let replies = try session.transcript()
        #expect(replies.map { $0["error"]?["code"]?.numberValue } == [-32700, nil])
        #expect(replies.last?["id"] == 2)
        // The quadratic reader took eight seconds here in a debug build.
        #expect(took < .seconds(2), "took \(took)")
    }

    @Test("a request just under the limit is served; one over it is refused with a parse error and no id, and the next is answered")
    func lineLimit() async throws {
        let session = Session()
        let limit = 1 << 20
        // A ping padded to the limit exactly, and the same one byte longer.
        func ping(_ id: Int, bytes: Int) -> String {
            let bare = request(id, "ping", ["pad": ""])
            return request(id, "ping", ["pad": .string(String(repeating: "x", count: bytes - bare.utf8.count))])
        }
        #expect(ping(1, bytes: limit).utf8.count == limit)
        let transport = session.transport(maxLineBytes: limit)
        let serving = Task { await transport.run(MCPServer(engine: FakeEngine())) }
        let writing = Task.detached {
            session.send(ping(1, bytes: limit) + "\n" + ping(2, bytes: limit + 1) + "\n" + request(3, "ping") + "\n")
            session.hangUp()
        }
        await writing.value
        await serving.value
        let replies = try session.transcript()
        #expect(replies.count == 3)
        #expect(replies[0]["id"] == 1)
        #expect(replies[0]["result"] != nil)
        #expect(replies[1]["id"] == JSON.null)
        #expect(replies[1]["error"]?["code"]?.numberValue == -32700)
        #expect(replies[1]["error"]?["message"]?.stringValue == "Parse error: a line is limited to \(limit) bytes")
        #expect(replies[2]["id"] == 3)
        #expect(replies[2]["result"] != nil)
    }

    @Test("the limit a host is held to is the crate's, 16 MiB, and a quarter of the socket's")
    func limits() {
        #expect(StdioTransport.defaultMaxLineBytes == 16 << 20)
        #expect(StdioTransport.defaultMaxLineBytes * 4 == SocketServer.defaultMaxLineBytes)
    }

    @Test("a line that is not JSON is answered while a call runs, and the call is still answered")
    func garbageMeanwhile() async throws {
        let session = Session()
        session.send(wait(1, ms: 200) + "{not json\n")
        session.hangUp()
        await session.transport().run(MCPServer(engine: SlowEngine()))
        let replies = try session.transcript()
        #expect(replies.count == 2)
        #expect(replies[0]["error"]?["code"]?.numberValue == -32700)
        #expect(replies[1]["id"]?.numberValue == 1)
    }
}

@Suite("stdio transport")
struct TransportTests {
    /// The session CI pipes into the binary (`.github/workflows/ci.yml`):
    /// the handshake has to work before an engine does, and both replies
    /// have to be out before the process notices its stdin has closed.
    @Test("answers CI's scripted session: initialize at 2025-06-18, then ping")
    func scriptedSession() async throws {
        let session = Session()
        session.send("""
        {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{}}}
        {"jsonrpc":"2.0","id":2,"method":"ping"}

        """)
        session.hangUp()
        await session.transport().run(MCPServer(engine: FakeEngine(ready: false), name: example.command, version: "1.0"))

        let replies = try session.transcript()
        #expect(replies.count == 2)
        #expect(replies[0]["id"]?.numberValue == 1)
        #expect(replies[0]["result"]?["protocolVersion"]?.stringValue == "2025-06-18")
        #expect(replies[0]["result"]?["serverInfo"]?["name"]?.stringValue == "example")
        #expect(replies[1] == ["jsonrpc": "2.0", "id": 2, "result": [:]])
        // CI greps for exactly this, so the compact form is part of the deal.
        #expect(replies[1].stringified().contains(#""id":2"#))
    }

    @Test("skips blank lines, answers a bad one, and takes a last line with no newline after it")
    func untidyInput() async throws {
        let session = Session()
        session.send("\n   \n{not json\n\r\n" + #"{"jsonrpc":"2.0","id":"last","method":"ping"}"#)
        session.hangUp()
        await session.transport().run(MCPServer(engine: FakeEngine()))

        let replies = try session.transcript()
        #expect(replies.count == 2)
        #expect(replies[0]["error"]?["code"]?.numberValue == -32700)
        #expect(replies[1]["id"]?.stringValue == "last")
    }

    /// Why stdin is not read with `FileHandle.bytes.lines`: U+2028 is legal
    /// raw inside a JSON string and is not the end of a line here.
    @Test("a line separator inside a string does not end the line, either way")
    func lineSeparators() async throws {
        let engine = FakeEngine()
        await engine.answer("note", with: ["ok": true, "data": ["text": "first\u{2028}second\u{2029}third"]])
        let session = Session()
        session.send(request(1, "initialize", ["protocolVersion": "2025-06-18"]) + "\n"
            + request(2, "tools/call", ["name": "note", "arguments": ["text": "one\u{2028}two"]]) + "\n")
        session.hangUp()
        await session.transport().run(MCPServer(engine: engine))

        // In: one request, arguments intact.
        let calls = await engine.calls
        #expect(calls.count == 1)
        #expect(calls.first?.arguments["text"]?.stringValue == "one\u{2028}two")

        // Out: two lines exactly, and the separators survive the escape.
        let replies = try session.transcript()
        #expect(replies.count == 2)
        let text = try #require(replies[1]["result"]?["content"]?[0]?["text"]?.stringValue)
        #expect(try JSON.parse(text)["data"]?["text"]?.stringValue == "first\u{2028}second\u{2029}third")
    }

    @Test("notifications follow the reply to the request that caused them")
    func notificationsAfterReply() async throws {
        let engine = FakeEngine()
        let session = Session()
        session.send(request(1, "initialize", ["protocolVersion": "2025-06-18"]) + "\n"
            + request(2, "resources/subscribe", ["uri": "example://project"]) + "\n")

        // An interval this long is no interval: whatever is announced here
        // was announced because of a request.
        let transport = session.transport(idleInterval: .seconds(3600))
        let serving = Task { await transport.run(MCPServer(engine: engine)) }
        // Both requests answered and flushed: the engine has been asked
        // what changed once for each (nothing, so far).
        // Three: once after each reply, and once before the subscription
        // was made, so that nothing from before it is the subscriber's.
        while await engine.drains < 3 { try await Task.sleep(for: .milliseconds(5)) }
        await engine.changed("example://project")
        session.send(request(3, "ping") + "\n")
        session.hangUp()
        await serving.value

        let lines = try session.transcript()
        #expect(lines.count == 4)
        #expect(lines[2]["id"]?.numberValue == 3)
        #expect(lines[3]["method"]?.stringValue == "notifications/resources/updated")
    }

    /// What the old helper could not do: it looked for updates only after
    /// answering something, so a change a person made in the witness waited
    /// for the agent's next request to be announced.
    @Test("announces a change while the host is saying nothing")
    func notificationsWhileIdle() async throws {
        let engine = FakeEngine()
        let session = Session()
        session.send(request(1, "initialize", ["protocolVersion": "2025-06-18"]) + "\n"
            + request(2, "resources/subscribe", ["uri": "example://project"]) + "\n")

        let transport = session.transport(idleInterval: .milliseconds(10))
        let serving = Task { await transport.run(MCPServer(engine: engine)) }
        while await engine.drains < 2 { try await Task.sleep(for: .milliseconds(5)) }
        await engine.changed("example://project")
        // No further request. The tick finds it.
        while await engine.pendingUpdates > 0 { try await Task.sleep(for: .milliseconds(5)) }
        session.hangUp()
        await serving.value

        let lines = try session.transcript()
        #expect(lines.count == 3)
        #expect(lines[2] == ["jsonrpc": "2.0", "method": "notifications/resources/updated",
                             "params": ["uri": "example://project"]])
    }

    @Test("with nobody subscribed, a quiet host means a quiet server")
    func noTimerWithoutSubscribers() async throws {
        let engine = FakeEngine()
        let session = Session()
        session.send(request(1, "initialize", ["protocolVersion": "2025-06-18"]) + "\n")
        let transport = session.transport(idleInterval: .milliseconds(5))
        let serving = Task { await transport.run(MCPServer(engine: engine)) }
        while await engine.drains < 1 { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(100))
        // Asked once, after the one request, and not again since.
        #expect(await engine.drains == 1)
        session.hangUp()
        await serving.value
    }
}
