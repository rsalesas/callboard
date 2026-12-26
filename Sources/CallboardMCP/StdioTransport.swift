// The pipe a host holds (§10.1, D9): a line in, a line out.
//
// Requests are answered in the order they arrive, with one exception
// (§5.4): while a call is running — a tool, a resource being read, a prompt
// being written — the pipe is still read, so that `ping` is answered and a
// cancellation is heard. Everything else that arrives meanwhile waits its
// turn behind the call, which is what keeps replies in order and keeps the
// engine from being asked two things at once. Everything that is written is
// written by the one loop below, so two lines can never interleave, and
// stdout carries protocol lines and nothing else.
//
// ## How a call runs beside the loop
//
// A call is handed to a single worker task, which runs one at a time and
// sends its reply back as an event in the loop's own queue. The loop is
// therefore free to take the next line. If that line is a `ping`, it is
// answered at once: the server answers it without the engine. If it is a
// cancellation naming a call that is running or waiting, the call's task
// is cancelled and its reply is dropped, as the protocol asks. Anything
// else joins the worker's queue.
//
// ## How stdin is read, and why not `FileHandle.bytes.lines`
//
// The obvious async reader is wrong for this protocol. `AsyncLineSequence`
// ends a line at every Unicode line break — U+2028, U+2029, U+0085, VT and
// FF as well as LF and CR — and JSON allows U+2028 and U+2029 *raw* inside
// a string (`JSON.stringify` does not escape them). A host forwarding text
// pasted from a web page would have one request arrive as two halves,
// neither of which parses. Newline-delimited JSON means the byte 0x0A and
// only that.
//
// So a dedicated thread does blocking `read(2)` and splits on 0x0A itself,
// feeding an `AsyncStream` the loop consumes. A thread rather than a task
// because a blocking read must not sit on one of the cooperative pool's few
// threads for the life of the process; a plain `read` rather than a
// readability handler because its end conditions are the ones we want and
// no others: `0` is the host closing the pipe, `EINTR` is retried, anything
// else is treated as the pipe being gone. The end of input is an event *after*
// the lines already read, and the loop ends only when their replies are out, so `printf … | <command>` —
// which is how CI drives it — gets every reply before the process exits,
// and a final line with no newline after it is still a line.
//
// ## Updates while the host is quiet
//
// The old helper flushed `notifications/resources/updated` only after a
// reply, so a change made by somebody else — a person in the witness — was
// announced at the host's next request, however long that was. Here the
// same loop also takes a tick, and only while a subscription exists: no
// subscriber, no timer. A tick is an event in the *same* queue as the
// lines, so it is handled between requests and never during one, and the
// single-writer property above holds without a lock around stdout.

import Foundation
import os
import CallboardJSON

public struct StdioTransport: Sendable {
    private let input: Int32
    private let output: Int32
    private let idleInterval: Duration
    private let maxLineBytes: Int

    /// The longest line a host may send, its newline not counted: 16 MiB,
    /// the crate's limit. A longer one is answered with a parse error and
    /// kept nowhere (see `PipeLines`); the session goes on. The socket
    /// between a relay and its application allows a line four times this
    /// (`SocketServer.defaultMaxLineBytes`), so whatever is accepted here
    /// fits there with the relay's wrapping around it.
    public static let defaultMaxLineBytes = 16 << 20

    /// The descriptors are parameters so a test can hand it two pipes.
    public init(input: Int32 = STDIN_FILENO, output: Int32 = STDOUT_FILENO,
                idleInterval: Duration = .milliseconds(500),
                maxLineBytes: Int = StdioTransport.defaultMaxLineBytes) {
        self.input = input
        self.output = output
        self.idleInterval = idleInterval
        self.maxLineBytes = maxLineBytes
    }

    private enum Event: Sendable {
        case line([UInt8])
        /// A line past the limit, which was not kept.
        case tooLong
        /// A message another server held for this one (SPEC §8.5): taken
        /// as a line would be, ahead of every line.
        case held(JSON)
        case tick
        /// The worker finished one message; its reply, if one is owed.
        case answered(JSON?)
        /// The host closed its end. What is queued is still answered.
        case inputClosed
        /// The worker has nothing left, and nothing more is coming.
        case drained
    }

    /// The call the worker is running, and the requests a host has
    /// cancelled that have not yet been answered or dropped.
    private struct Calls: Sendable {
        var running: (key: String, task: Task<JSON?, Never>)?
        var cancelled = Set<String>()
    }

    /// The methods that are run beside the loop, because they may take as
    /// long as the product likes. The same three the crate runs so.
    private static let calls: Set<String> = ["tools/call", "resources/read", "prompts/get"]

