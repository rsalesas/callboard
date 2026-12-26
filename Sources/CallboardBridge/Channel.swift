// The Bridge's end of the Channel: a connected Unix-domain socket carrying
// one line per message. Blocking, with a thread to read — a Bridge has one
// Connection and nothing else to do.

import Foundation
import CallboardTransport

/// What a Relay needs of a connection to the App. A product uses
/// `SocketChannel`; a test uses a scripted one.
public protocol BridgeChannel: AnyObject, Sendable {
    /// False when the line could not be sent: the App has gone.
    func send(_ line: String) -> Bool
    /// The next line, without its newline; nil when the Channel has ended.
    func readLine() -> String?
    func close()
}

public final class SocketChannel: BridgeChannel, @unchecked Sendable {
    private let fd: Int32
    private let writing = NSLock()
    private let closing = NSLock()
    private var closed = false
    private var buffer = [UInt8]()
    private let lineLimit: Int

    /// Connects to the socket at `path`; nil when nothing is listening.
    public init?(path: String, lineLimit: Int = 64 * 1024 * 1024) {
        let made = socket(AF_UNIX, SOCK_STREAM, 0)
        guard made >= 0 else { return nil }
        UnixSocket.closeOnExec(made)
        var on: Int32 = 1
        setsockopt(made, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let connected = UnixSocket.withAddress(path) { address, length in connect(made, address, length) == 0 } ?? false
        guard connected else {
            Darwin.close(made)
            return nil
        }
        fd = made
        self.lineLimit = lineLimit
    }

    public func send(_ line: String) -> Bool {
        writing.withLock {
            var bytes = Array(line.utf8)
            bytes.append(0x0A)
            var sent = 0
            while sent < bytes.count {
                let wrote = bytes[sent...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
                if wrote < 0 && errno == EINTR { continue }
                if wrote <= 0 { return false }
                sent += wrote
            }
            return true
        }
    }

    public func readLine() -> String? {
        while true {
            if let newline = buffer.firstIndex(of: 0x0A) {
                let line = String(decoding: buffer[..<newline], as: UTF8.self)
                buffer.removeSubrange(...newline)
                return line
            }
            guard buffer.count <= lineLimit else { return nil }
            var chunk = [UInt8](repeating: 0, count: 65_536)
            let got = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if got < 0 && errno == EINTR { continue }
            if got <= 0 { return nil }
            buffer.append(contentsOf: chunk[..<got])
        }
    }

    public func close() {
        closing.withLock {
            guard !closed else { return }
            closed = true
            // Wakes a reader blocked in read; the descriptor goes with the object.
            shutdown(fd, SHUT_RDWR)
        }
    }

    deinit { Darwin.close(fd) }
}
