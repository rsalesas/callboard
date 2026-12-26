// The Bridge (SPEC §8.3–§8.4): the process a Host launches when the
// product's Engine lives in an App. It holds none of the product. Each line
// from the Host goes to the App and each line from the App to the Host,
// unchanged; the Relay reads only a request's id and method, so that when
// the App cannot be reached it can answer in the shape of what was asked.

import Foundation
import CallboardJSON
import CallboardTransport

public final class Relay: @unchecked Sendable {
    public struct Settings: Sendable {
        /// The Bridge's own version, sent in hello.
        public var version: String
        /// Set when this Bridge is the product's own command line.
        public var role: String?
        /// The product's name, for the sentences a person reads.
        public var appName: String
        /// The Code for "the App is not there".
        public var goneCode: String
        /// How long replies in flight are waited for once the Host closes its end.
        public var patience: TimeInterval
        /// The longest line the Host may send, its newline not counted:
        /// 16 MiB, as for a server that reads its Host itself. A longer
        /// one is answered here with a parse error, kept nowhere and not
        /// passed on. A quarter of what the socket to the App allows, so
        /// a line let through always fits there.
        public var maxLineBytes = 16 << 20

        public init(version: String, appName: String, role: String? = nil,
                    goneCode: String = "E_APP_GONE", patience: TimeInterval = 5) {
            self.version = version
            self.appName = appName
            self.role = role
            self.goneCode = goneCode
            self.patience = patience
        }
    }

    /// What one Bridge leaves for the build that takes its place (SPEC
    /// §5.5): the hello it would send the App now, which carries the
    /// Host's name and the Fingerprint the Host last listed, and what the
    /// Host sent while the Bridge was holding.
    public struct HandOver: Sendable, Equatable {
        public var hello: Handshake.Hello
        public var held: [String]

        public init(hello: Handshake.Hello, held: [String] = []) {
            self.hello = hello
            self.held = held
        }

        public var json: JSON {
            ["handOver": 1, "hello": hello.json["hello"] ?? .null, "held": .array(held.map(JSON.string))]
        }

        public init?(json: JSON) {
            guard json["handOver"]?.numberValue == 1, let hello = Handshake.Hello(json: json) else { return nil }
            self.init(hello: hello, held: json["held"]?.arrayValue?.compactMap(\.stringValue) ?? [])
        }
    }

    /// A request the App has not answered: its id as the Host wrote it, and
    /// the method, which decides the shape of a failure.
    struct Pending {
        let id: JSON
        let method: String
    }

    private let settings: Settings
    private let input: FileHandle
    private let output: FileHandle
    /// Reaches the App: finds the Channel, starts the App if it must, and
    /// connects. Nil when the App cannot be reached.
    private let connect: @Sendable () -> (any BridgeChannel)?

    private let lock = NSLock()
    private let writing = NSLock()
    private var channel: (any BridgeChannel)?
    private var inFlight: [String: Pending] = [:]
    private var listings: Set<String> = []
    private var refusal: Handshake.Refused?
    private var host = ""
    /// The Fingerprint the App was serving when the Host last listed.
    private var listed: String?
    /// The Fingerprint the App serves on the current Connection.
    private var serving: String?
    /// Set while holding: how many lines may be held.
    private var holding: Int?
    private var held: [String] = []
    /// One line is forwarded at a time, whoever forwards it.
    private let turn = NSLock()

    public init(settings: Settings, input: FileHandle = .standardInput, output: FileHandle = .standardOutput,
                resuming: HandOver? = nil, connect: @escaping @Sendable () -> (any BridgeChannel)?) {
        self.settings = settings
        self.input = input
        self.output = output
        self.connect = connect
        // The Host is not asked its name twice, and the App is told what
        // the Host last listed: if it now serves another list, the Host
        // is told so when the Connection is made, as after any reconnect.
        if let resuming {
            host = resuming.hello.host
            listed = resuming.hello.fingerprint
            held = resuming.held
        }
    }

    // MARK: - Hand-over

    /// Whether nothing would be lost by stopping now: the App owes no answer.
    public var isQuiet: Bool { lock.withLock { inFlight.isEmpty } }

