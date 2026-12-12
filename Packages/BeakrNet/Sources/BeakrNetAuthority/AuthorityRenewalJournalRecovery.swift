import Foundation
import CryptoKit
import BeakrNetCore

/// Pure, unconnected recovery decision. The caller must hold exclusive
/// ownership and must durably persist checkpoint transitions and exact bytes.
enum AuthorityRenewalJournalRecovery {
    enum Decision: Equatable { case ready, install(Data), finalize }
    enum Failure: Error, Equatable { case missingPendingArtifact, expectedStableCheckpoint, notAppendOnly }

    /// Produces a pending checkpoint only after authenticating both snapshots.
    /// The caller must durably stage the exact proposed bytes before persisting
    /// the returned checkpoint; neither operation is performed here.
    static func prepare(checkpoint: AuthorityRenewalCheckpoint, current: Data?, proposed: Data,
                        networkID: NetworkID, environment: String,
                        authorityPublicKey: Data) throws -> AuthorityRenewalCheckpoint {
        guard case .stable = checkpoint else { throw Failure.expectedStableCheckpoint }
        guard try decide(checkpoint: checkpoint, current: current, pending: nil,
                         networkID: networkID, environment: environment,
                         authorityPublicKey: authorityPublicKey) == .ready else {
            throw Failure.expectedStableCheckpoint
        }
        let oldRecords = try current.map {
            try AuthorityRenewalJournal.verifyArtifact($0, networkID: networkID,
                environment: environment, authorityPublicKey: authorityPublicKey)
        } ?? []
        let newRecords = try AuthorityRenewalJournal.verifyArtifact(proposed, networkID: networkID,
            environment: environment, authorityPublicKey: authorityPublicKey)
        guard newRecords.count > oldRecords.count,
              oldRecords.allSatisfy({ newRecords.contains($0) }) else { throw Failure.notAppendOnly }
        let previous = current.map { Data(SHA256.hash(data: $0)) }
        let next = Data(SHA256.hash(data: proposed))
        let pending = AuthorityRenewalCheckpoint.pending(previous: previous, next: next)
        _ = try pending.recover(observedDigest: previous)
        return pending
    }

    static func decide(checkpoint: AuthorityRenewalCheckpoint, current: Data?, pending: Data?,
                       networkID: NetworkID, environment: String, authorityPublicKey: Data) throws -> Decision {
        if let current {
            _ = try AuthorityRenewalJournal.verifyArtifact(current, networkID: networkID,
                environment: environment, authorityPublicKey: authorityPublicKey)
        }
        let observed = current.map { Data(SHA256.hash(data: $0)) }
        switch try checkpoint.recover(observedDigest: observed) {
        case .ready:
            return .ready
        case .writePending, .finalizePending:
            guard let pending else { throw Failure.missingPendingArtifact }
            try checkpoint.verifyPendingArtifact(pending, maximumBytes: AuthorityRenewalPendingArtifact.maximumBytes)
            _ = try AuthorityRenewalJournal.verifyArtifact(pending, networkID: networkID,
                environment: environment, authorityPublicKey: authorityPublicKey)
            if observed == Data(SHA256.hash(data: pending)) { return .finalize }
            return .install(pending)
        }
    }
}
