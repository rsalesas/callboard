import Foundation
import Synchronization
import Testing
import CallboardJSON
import CallboardTransport
@testable import CallboardBridge

/// One Connection to a scripted App.
final class ScriptedChannel: BridgeChannel, @unchecked Sendable {
    private let condition = NSCondition()
    private var lines: [String] = []
    private var closed = false
    private let app: ScriptedApp

    init(app: ScriptedApp) { self.app = app }

    func send(_ line: String) -> Bool {
        if condition.withLock({ closed }) { return false }
        app.received(line, on: self)
        return true
    }

    func say(_ line: String) {
        condition.withLock { lines.append(line); condition.broadcast() }
    }

    func readLine() -> String? {
        condition.withLock {
            while lines.isEmpty && !closed { condition.wait() }
            return lines.isEmpty ? nil : lines.removeFirst()
        }
    }

    func close() {
        condition.withLock { closed = true; condition.broadcast() }
    }
}

/// An App: welcomes or refuses, answers every request with its method, and
/// can be told to hang up, go silent, or disappear.
final class ScriptedApp: @unchecked Sendable {
    private let lock = NSLock()
    private var _hellos: [Handshake.Hello] = []
    private var _forwarded: [String] = []
    var fingerprint = "aaaa"
    var reachable = true
    var refuse: Handshake.Refused?
    /// Methods that get no answer; the Connection is closed instead.
    var hangUpOn: Set<String> = []
    private var current: ScriptedChannel?

    var hellos: [Handshake.Hello] { lock.withLock { _hellos } }
    var forwarded: [String] { lock.withLock { _forwarded } }

    func connect() -> (any BridgeChannel)? {
        guard lock.withLock({ reachable }) else { return nil }
        let channel = ScriptedChannel(app: self)
        lock.withLock { current = channel }
        return channel
    }

    func hangUp() { lock.withLock { current }?.close() }

    func received(_ line: String, on channel: ScriptedChannel) {
        guard let message = try? JSON.parse(line) else { return }
        if let hello = Handshake.Hello(json: message) {
            let answer: Handshake.Answer = lock.withLock {
                _hellos.append(hello)
                if let refuse { return .refused(refuse) }
                return Handshake.answer(hello, version: "2.0.0", connection: "c\(_hellos.count)", fingerprint: fingerprint)
            }
            channel.say(answer.json.stringified())
            return
        }
        lock.withLock { _forwarded.append(line) }
        guard let id = message["id"], let method = message["method"]?.stringValue else { return }
        if lock.withLock({ hangUpOn.contains(method) }) {
            channel.close()
            return
        }
        channel.say((["jsonrpc": "2.0", "id": id, "result": ["echo": .string(method)]] as JSON).stringified())
    }
}

/// A Relay between a pair of pipes and a scripted App.
final class Harness: @unchecked Sendable {
    let app = ScriptedApp()
    let toRelay = Pipe()
    private let fromRelay = Pipe()
    private let condition = NSCondition()
    private var lines: [JSON] = []
    private var ended = false
    private let finished = DispatchSemaphore(value: 0)

    private(set) var relay: Relay!

