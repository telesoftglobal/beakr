import Foundation
import CryptoKit

/// Pure recovery decisions for a future independently protected checkpoint.
/// The owner must authenticate the journal, persist each checkpoint transition,
/// and retain the exact proposed bytes before using these decisions.
enum AuthorityRenewalCheckpoint: Equatable, Sendable {
    case stable(digest: Data?)
    case pending(previous: Data?, next: Data)

    enum Recovery: Equatable { case ready, writePending, finalizePending }
    enum Failure: Error, Equatable { case invalidCheckpoint, mismatch, pendingTooLarge }

    /// Only the exact artifact referenced by a trusted pending checkpoint may
    /// be installed. Authentication and durable storage are caller duties.
    func verifyPendingArtifact(_ data: Data, maximumBytes: Int) throws {
        guard maximumBytes > 0, data.count <= maximumBytes else { throw Failure.pendingTooLarge }
        guard case .pending(let previous, let next) = self,
              next.count == 32, previous == nil || previous?.count == 32, previous != next else {
            throw Failure.invalidCheckpoint
        }
        guard Data(SHA256.hash(data: data)) == next else { throw Failure.mismatch }
    }

    func recover(observedDigest: Data?) throws -> Recovery {
        func valid(_ digest: Data?) -> Bool { digest == nil || digest?.count == 32 }
        guard valid(observedDigest) else { throw Failure.invalidCheckpoint }
        switch self {
        case .stable(let digest):
            guard valid(digest) else { throw Failure.invalidCheckpoint }
            guard observedDigest == digest else { throw Failure.mismatch }
            return .ready
        case .pending(let previous, let next):
            guard valid(previous), next.count == 32, previous != next else { throw Failure.invalidCheckpoint }
            if observedDigest == previous { return .writePending }
            if observedDigest == next { return .finalizePending }
            throw Failure.mismatch
        }
    }
}
