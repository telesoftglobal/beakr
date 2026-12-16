import Darwin
import Foundation
import BeakrNetCore

/// Candidate location for a single exploratory authority. The root must be
/// shared by every cooperating writer and protected from replacement.
struct AuthorityOwnershipLocation: Sendable {
    let authoritiesRoot: URL
    let profileID: NetworkProfileID

    var bundleURL: URL {
        authoritiesRoot.standardizedFileURL.resolvingSymlinksInPath()
            .appendingPathComponent(profileID.rawValue.uuidString.lowercased(), isDirectory: true)
    }

    var lockURL: URL {
        AuthorityLedgerLease.lockURL(authoritiesRoot: authoritiesRoot, profileID: profileID)
    }
}

/// Prototype advisory lease for cooperating authority writers. Not connected to
/// production authority startup. Older binaries cannot be excluded by this lock.
package final class AuthorityLedgerLease: Sendable {
    enum Failure: Error, Equatable { case alreadyOwned, invalidLockFile, system(Int32) }

    private let descriptor: Int32

    static func lockURL(for ledgerURL: URL) -> URL {
        let directory = ledgerURL.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
        return directory.appendingPathComponent(".\(ledgerURL.lastPathComponent).owner.lock")
    }

    /// Candidate location outside a replaceable profile bundle. Every writer
    /// must receive the same stable root and immutable profile identifier.
    static func lockURL(authoritiesRoot: URL, profileID: NetworkProfileID) -> URL {
        let root = authoritiesRoot.standardizedFileURL.resolvingSymlinksInPath()
        return root.appendingPathComponent(".authority-\(profileID.rawValue.uuidString.lowercased()).owner.lock")
    }

    package init(lockURL: URL) throws {
        let fd = lockURL.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return Darwin.open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
        }
        guard fd >= 0 else { throw Failure.system(errno) }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            let code = errno
            Darwin.close(fd)
            throw Failure.system(code)
        }
        guard (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), info.st_nlink == 1 else {
            Darwin.close(fd)
            throw Failure.invalidLockFile
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            Darwin.close(fd)
            if code == EWOULDBLOCK { throw Failure.alreadyOwned }
            throw Failure.system(code)
        }
        descriptor = fd
    }

    deinit {
        // Keep the lock file: unlinking can create two independently locked inodes.
        Darwin.close(descriptor)
    }

    /// Used when a scope ends or an exclusive open fails before returning an owner.
    func unlockScopedLease() {
        _ = flock(descriptor, LOCK_UN)
    }
}

/// Experimental ownership boundary for cooperating device trust writers.
/// The caller supplies a stable, shared lock root outside replaceable profile
/// storage. This does not exclude older or otherwise uncooperative writers.
enum CredentialTrustMutationLease {
    static func lockURL(lockRoot: URL, profileID: NetworkProfileID) -> URL {
        let root = lockRoot.standardizedFileURL.resolvingSymlinksInPath()
        return root.appendingPathComponent(".device-trust-\(profileID.rawValue.uuidString.lowercased()).owner.lock")
    }

    /// Keep the lease through the complete synchronous read/check/write unit.
    /// Callers must not start asynchronous work which outlives this closure.
    static func withLease<T>(lockRoot: URL, profileID: NetworkProfileID,
                             _ operation: () throws -> T) throws -> T {
        let lease = try AuthorityLedgerLease(lockURL: lockURL(lockRoot: lockRoot, profileID: profileID))
        defer { lease.unlockScopedLease() }
        return try operation()
    }

    /// Cancellation does not release ownership until the operation has actually
    /// returned; its implementation must drain any work it starts before then.
    static func withAsyncLease<T: Sendable>(lockRoot: URL, profileID: NetworkProfileID,
                                             _ operation: @Sendable () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        let lease = try AuthorityLedgerLease(lockURL: lockURL(lockRoot: lockRoot, profileID: profileID))
        defer { lease.unlockScopedLease() }
        try Task.checkCancellation()
        return try await operation()
    }
}