    init(role: String? = nil, fingerprint: String = "aaaa", resuming: Relay.HandOver? = nil,
         maxLineBytes: Int? = nil) {
        let app = app
        app.fingerprint = fingerprint
        var settings = Relay.Settings(version: "2.1.0", appName: "Example", role: role, patience: 1)
        if let maxLineBytes { settings.maxLineBytes = maxLineBytes }
        let relay = Relay(settings: settings,
                          input: toRelay.fileHandleForReading, output: fromRelay.fileHandleForWriting,
                          resuming: resuming, connect: { app.connect() })
        self.relay = relay
        let output = fromRelay
        Thread { [finished] in
            _ = relay.run()
            try? output.fileHandleForWriting.close()
            finished.signal()
        }.start()
        Thread { [self] in
            var buffer = Data()
            while true {
                let chunk = output.fileHandleForReading.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let newline = buffer.firstIndex(of: 0x0A) {
                    let text = String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self)
                    buffer.removeSubrange(buffer.startIndex...newline)
                    if let parsed = try? JSON.parse(text) { condition.withLock { lines.append(parsed); condition.broadcast() } }
                }
            }
            condition.withLock { ended = true; condition.broadcast() }
        }.start()
    }

    func send(_ message: JSON) {
        try? toRelay.fileHandleForWriting.write(contentsOf: Data((message.stringified() + "\n").utf8))
    }

    func request(_ id: Int, _ method: String, _ params: JSON = [:]) {
        send(["jsonrpc": "2.0", "id": .number(Double(id)), "method": .string(method), "params": params])
    }

    /// The next line the Host is sent, or nil after two seconds of nothing.
    func next() -> JSON? {
        let deadline = Date().addingTimeInterval(2)
        return condition.withLock {
            while lines.isEmpty && !ended { if !condition.wait(until: deadline) { break } }
            // Spelt out: a bare `nil` here would be read as JSON null.
            return lines.isEmpty ? JSON?.none : lines.removeFirst()
        }
    }

    /// Closes the Host's end and says whether the Relay then exited.
    func close() -> Bool {
        try? toRelay.fileHandleForWriting.close()
        return finished.wait(timeout: .now() + 5) == .success
    }
}

@Suite("the relay, handing over")
struct RelayHandOverTests {
    /// A Bridge whose Host has said its name and listed, now holding one
    /// request, and what it leaves for the next.
    private func left() throws -> Relay.HandOver {
        let harness = Harness()
        harness.request(1, "initialize", ["protocolVersion": "2025-06-18", "clientInfo": ["name": "TestHost"]])
        #expect(try #require(harness.next())["id"] == 1)
        harness.request(2, "tools/list")
        #expect(try #require(harness.next())["id"] == 2)
        // Not holding: nothing to take.
        #expect(harness.relay.handOver() == nil)

        harness.relay.hold()
        harness.request(3, "ping")
        var state = harness.relay.handOver()
        for _ in 0..<200 where state?.held.count != 1 {
            Thread.sleep(forTimeInterval: 0.01)
            state = harness.relay.handOver()
        }
        // Held, not forwarded: the App saw the first two lines only.
        #expect(harness.app.forwarded.count == 2)
        let taken = try #require(state)
        #expect(taken.hello == Handshake.Hello(version: "2.1.0", host: "TestHost", fingerprint: "aaaa"))
        #expect(taken.held.count == 1)
        let read = try #require(Relay.HandOver(json: try JSON.parse(taken.json.stringified())))
        #expect(read == taken)
        return read
    }

    @Test("the next bridge sends the app the same hello, and the held request is answered through it")
    func carriedAcross() throws {
        let next = Harness(resuming: try left())
        // No line from the Host, and the held request is answered.
        #expect(try #require(next.next())["id"] == 3)
        #expect(next.app.hellos == [Handshake.Hello(version: "2.1.0", host: "TestHost", fingerprint: "aaaa")])
        #expect(next.close())
    }

    @Test("an app that now serves another list makes the next bridge say so, once, before the held answer")
    func changedList() throws {
        let next = Harness(fingerprint: "bbbb", resuming: try left())
        #expect(try #require(next.next())["method"] == "notifications/tools/list_changed")
        #expect(try #require(next.next())["id"] == 3)
        next.request(4, "ping")
        #expect(try #require(next.next())["id"] == 4)
        #expect(next.close())
    }

    @Test("past its limit a holding bridge refuses in the shape of what was asked; let go, it forwards what it held")
    func limitAndRelease() throws {
        let harness = Harness()
        harness.relay.hold(limit: 1)
        harness.request(1, "ping")
        harness.request(2, "tools/call", ["name": "example_echo"])
        let refused = try #require(harness.next())
        #expect(refused["id"] == 2)
        #expect(refused["result"]?["isError"] == true)
        #expect(refused["result"]?["structuredContent"]?["code"] == "E_BUSY")
        #expect(harness.app.forwarded.isEmpty)

        harness.relay.release()
        #expect(try #require(harness.next())["id"] == 1)
        harness.request(3, "ping")
        #expect(try #require(harness.next())["id"] == 3)
        #expect(harness.close())
    }
}