    /// From now on, what the Host sends is kept and not forwarded, up to
    /// `limit` lines. Past it a request is refused as busy, in the shape of
    /// what was asked, and a notification is dropped.
    public func hold(limit: Int = 64) {
        lock.withLock { if holding == nil { holding = max(0, limit) } }
    }

    /// What the next Bridge needs. Nil unless this one is holding and
    /// quiet. Taking it changes nothing.
    public func handOver() -> HandOver? {
        lock.withLock {
            guard holding != nil, inFlight.isEmpty else { return nil }
            return HandOver(hello: Handshake.Hello(version: settings.version, host: host, fingerprint: listed,
                                                   role: settings.role), held: held)
        }
    }

    /// The hand-over is off: what was held is forwarded, and the Bridge
    /// carries on.
    public func release() {
        lock.withLock { holding = nil }
        forwardHeld()
    }

    private func forwardHeld() {
        let waiting = lock.withLock { () -> [String] in
            defer { held = [] }
            return holding == nil ? held : []
        }
        waiting.forEach(forward)
    }

    /// Relays until the Host closes its end. Returns the exit status.
    public func run() -> Int32 {
        signal(SIGPIPE, SIG_IGN)
        // What another Bridge held for this one goes first.
        forwardHeld()
        var lines = PipeLines(limit: settings.maxLineBytes)
        func take(_ line: PipeLines.Line) {
            switch line {
            case .text(let bytes):
                let line = String(decoding: bytes, as: UTF8.self)
                if !line.allSatisfy(\.isWhitespace) { forward(line) }
            case .tooLong:
                // Not kept, so not the App's to refuse: the Bridge says so,
                // as a server reading the Host itself does.
                write(#"{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"Parse error: a line is limited to \#(settings.maxLineBytes) bytes"}}"#)
            }
        }
        while true {
            let chunk = input.availableData
            if chunk.isEmpty { break }
            for line in lines.append([UInt8](chunk)[...]) { take(line) }
        }
        // A last line with no newline after it is still a line.
        if let last = lines.finish() { take(last) }
        let deadline = Date().addingTimeInterval(settings.patience)
        while Date() < deadline, lock.withLock({ !inFlight.isEmpty && channel != nil }) {
            Thread.sleep(forTimeInterval: 0.01)
        }
        let last = lock.withLock { () -> (any BridgeChannel)? in
            defer { channel = nil }
            return channel
        }
        last?.close()
        return 0
    }

    func forward(_ line: String) {
        turn.withLock { forwardInTurn(line) }
    }

    private func forwardInTurn(_ line: String) {
        let message = try? JSON.parse(line)
        let pending = Self.request(in: message)
        // Holding: kept for whoever serves this Host next.
        let (kept, full) = lock.withLock { () -> (Bool, Bool) in
            guard let limit = holding else { return (false, false) }
            guard held.count < limit else { return (false, true) }
            held.append(line)
            return (true, false)
        }
        if kept { return }
        if full {
            if let pending {
                write(Self.failed(pending, Handshake.Refused(
                    code: "E_BUSY", error: "\(settings.appName) is being replaced by a new build.",
                    hint: "Try again in a moment.")))
            }
            return
        }
        if let name = Self.hostName(in: message) { lock.withLock { host = name } }

        guard let channel = connected() else {
            if let pending {
                write(lost(pending, hint: "Open \(settings.appName), then try again."))
            } else if message == nil {
                // Nobody is there to say the line could not be read.
                write(#"{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"Parse error"}}"#)
            }
            return
        }
        if let pending {
            lock.withLock {
                inFlight[pending.id.stringified()] = pending
                if pending.method == "tools/list" { listings.insert(pending.id.stringified()) }
            }
        }
        if !channel.send(line) {
            drop(channel)
            // Unless the reader, seeing the Channel end, has answered already.
            if let pending, finish(pending.id) != nil {
                write(lost(pending, hint: "\(settings.appName) quit while the call was sent. Try again."))
            }
        }
    }

    /// A request has an id and a method. A notification is owed no answer,
    /// and neither is the Host's own reply to something the App asked.
    static func request(in message: JSON?) -> Pending? {
        guard let message, let id = message["id"], !id.isNull,
              let method = message["method"]?.stringValue else { return nil }
        return Pending(id: id, method: method)
    }

    /// The Host's name, when this is the line that carries it.
    static func hostName(in message: JSON?) -> String? {
        guard message?["method"]?.stringValue == "initialize" else { return nil }
        return message?["params"]?["clientInfo"]?["name"]?.stringValue
    }

    /// The Connection, made now if there is none, with a fresh Handshake.
    private func connected() -> (any BridgeChannel)? {
        if let channel = lock.withLock({ channel }) { return channel }
        guard let made = connect() else { return nil }
        let hello = lock.withLock {
            Handshake.Hello(version: settings.version, host: host, fingerprint: listed, role: settings.role)
        }
        guard made.send(hello.json.stringified()), let first = made.readLine(),
              let answer = Handshake.Answer(line: first) else {
            made.close()
            return nil
        }
        switch answer {
        case .refused(let refused):
            lock.withLock { refusal = refused }
            made.close()
            return nil
        case .welcome(let welcome):
            // A Host that listed under another Fingerprint holds a stale
            // list: it is told once. A Host that never listed is told nothing.
            let stale = lock.withLock { () -> Bool in
                channel = made
                refusal = nil
                serving = welcome.fingerprint
                guard let listed, listed != welcome.fingerprint else { return false }
                self.listed = welcome.fingerprint
                return true
            }
            if stale { write(#"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#) }
            Thread { [weak self] in self?.readReplies(from: made) }.start()
            return made
        }
    }

    private func readReplies(from channel: any BridgeChannel) {
        while let line = channel.readLine() {
            if let message = try? JSON.parse(line), message["method"] == nil, let id = message["id"],
               finish(id) != nil, message["result"] != nil {
                lock.withLock {
                    if listings.remove(id.stringified()) != nil { listed = serving }
                }
            }
            write(line)
        }
        drop(channel)
        // The App went away: every request it had not answered gets one.
        let unanswered = lock.withLock { () -> [Pending] in
            defer { inFlight = [:]; listings = [] }
            return Array(inFlight.values)
        }
        for pending in unanswered {
            write(lost(pending, hint: "\(settings.appName) quit during the call. Open it and try again."))
        }
    }

    private func drop(_ dropped: any BridgeChannel) {
        let current = lock.withLock { () -> Bool in
            guard channel === dropped else { return false }
            channel = nil
            return true
        }
        if current { dropped.close() }
    }

    /// Marks a request answered; nil if it already was.
    @discardableResult
    private func finish(_ id: JSON) -> Pending? { lock.withLock { inFlight.removeValue(forKey: id.stringified()) } }

    private func write(_ line: String) {
        writing.withLock { try? output.write(contentsOf: Data((line + "\n").utf8)) }
    }

    /// The answer to a request the App will not answer: the App's own
    /// refusal if it gave one, otherwise that it is not there.
    private func lost(_ pending: Pending, hint: String) -> String {
        let refused = lock.withLock { refusal }
            ?? Handshake.Refused(code: settings.goneCode, error: "\(settings.appName) is not running.", hint: hint)
        return Self.failed(pending, refused)
    }

    /// A failure of the Bridge itself, in the shape of what was asked: a
    /// tool call receives a refusal Envelope; any other request receives a
    /// protocol error carrying the Envelope as its data. A Bridge never
    /// answers a listing with a tool result.
    static func failed(_ pending: Pending, _ refused: Handshake.Refused) -> String {
        let envelope = refused.envelope
        var reply = JSONObject([("jsonrpc", "2.0"), ("id", pending.id)])
        if pending.method == "tools/call" {
            reply["result"] = ["content": [["type": "text", "text": .string(envelope.stringified(indent: 2))]],
                               "structuredContent": envelope, "isError": true]
        } else {
            let sentence = refused.hint.isEmpty ? refused.error : "\(refused.error) \(refused.hint)"
            reply["error"] = ["code": -32603, "message": .string("\(refused.code): \(sentence)"), "data": envelope]
        }
        return JSON.object(reply).stringified()
    }
}
