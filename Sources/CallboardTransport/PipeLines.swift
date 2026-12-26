// Lines from a host, off the pipe it holds (§5.3): for the server that
// reads them itself and for the helper that passes them on to an
// application. The socket between those two has its own reader,
// `LineBuffer`, with its own answer to a line too long.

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
package struct PipeLines {
    package enum Line: Equatable, Sendable {
        case text([UInt8])
        /// A line longer than the limit. Its bytes were not kept.
        case tooLong
    }

    /// 16 MiB: the crate's limit for a line from a host.
    package static let defaultLimit = 16 << 20

    package let limit: Int
    private var pending: [UInt8] = []
    /// Inside a line already known to be too long.
    private var skipping = false
    /// How many bytes have been looked at for a newline, in all. For the
    /// test that holds this to one look per byte.
    package private(set) var examined = 0
    /// The most bytes of unfinished line ever held at once. For the test
    /// that holds this to the limit however long the line.
    package private(set) var mostHeld = 0

    package init(limit: Int = PipeLines.defaultLimit) { self.limit = max(0, limit) }

    /// Takes what a read produced and gives back the lines it completed,
    /// in order, without their newlines. Empty lines are given too; whoever
    /// reads them decides they are nothing.
    package mutating func append(_ chunk: ArraySlice<UInt8>) -> [Line] {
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
    package mutating func finish() -> Line? {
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