@Suite("the relay")
struct RelayTests {
    @Test("lines pass unchanged both ways, after a hello that carries the host's name and the role")
    func relays() throws {
        let harness = Harness(role: "cli")
        harness.request(1, "initialize", ["protocolVersion": "2025-06-18", "clientInfo": ["name": "TestHost"]])
        #expect(try #require(harness.next())["result"]?["echo"] == "initialize")
        harness.send(["jsonrpc": "2.0", "method": "notifications/initialized"])
        harness.request(2, "tools/call", ["name": "example_echo", "zeta": 1, "alpha": 2])
        #expect(try #require(harness.next())["id"] == 2)

        #expect(harness.app.hellos == [Handshake.Hello(version: "2.1.0", host: "TestHost", fingerprint: nil, role: "cli")])
        let forwarded = harness.app.forwarded
        #expect(forwarded.count == 3)
        #expect(forwarded[2] == #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"example_echo","zeta":1,"alpha":2}}"#)
        #expect(harness.close())
    }

    @Test("with no app, a failure takes the shape of what was asked")
    func unreachable() throws {
        let harness = Harness()
        harness.app.reachable = false
        harness.request(1, "initialize")
        let initialize = try #require(harness.next())
        #expect(initialize["error"]?["code"] == -32603)
        #expect(initialize["error"]?["data"]?["code"] == "E_APP_GONE")
        #expect(initialize["result"] == nil)

        harness.send(["jsonrpc": "2.0", "method": "notifications/initialized"])
        harness.request(2, "tools/list")
        #expect(try #require(harness.next())["error"]?["code"] == -32603)

        harness.request(3, "tools/call", ["name": "example_echo"])
        let call = try #require(harness.next())
        #expect(call["id"] == 3)
        #expect(call["result"]?["isError"] == true)
        #expect(call["result"]?["structuredContent"]?["code"] == "E_APP_GONE")
        #expect(call["result"]?["structuredContent"]?["ok"] == false)
        #expect(call["error"] == nil)

        // A line nobody can read is said to be so, since no app is there to say it.
        try? harness.toRelay.fileHandleForWriting.write(contentsOf: Data("{not json\n".utf8))
        let unread = try #require(harness.next())
        #expect(unread["error"]?["code"] == -32700)
        #expect(unread["id"] == JSON.null)

        // The notification, and the host's own reply to something, got nothing.
        harness.send(["jsonrpc": "2.0", "id": 9, "result": [:]])
        #expect(harness.close())
        #expect(harness.next() == JSON?.none)
    }

    @Test("an app that refuses the helper is quoted, not paraphrased")
    func refused() throws {
        let harness = Harness()
        harness.app.refuse = Handshake.Refused(code: "E_PEER", error: "Not one of ours.", hint: "Use the helper in the app.")
        harness.request(1, "tools/call", ["name": "x"])
        let reply = try #require(harness.next())
        #expect(reply["result"]?["structuredContent"]
                == ["ok": false, "code": "E_PEER", "error": "Not one of ours.", "hint": "Use the helper in the app."])
        harness.request(2, "ping")
        #expect(try #require(harness.next())["error"]?["message"] == "E_PEER: Not one of ours. Use the helper in the app.")
        _ = harness.close()
    }

    @Test("a request in flight when the app goes is answered, and the next one reconnects")
    func reconnects() throws {
        let harness = Harness()
        harness.app.hangUpOn = ["tools/call"]
        harness.request(1, "ping")
        #expect(try #require(harness.next())["result"]?["echo"] == "ping")
        harness.request(2, "tools/call", ["name": "x"])
        let lost = try #require(harness.next())
        #expect(lost["id"] == 2)
        #expect(lost["result"]?["structuredContent"]?["code"] == "E_APP_GONE")

        harness.app.hangUpOn = []
        harness.request(3, "tools/call", ["name": "x"])
        #expect(try #require(harness.next())["result"]?["echo"] == "tools/call")
        #expect(harness.app.hellos.count == 2)
        _ = harness.close()
    }

    @Test("a host that listed is told once when the app comes back with another list; one that never listed is not")
    func staleList() throws {
        let harness = Harness()
        harness.request(1, "tools/list")
        #expect(try #require(harness.next())["id"] == 1)
        harness.app.fingerprint = "bbbb"
        harness.app.hangUp()
        Thread.sleep(forTimeInterval: 0.1)

        harness.request(2, "ping")
        #expect(try #require(harness.next())["method"] == "notifications/tools/list_changed")
        #expect(try #require(harness.next())["id"] == 2)
        #expect(harness.app.hellos.last?.fingerprint == "aaaa")

        // Told once: the same list again brings no second notice.
        harness.app.hangUp()
        Thread.sleep(forTimeInterval: 0.1)
        harness.request(3, "ping")
        #expect(try #require(harness.next())["id"] == 3)
        _ = harness.close()

        let fresh = Harness()
        fresh.request(1, "ping")
        #expect(try #require(fresh.next())["id"] == 1)
        fresh.app.fingerprint = "bbbb"
        fresh.app.hangUp()
        Thread.sleep(forTimeInterval: 0.1)
        fresh.request(2, "ping")
        #expect(try #require(fresh.next())["id"] == 2)
        _ = fresh.close()
    }
}

