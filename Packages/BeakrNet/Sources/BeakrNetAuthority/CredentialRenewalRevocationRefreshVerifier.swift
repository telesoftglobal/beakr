import Foundation
import BeakrNetCore
import BeakrNetSecurity

/// Validates fresh revocation evidence against the last authenticated snapshot.
/// The caller must compare and persist under exclusive ownership.
enum CredentialRenewalRevocationRefreshVerifier {
    enum Failure: Error, Equatable { case rollback }

    static func verify(previous: CredentialRevocationSnapshot, candidate: CredentialRevocationSnapshot,
                       authorityPublicKey: Data, now: Date) throws {
        let old = try RevocationVerifier.verify(previous, trustedAuthorityPublicKey: authorityPublicKey, now: now)
        let new = try LANHandshakeAuthenticator.validatedRevokedCredentialIDs(in: candidate,
            trustedAuthorityPublicKey: authorityPublicKey, now: now)
        let oldTime = previous.claims.generatedAtMilliseconds
        let newTime = candidate.claims.generatedAtMilliseconds
        guard newTime >= oldTime, old.isSubset(of: new), newTime != oldTime || candidate == previous else {
            throw Failure.rollback
        }
    }
}

/// Unconnected adapter. The caller must serialize all access to the underlying
/// store and ensure it has not been deleted or replaced between operations.
struct CredentialRenewalMonotonicRevocationStore: RevocationSnapshotPersisting {
    let underlying: any RevocationSnapshotPersisting
    let authorityPublicKey: Data
    let now: @Sendable () -> Date

    func loadSnapshot() throws -> CredentialRevocationSnapshot? { try underlying.loadSnapshot() }

    func saveSnapshot(_ snapshot: CredentialRevocationSnapshot) throws {
        guard let previous = try underlying.loadSnapshot() else {
            // A missing baseline is ambiguous and must not erase rollback evidence.
            throw Failure.missingBaseline
        }
        try CredentialRenewalRevocationRefreshVerifier.verify(previous: previous, candidate: snapshot,
            authorityPublicKey: authorityPublicKey, now: now())
        try underlying.saveSnapshot(snapshot)
    }

    enum Failure: Error, Equatable { case missingBaseline }
}
