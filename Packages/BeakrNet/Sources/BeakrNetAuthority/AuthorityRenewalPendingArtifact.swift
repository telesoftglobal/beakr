import Foundation
import Darwin

/// Unconnected prototype. The owner must serialize access and independently
/// authenticate journal bytes before staging or installing them. A failed or
/// interrupted write is preserved for inspection and is never overwritten.
enum AuthorityRenewalPendingArtifact {
    static let maximumBytes = 4_194_304
    enum Failure: Error, Equatable { case tooLarge, invalidFile, system(Int32) }

    static func stage(_ bytes: Data, at url: URL, checkpoint: AuthorityRenewalCheckpoint) throws {
        try checkpoint.verifyPendingArtifact(bytes, maximumBytes: maximumBytes)
        // No replace: a pre-existing or partial artifact must be inspected.
        do {
            try bytes.write(to: url, options: .withoutOverwriting)
        } catch {
            // A prior write can have succeeded even if its result was lost.
            // Only byte-identical, digest-verified content is safe to reuse.
            guard let existing = try? load(from: url, checkpoint: checkpoint), existing == bytes else {
                throw error
            }
        }
    }

    static func load(from url: URL, checkpoint: AuthorityRenewalCheckpoint) throws -> Data {
        let descriptor = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        }
        guard descriptor >= 0 else { throw Failure.system(errno) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            let code = errno
            Darwin.close(descriptor)
            throw Failure.system(code)
        }
        guard (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
            Darwin.close(descriptor)
            throw Failure.invalidFile
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var bytes = Data()
        while bytes.count <= maximumBytes {
            let chunk = try handle.read(upToCount: min(65_536, maximumBytes + 1 - bytes.count)) ?? Data()
            if chunk.isEmpty { break }
            bytes.append(chunk)
        }
        guard bytes.count <= maximumBytes else { throw Failure.tooLarge }
        try checkpoint.verifyPendingArtifact(bytes, maximumBytes: maximumBytes)
        return bytes
    }
}