@Suite("the relay and a line too long")
struct RelayLineLimitTests {
    @Test("a line at the limit goes to the app; one over it is refused by the bridge and never reaches the app; the next goes through")
    func lineLimit() throws {
        let limit = 4096
        let harness = Harness(maxLineBytes: limit)
        func ping(_ id: Int, bytes: Int) -> JSON {
            func made(_ pad: Int) -> JSON {
                ["jsonrpc": "2.0", "id": .number(Double(id)), "method": "ping",
                 "params": ["pad": .string(String(repeating: "x", count: pad))]]
            }
            return made(bytes - made(0).stringified().utf8.count)
        }
        #expect(ping(1, bytes: limit).stringified().utf8.count == limit)
        harness.send(ping(1, bytes: limit))
        #expect(try #require(harness.next())["id"] == 1)
        harness.send(ping(2, bytes: limit + 1))
        let refused = try #require(harness.next())
        #expect(refused["id"] == JSON.null)
        #expect(refused["error"]?["code"]?.numberValue == -32700)
        #expect(refused["error"]?["message"]?.stringValue == "Parse error: a line is limited to 4096 bytes")
        harness.request(3, "ping")
        #expect(try #require(harness.next())["id"] == 3)
        // The App was sent the two it could be sent, and nothing of the other.
        let forwarded = harness.app.forwarded
        #expect(forwarded.count == 2)
        #expect(forwarded.allSatisfy { $0.utf8.count <= limit })
        #expect(harness.close())
    }

    @Test("the limit for a host's line is the same behind a bridge as before a server, and under the socket's")
    func limits() {
        #expect(Relay.Settings(version: "1", appName: "Example").maxLineBytes == 16 << 20)
        #expect(Relay.Settings(version: "1", appName: "Example").maxLineBytes * 4 == SocketServer.defaultMaxLineBytes)
    }
}

@Suite("the handshake")
struct HandshakeTests {
    @Test("hello and its answers survive the trip as lines")
    func roundTrip() throws {
        let hello = Handshake.Hello(version: "1.2.3", host: "Host", fingerprint: "f00d", role: "cli")
        #expect(Handshake.Hello(json: try JSON.parse(hello.json.stringified())) == hello)
        let welcome = Handshake.Answer.welcome(.init(version: "1.4.0", connection: "c1", fingerprint: "f00d"))
        #expect(Handshake.Answer(line: welcome.json.stringified()) == welcome)
        let refused = Handshake.Answer.refused(.init(code: "E_X", error: "No.", hint: "Try."))
        #expect(Handshake.Answer(line: refused.json.stringified()) == refused)
        #expect(Handshake.Answer(line: #"{"jsonrpc":"2.0","id":1,"result":{}}"#) == nil)
    }

    @Test("a difference in major version is refused; a minor one is not")
    func versions() {
        let hello = Handshake.Hello(version: "1.9.0", host: "")
        guard case .welcome = Handshake.answer(hello, version: "1.2.0", connection: "c1", fingerprint: "f") else {
            Issue.record("a minor difference was refused")
            return
        }
        guard case .refused(let refused) = Handshake.answer(hello, version: "2.0.0", connection: "c1", fingerprint: "f") else {
            Issue.record("a major difference was welcomed")
            return
        }
        #expect(refused.code == Handshake.versionMismatch)
    }
}