    /// Serves until the input closes or the output cannot be written —
    /// either way the host has gone, and its server goes with it (§4.3).
    public func run(_ server: MCPServer) async {
        // A host that dies mid-reply must cost us an EPIPE we can see, not
        // a signal whose default is to kill the process without a word.
        signal(SIGPIPE, SIG_IGN)

        let (events, continuation) = AsyncStream<Event>.makeStream()

        // The worker: one message at a time, in the order given.
        let (work, queue) = AsyncStream<JSON>.makeStream()
        let calls = OSAllocatedUnfairLock(initialState: Calls())
        let worker = Task {
            for await message in work {
                guard let key = message["id"].flatMap({ $0.isNull ? nil : $0.stringified() }) else {
                    continuation.yield(.answered(await server.handle(message: message)))
                    continue
                }
                // Cancelled while it waited: it is never started.
                if calls.withLock({ $0.cancelled.remove(key) != nil }) {
                    continuation.yield(.answered(nil))
                    continue
                }
                let task = Task { await server.handle(message: message) }
                calls.withLock { state in
                    state.running = (key, task)
                    if state.cancelled.contains(key) { task.cancel() }
                }
                let reply = await task.value
                // Cancelled while it ran: no reply is owed, and none is sent.
                let dropped = calls.withLock { state in
                    state.running = nil
                    return state.cancelled.remove(key) != nil
                }
                continuation.yield(.answered(dropped ? nil : reply))
            }
            continuation.yield(.drained)
        }
        defer {
            queue.finish()
            worker.cancel()
        }
        /// Messages handed to the worker and not yet answered.
        var waiting = 0

        // A server that took a connection over has things to say before
        // it is asked anything; one that did not says nothing here. Later,
        // a server that stops holding says so by a tick, and what it held
        // is asked for below.
        await server.whenOwed(takesHeld: true) { continuation.yield(.tick) }
        let held = await server.takeOver()
        for line in await server.owedNow() {
            if !write(line) { return }
        }
        // What was held goes the way a line goes, so that a held call runs
        // beside the loop like any other, and a ping or a cancellation
        // that arrives while it does is served. Reading starts behind it.
        for message in held { continuation.yield(.held(message)) }
        startReader(continuation)

        /// Takes one message in its turn. False once the host has gone.
        func take(_ message: JSON) async -> Bool {
            let method = message["method"]?.stringValue
            if waiting == 0, !Self.calls.contains(method ?? "") {
                // Nothing is running: answered here, as it always was.
                if let reply = await server.handle(message: message), !write(reply) { return false }
            } else if waiting > 0, method == "ping" {
                // Out of turn (P6): a host asking whether anybody is
                // there is told so while a call runs.
                if let reply = await server.handle(message: message), !write(reply) { return false }
            } else {
                if method == "notifications/cancelled", let cancelled = message["params"]?["requestId"] {
                    let key = cancelled.stringified()
                    calls.withLock { state in
                        state.cancelled.insert(key)
                        if state.running?.key == key { state.running?.task.cancel() }
                    }
                }
                waiting += 1
                queue.yield(message)
            }
            return true
        }

        // At most one tick waits in the queue at a time, however long the
        // request in front of it takes: an export does not come back to a
        // few hundred of them.
        let tickQueued = OSAllocatedUnfairLock(initialState: false)
        var ticker: Task<Void, Never>?
        defer { ticker?.cancel() }

        loop: for await event in events {
            switch event {
            case .line(let bytes):
                let line = String(decoding: bytes, as: UTF8.self)
                if line.allSatisfy(\.isWhitespace) { continue }
                guard let message = try? JSON.parse(line) else {
                    // Not JSON: nothing to wait its turn, and nothing the
                    // engine is asked. The server says what it is.
                    if let reply = await server.handle(line: line), !write(reply) { break loop }
                    break
                }
                if !(await take(message)) { break loop }
            case .tooLong:
                // Nothing of it was kept, so there is no id to answer to:
                // the crate's answer, in the crate's words.
                let refusal: JSON = ["jsonrpc": "2.0", "id": nil, "error": [
                    "code": -32700,
                    "message": .string("Parse error: a line is limited to \(maxLineBytes) bytes")]]
                if !write(refusal) { break loop }
            case .held(let message):
                if !(await take(message)) { break loop }
            case .answered(let reply):
                waiting -= 1
                if let reply, !write(reply) { break loop }
            case .tick:
                tickQueued.withLock { $0 = false }
            case .inputClosed:
                // Lines already read are still answered; then the worker
                // says it is done, and so are we.
                queue.finish()
            case .drained:
                break loop
            }
            // The engine is asked one thing at a time, so what changed is
            // not asked for while a call is with it.
            guard waiting == 0 else { continue }
            // A cancellation that named nothing still waiting names nothing.
            calls.withLock { $0.cancelled.removeAll() }

            // A hand-over called off: what the server held goes the way a
            // line goes, as what another server held does when this one
            // starts. Asked for only now, with nothing on its way to the
            // server, so that all of it has been held and comes back in
            // the order it arrived; the server holds until it is asked.
            for message in await server.takeReleased() {
                if !(await take(message)) { break loop }
            }
            guard waiting == 0 else { continue }

            // Whatever changed during that round trip — or, on a tick,
            // since the last one.
            for notification in await server.flushNotifications() {
                if !write(notification) { break loop }
            }

            let wanted = await server.hasSubscriptions
            if wanted, ticker == nil {
                let interval = idleInterval
                ticker = Task {
                    while (try? await Task.sleep(for: interval)) != nil {
                        let alreadyQueued = tickQueued.withLock { queued in
                            defer { queued = true }
                            return queued
                        }
                        if !alreadyQueued { continuation.yield(.tick) }
                    }
                }
            } else if !wanted, let running = ticker {
                running.cancel()
                ticker = nil
            }
        }
        diagnostic("the host has gone; stopping")
    }

