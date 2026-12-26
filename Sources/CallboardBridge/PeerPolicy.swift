// Who may speak on the Channel (SPEC §8.2). Settled from the operating
// system's account of the process on the other end of the socket, before a
// byte it sent is read. The kit holds no identifier and no signing team:
// the requirement is the product's, passed in.

import Foundation
import Security

public struct PeerPolicy: Sendable {
    /// A code-signing requirement in the system's requirement language, which
    /// the peer must satisfy. Nil is a development build: same user only.
    public var requirement: String?
    /// Code-directory hashes of helper builds the product has released. A
    /// running helper whose file was replaced by an update no longer
    /// satisfies a check against its file, and is accepted by its hash.
    public var earlierHelpers: Set<Data>

    public init(requirement: String?, earlierHelpers: Set<Data> = []) {
        self.requirement = requirement
        self.earlierHelpers = earlierHelpers
    }

    /// Same user, nothing more. For development builds.
    public static let sameUser = PeerPolicy(requirement: nil)

    public enum Verdict: Sendable, Equatable {
        case allowed
        /// Running code from a build the product released earlier.
        case allowedEarlierHelper
        case otherUser(uid_t)
        /// Refused, with the system's reason.
        case refused(String)

        public var isAllowed: Bool { self == .allowed || self == .allowedEarlierHelper }
    }

    /// Judges the process connected on `socket`, a Unix-domain socket.
    public func verdict(forSocket socket: Int32) -> Verdict {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(socket, &uid, &gid) == 0 else {
            return .refused("the peer's user could not be read (\(String(cString: strerror(errno))))")
        }
        guard uid == getuid() else { return .otherUser(uid) }
        guard let requirement else { return .allowed }

        // The audit token names the process itself, not a number that can
        // be reused by another process once this one exits.
        var token = audit_token_t()
        var size = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(socket, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0 else {
            return .refused("the peer's identity could not be read (\(String(cString: strerror(errno))))")
        }
        let tokenData = withUnsafeBytes(of: &token) { Data($0) }
        var code: SecCode?
        var status = SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: tokenData] as CFDictionary, [], &code)
        guard status == errSecSuccess, let code else { return .refused(Self.reason(status)) }

        var parsed: SecRequirement?
        status = SecRequirementCreateWithString(requirement as CFString, [], &parsed)
        guard status == errSecSuccess, let parsed else {
            return .refused("the product's signing requirement does not parse (\(Self.reason(status)))")
        }
        status = SecCodeCheckValidity(code, [], parsed)
        if status == errSecSuccess { return .allowed }
        if let hash = Self.directoryHash(of: code), earlierHelpers.contains(hash) { return .allowedEarlierHelper }
        return .refused(Self.reason(status))
    }

    /// The code-directory hash of the running code, as the kernel holds it.
    public static func directoryHash(of code: SecCode) -> Data? {
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, [], &information) == errSecSuccess,
              let information = information as? [String: Any] else { return nil }
        return information[kSecCodeInfoUnique as String] as? Data
    }

    /// This process's own code-directory hash: what a release script records
    /// for a helper build, and what a test compares against.
    public static func ownDirectoryHash() -> Data? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        return directoryHash(of: code)
    }

    private static func reason(_ status: OSStatus) -> String {
        (SecCopyErrorMessageString(status, nil) as String?) ?? "error \(status)"
    }
}

extension PeerPolicy {
    /// What a socket server asks of each accepted socket: nil to let the
    /// peer in, or the refusal line to send before closing.
    ///
    ///     SocketServer(handlers: handlers, admit: policy.admission)
    public var admission: @Sendable (Int32) -> String? {
        { socket in Handshake.refusal(for: self.verdict(forSocket: socket))?.json.stringified() }
    }
}