@Suite("who may connect, over a real socket")
struct PeerTests {
    /// Listens at a fresh path, connects a SocketChannel to it, and hands
    /// back both ends.
    private func pair() throws -> (accepted: Int32, channel: SocketChannel, cleanup: () -> Void) {
        let path = "/tmp/cb-\(UUID().uuidString.prefix(8)).sock"
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        let bound = UnixSocket.withAddress(path) { bind(listener, $0, $1) == 0 } ?? false
        try #require(bound && listen(listener, 1) == 0)
        let channel = try #require(SocketChannel(path: path))
        let accepted = accept(listener, nil, nil)
        try #require(accepted >= 0)
        return (accepted, channel, { close(accepted); close(listener); unlink(path) })
    }

    @Test("a line goes each way, and closing ends the read")
    func channel() throws {
        let (accepted, channel, cleanup) = try pair()
        defer { cleanup() }
        #expect(channel.send("héllo"))
        var bytes = [UInt8](repeating: 0, count: 64)
        let got = read(accepted, &bytes, 64)
        #expect(String(decoding: bytes[..<got], as: UTF8.self) == "héllo\n")
        let reply = Array("one\ntwo\n".utf8)
        #expect(write(accepted, reply, reply.count) == reply.count)
        #expect(channel.readLine() == "one")
        #expect(channel.readLine() == "two")
        channel.close()
        #expect(channel.readLine() == nil)
        #expect(SocketChannel(path: "/tmp/cb-nothing-here.sock") == nil)
    }

    @Test("a server that asks the policy turns a refused peer away before reading it, and lets an allowed one in")
    func admission() throws {
        func serve(_ policy: PeerPolicy) throws -> (first: String?, opened: Bool) {
            let path = "/tmp/cb-\(UUID().uuidString.prefix(8)).sock"
            let opened = Mutex(false)
            let server = SocketServer(handlers: .init(opened: { _ in opened.withLock { $0 = true } },
                                                      line: { _, _ in }),
                                      admit: policy.admission)
            try server.start(at: path)
            defer { server.stop() }
            let channel = try #require(SocketChannel(path: path))
            defer { channel.close() }
            // An allowed peer is sent nothing, so give the read something to end on.
            _ = channel.send(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { channel.close() }
            let first = channel.readLine()
            return (first, opened.withLock { $0 })
        }
        let refused = try serve(PeerPolicy(requirement: #"identifier "example.not-this-process" and anchor apple"#))
        let line = try JSON.parse(try #require(refused.first))
        #expect(line["refused"]?["code"]?.stringValue == Handshake.peerRefused)
        #expect(!refused.opened)

        let allowed = try serve(.sameUser)
        #expect(allowed.first == nil)
        #expect(allowed.opened)
    }

    @Test("the same user is the floor; a signing requirement the peer does not meet refuses it")
    func policy() throws {
        let (accepted, channel, cleanup) = try pair()
        defer { cleanup(); channel.close() }
        #expect(PeerPolicy.sameUser.verdict(forSocket: accepted) == .allowed)

        let strict = PeerPolicy(requirement: #"identifier "example.not-this-process" and anchor apple"#)
        guard case .refused = strict.verdict(forSocket: accepted) else {
            Issue.record("a peer that does not meet the requirement was allowed")
            return
        }
        #expect(Handshake.refusal(for: strict.verdict(forSocket: accepted))?.code == Handshake.peerRefused)
        #expect(Handshake.refusal(for: .allowed) == nil)

        guard case .refused(let reason) = PeerPolicy(requirement: "this is not a requirement").verdict(forSocket: accepted) else {
            Issue.record("a requirement that does not parse allowed a peer")
            return
        }
        #expect(reason.contains("does not parse"))

        // The same refused peer is accepted once its running code is listed.
        if let own = PeerPolicy.ownDirectoryHash() {
            let listed = PeerPolicy(requirement: strict.requirement, earlierHelpers: [own])
            #expect(listed.verdict(forSocket: accepted) == .allowedEarlierHelper)
        }
    }
}
