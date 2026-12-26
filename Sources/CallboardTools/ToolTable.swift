// A product's tools in one table: what a host is told, and what happens
// when one is called. The table checks the arguments, runs the tool under a
// deadline, and answers with an Envelope (SPEC §7.1) — `ok` first, then the
// tool's own fields, or a code, a sentence and a hint.

import Foundation
import Synchronization
import CallboardJSON

private final class Lingering: Sendable {
    let count = Mutex(0)
}

public struct ToolTable: Sendable {
    public typealias Handler = @Sendable (Arguments) async throws -> JSON

    private struct Entry: Sendable {
        let tool: Tool
        let handler: Handler
    }

    private var entries: [Entry] = []
    public var roots = Roots()
    /// How long a tool may run before its call is refused with `E_TIMEOUT`.
    public var deadline: Duration = .seconds(200)
    /// A reply longer than this is written to `exports` and cut short.
    public var replyLimit = 60_000
    /// Where a reply past the limit is written whole. None: nothing is cut.
    public var exports: String?
    /// Shared by every tool name, with its underscore: `product_`. Empty for
    /// a product whose names were published before it adopted the kit.
    public let prefix: String
    /// Tools past their deadline that have not yet returned. Shared by every
    /// copy of the table, since they are one product's tools.
    private let lingering = Lingering()

    public init(prefix: String) { self.prefix = prefix }

    /// Whether no tool is still running past its deadline.
    public var isSettled: Bool { lingering.count.withLock { $0 == 0 } }

    /// Adds a tool. The handler returns the fields of a success, or throws a
    /// `Refusal`; anything else it throws is reported as `E_INTERNAL`.
    public mutating func add(_ tool: Tool, _ handler: @escaping Handler) {
        precondition(tool.name.hasPrefix(prefix), "\(tool.name) does not start with \(prefix)")
        precondition(!entries.contains { $0.tool.name == tool.name }, "\(tool.name) is registered twice")
        entries.append(Entry(tool: tool, handler: handler))
    }

    public var tools: [Tool] { entries.map(\.tool) }

    public func has(_ name: String) -> Bool { entries.contains { $0.tool.name == name } }

    /// The entries of `tools/list`, in the order the tools were added.
    public var listing: JSON { .array(entries.map(\.tool.json)) }

    /// A short digest of the listing: it changes when what a host was told
    /// about the tools changes, and not otherwise.
    public var fingerprint: String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in listing.stringified().utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        let digits = String(hash, radix: 16)
        return String(repeating: "0", count: 16 - digits.count) + digits
    }

    /// Runs one tool and returns its Envelope, or nil when no tool has this
    /// name — which is the caller's protocol error to report, not a refusal.
    public func call(_ name: String, arguments: JSON) async -> JSON? {
        guard let entry = entries.first(where: { $0.tool.name == name }) else { return nil }
        let object: JSONObject
        switch arguments {
        case .null: object = JSONObject()
        case .object(let given): object = given
        default: return Refusal(Code.invalidArguments, "arguments: expected an object").envelope
        }
        do {
            try entry.tool.input.validate(.object(object))
        } catch {
            return error.envelope
        }
        // In turn (SPEC §5.4): nothing starts beside a tool that was told to
        // stop and has not, since it may still be changing what this would read.
        guard lingering.count.withLock({ $0 == 0 }) else {
            return Refusal(Code.busy, "an earlier call is still stopping",
                           hint: "Try again in a moment.").envelope
        }
        let args = Arguments(object, schema: entry.tool.input, roots: roots)
        let handler = entry.handler
        let lingering = lingering
        let outcome = await Self.race(deadline, late: { started in
            lingering.count.withLock { $0 += started ? 1 : -1 }
        }) { () async -> JSON in
            do {
                return Self.success(try await handler(args))
            } catch let refusal as Refusal {
                return refusal.envelope
            } catch is CancellationError {
                return Refusal(Code.timeout, "\(name) was stopped").envelope
            } catch {
                return Refusal(Code.internal, "\(name) failed unexpectedly (\(error))").envelope
            }
        }
        guard let envelope = outcome else {
            return Refusal(Code.timeout, "\(name) did not finish within \(deadline.components.seconds) s").envelope
        }
        return limited(envelope)
    }

    /// `ok` first, then what the tool returned. A tool cannot say `ok` itself.
    private static func success(_ fields: JSON) -> JSON {
        var pairs: [(String, JSON)] = [("ok", true)]
        if let object = fields.objectValue {
            pairs += object.pairs.filter { $0.key != "ok" }.map { ($0.key, $0.value) }
        } else if !fields.isNull {
            pairs.append(("data", fields))
        }
        return .object(JSONObject(pairs))
    }

    private func limited(_ envelope: JSON) -> JSON {
        guard let exports, envelope["ok"]?.boolValue == true else { return envelope }
        let printed = envelope.stringified(indent: 2)
        guard printed.count > replyLimit else { return envelope }
        let name = "\(prefix)reply-\(Int(Date().timeIntervalSince1970 * 1000))-\(UInt32.random(in: 0 ... .max)).json"
        let path = (exports as NSString).appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(atPath: exports, withIntermediateDirectories: true)
            try printed.write(toFile: path, atomically: true, encoding: .utf8)
        } catch {
            return envelope
        }
        return ["ok": true,
                "warnings": [["code": .string(Code.outputTruncated), "path": .string(path),
                              "characters": .number(Double(printed.count))]],
                "truncated": .string(String(printed.prefix(replyLimit)))]
    }

    /// The work's value, or nil if the deadline came first. The work is
    /// cancelled then, and also when the caller is; work that ignores
    /// cancellation is left to finish on its own and its value is dropped.
    /// `late(true)` is called when the caller stops waiting for work that has
    /// not returned, and `late(false)` when that work does return.
    private static func race(_ deadline: Duration, late: @escaping @Sendable (Bool) -> Void = { _ in },
                             _ work: @escaping @Sendable () async -> JSON) async -> JSON? {
        // The work may finish before anyone is waiting for it, so the slot
        // holds either the waiter or the value, whichever came first.
        enum Slot {
            case empty
            case waiting(CheckedContinuation<JSON?, Never>)
            case finished(JSON?)
        }
        let slot = Mutex(Slot.empty)
        // 0 running, 1 given up on while running, 2 returned.
        let phase = Mutex(0)
        let finish: @Sendable (JSON?) -> Void = { value in
            slot.withLock { state in
                switch state {
                case .empty: state = .finished(value)
                case .waiting(let continuation):
                    state = .finished(value)
                    continuation.resume(returning: value)
                case .finished: break
                }
            }
        }
        let job = Task {
            let value = await work()
            let wasLate = phase.withLock { state in
                defer { state = 2 }
                return state == 1
            }
            if wasLate { late(false) }
            finish(value)
        }
        let timer = Task {
            try? await Task.sleep(for: deadline)
            if !Task.isCancelled {
                job.cancel()
                let stillRunning = phase.withLock { state in
                    guard state == 0 else { return false }
                    state = 1
                    return true
                }
                if stillRunning { late(true) }
                finish(nil)
            }
        }
        defer { timer.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                slot.withLock { state in
                    if case .finished(let value) = state {
                        continuation.resume(returning: value)
                    } else {
                        state = .waiting(continuation)
                    }
                }
            }
        } onCancel: {
            job.cancel()
        }
    }
}
