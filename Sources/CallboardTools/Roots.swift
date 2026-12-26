// Path confinement (SPEC §6.4, §9.3): a path argument names a file inside a root
// the product chose, and nothing a caller writes can name one outside it —
// not by `..`, not by an absolute path, and not through a symbolic link.

import Foundation

public struct Roots: Sendable, Equatable {
    private var directories: [String: String] = [:]

    public init() {}

    public mutating func add(_ name: String, directory: String) { directories[name] = directory }

    public func directory(_ name: String) -> String? { directories[name] }

    /// The absolute path of `relative` inside the root called `name`.
    public func confine(_ name: String, _ relative: String) throws(Refusal) -> String {
        guard let root = directories[name] else {
            throw Refusal(Code.internal, "no root is called \"\(name)\"")
        }
        return try Roots.confine(root: root, relative)
    }

    public static func confine(root: String, _ relative: String) throws(Refusal) -> String {
        func outside(_ why: String) -> Refusal {
            Refusal(Code.pathOutsideRoot, "\"\(relative)\" \(why)", hint: "Give a path relative to the folder, without \"..\".")
        }
        guard !relative.isEmpty, !relative.utf8.contains(0) else { throw outside("is not a path") }
        guard !relative.hasPrefix("/"), !relative.hasPrefix("~") else { throw outside("is not relative to the folder") }
        let parts = relative.split(separator: "/", omittingEmptySubsequences: true).map(String.init).filter { $0 != "." }
        guard !parts.contains("..") else { throw outside("leaves the folder") }

        guard let base = realpath(root) else {
            throw Refusal(Code.internal, "the folder \(root) cannot be read")
        }
        // Resolve the deepest part that exists; what does not exist yet
        // cannot be a link, and is appended as written.
        var existing = parts
        var pending: [String] = []
        var resolved = base
        while true {
            let candidate = ([base] + existing).joined(separator: "/")
            if let real = realpath(candidate) { resolved = real; break }
            guard let last = existing.popLast() else { break }
            pending.insert(last, at: 0)
        }
        guard resolved == base || resolved.hasPrefix(base == "/" ? "/" : base + "/") else {
            throw outside("leads outside the folder")
        }
        return ([resolved] + pending).joined(separator: "/")
    }

    private static func realpath(_ path: String) -> String? {
        guard let pointer = Foundation.realpath(path, nil) else { return nil }
        defer { free(pointer) }
        return String(cString: pointer)
    }
}