    // MARK: - Reading

    private func startReader(_ continuation: AsyncStream<Event>.Continuation) {
        let (fd, limit) = (input, maxLineBytes)
        let thread = Thread {
            func event(_ line: PipeLines.Line) -> Event {
                switch line {
                case .text(let bytes): .line(bytes)
                case .tooLong: .tooLong
                }
            }
            var lines = PipeLines(limit: limit)
            var chunk = [UInt8](repeating: 0, count: 65536)
            while true {
                let count = read(fd, &chunk, chunk.count)
                if count < 0, errno == EINTR { continue }
                if count <= 0 { break }
                for line in lines.append(chunk[0..<count]) { continuation.yield(event(line)) }
            }
            if let last = lines.finish() { continuation.yield(event(last)) }
            // Not the end of the events: replies to what was read are
            // still to come from the worker.
            continuation.yield(.inputClosed)
        }
        thread.name = "callboard.stdin"
        thread.start()
    }

    // MARK: - Writing

    /// One message, one line. `stringified()` is `JSON.stringify`'s compact
    /// form, which escapes every control character, so there is no raw
    /// newline in it. It leaves U+2028 and U+2029 raw, as JavaScript does —
    /// legal JSON, but some hosts read their end of the pipe with a line
    /// reader that breaks on them, for the reason given at the top of this
    /// file. They can only occur inside a string, where the escape means
    /// the same thing, so they are escaped on the way out.
    private func write(_ message: JSON) -> Bool {
        let line = message.stringified()
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029") + "\n"
        var bytes = Array(line.utf8)[...]
        while !bytes.isEmpty {
            let written = bytes.withUnsafeBytes { Darwin.write(output, $0.baseAddress, $0.count) }
            if written < 0, errno == EINTR { continue }
            if written <= 0 { return false }
            bytes = bytes.dropFirst(written)
        }
        return true
    }
}

/// Bytes off a pipe, cut into lines at the byte 0x0A and nowhere else.
///
/// A pipe promises bytes, not messages: a partial line is held until its
/// newline arrives. A line that arrives in a hundred reads is searched for
/// its newline once, not a hundred times: only the bytes a read brought are
/// looked at, since those before them are known to hold none. Looking
/// through everything held on every read made a 4 MiB line cost as much as
/// a hundred megabytes of them.
///
/// A line is held only up to `limit` bytes, its newline not counted. One
/// that runs past it is given up at that moment: what was held of it is
/// let go, and the rest is looked at for its newline and kept nowhere, so
/// a host that never sends one costs a read's worth of memory and no more.
/// When the newline comes the line is reported as too long, in its place
/// among the others, and the line after it is read as any other.
struct PipeLines {
    enum Line: Equatable, Sendable {
        case text([UInt8])
        /// A line longer than the limit. Its bytes were not kept.
        case tooLong
    }

    let limit: Int
    private var pending: [UInt8] = []
    /// Inside a line already known to be too long.
    private var skipping = false
    /// How many bytes have been looked at for a newline, in all. For the
    /// test that holds this to one look per byte.
    private(set) var examined = 0
    /// The most bytes of unfinished line ever held at once. For the test
    /// that holds this to the limit however long the line.
    private(set) var mostHeld = 0

    init(limit: Int = StdioTransport.defaultMaxLineBytes) { self.limit = max(0, limit) }

    /// Takes what a read produced and gives back the lines it completed,
    /// in order, without their newlines. Empty lines are given too; whoever
    /// reads them decides they are nothing.
    mutating func append(_ chunk: ArraySlice<UInt8>) -> [Line] {
        var lines: [Line] = []
        var rest = chunk
        examined += chunk.count
        while let newline = rest.firstIndex(of: 0x0A) {
            keep(rest[..<newline])
            lines.append(skipping ? .tooLong : .text(pending))
            pending = []
            skipping = false
            rest = rest[(newline + 1)...]
        }
        keep(rest)
        return lines
    }

    /// The input ended: a last line with no newline after it is still a
    /// line, and one too long is still too long.
    mutating func finish() -> Line? {
        defer { pending = []; skipping = false }
        if skipping { return .tooLong }
        return pending.isEmpty ? nil : .text(pending)
    }

    private mutating func keep(_ part: ArraySlice<UInt8>) {
        guard !skipping else { return }
        if pending.count + part.count > limit {
            skipping = true
            pending = []
        } else {
            pending.append(contentsOf: part)
            mostHeld = max(mostHeld, pending.count)
        }
    }
}
