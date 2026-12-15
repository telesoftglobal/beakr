import Foundation
import BeakrNetCore

private struct AuthorityRenewalRecord: Codable, Equatable, Sendable {
    let request: CredentialRenewalRequest
    let response: CredentialRenewalResponse
    let validity: TimeInterval
}

private struct AuthorityTrustLedger: Codable, Equatable, Sendable {
    let membership: ProfileMembershipSnapshot
    let revocations: CredentialRevocationSnapshot
    let renewals: [AuthorityRenewalRecord]?

    init(membership: ProfileMembershipSnapshot, revocations: CredentialRevocationSnapshot,
         renewals: [AuthorityRenewalRecord]? = nil) {
        self.membership = membership
        self.revocations = revocations
        self.renewals = renewals
    }
}

public enum AuthorityTrustStateError: Error, Equatable, Sendable {
    case noncanonicalLedger
    case ledgerTooLarge
    case nodeNotFound
    case unavailable
    case administratorMismatch
    case renewalConflict
    case renewalCapacityExceeded
    case invalidRenewalValidity
}

struct CredentialRenewalPublishedTrust: Codable, Equatable, Sendable {
    let membership: ProfileMembershipSnapshot
    let revocations: CredentialRevocationSnapshot
}

public struct InspectedAuthorityTrust: Sendable {
    public let membership: ProfileMembershipSnapshot
    public let revocations: CredentialRevocationSnapshot
}

/// Authority-host composition boundary. Membership and revocations are stored
/// in one canonical ledger so an operator mutation becomes durable as a unit
/// before either independently served endpoint advances.
/// Callers must ensure exclusive ownership of the ledger for this coordinator's
/// entire lifetime. Actor isolation does not coordinate another coordinator or
/// another process, and atomic file replacement is not a cross-process lock.
public actor AuthorityTrustStateCoordinator: CertificateEnrollmentMembershipPublishing {
    public static let maximumLedgerBytes = 4_194_304
    // Renew well before the LAN admission freshness limit, even without mutations.
    public static let revocationRenewalInterval: TimeInterval = 60 * 60

    /// Reads an existing ledger without creating it, mutating it, or starting endpoints.
    /// The caller must coordinate writers and independently enforce revocation freshness.
    public static func inspectExistingLedger(
        at ledgerURL: URL,
        trustedAuthorityPublicKey: Data,
        networkID: NetworkID,
        environment: String,
        administratorCredential: NodeCredential,
        administratorNodeID: NodeID,
        administratorPublicKey: Data,
        now: Date = Date()
    ) throws -> InspectedAuthorityTrust {
        let handle = try FileHandle(forReadingFrom: ledgerURL)
        defer { try? handle.close() }
        var data = Data()
        while data.count <= maximumLedgerBytes {
            let chunk = try handle.read(upToCount: min(65_536, maximumLedgerBytes + 1 - data.count)) ?? Data()
            if chunk.isEmpty { break }
            data.append(chunk)
        }
        guard data.count <= maximumLedgerBytes else { throw AuthorityTrustStateError.ledgerTooLarge }
        let ledger = try JSONDecoder().decode(AuthorityTrustLedger.self, from: data)
        guard try encode(ledger) == data else { throw AuthorityTrustStateError.noncanonicalLedger }
        try verify(ledger, trustedAuthorityPublicKey: trustedAuthorityPublicKey,
                   networkID: networkID, environment: environment, now: now)
        let revoked = try RevocationVerifier.verify(ledger.revocations, trustedAuthorityPublicKey: trustedAuthorityPublicKey, now: now)
        try CredentialVerifier.verify(administratorCredential, trustedAuthorityPublicKey: trustedAuthorityPublicKey,
                                      networkID: networkID, environment: environment, revokedCredentialIDs: revoked, now: now)
        guard administratorCredential.claims.nodeID == administratorNodeID,
              administratorCredential.claims.nodePublicKey == administratorPublicKey,
              ledger.membership.claims.records.contains(where: {
                  $0.credential == administratorCredential && $0.certificatePublicKey == administratorPublicKey
              }) else { throw AuthorityTrustStateError.administratorMismatch }
        return InspectedAuthorityTrust(membership: ledger.membership, revocations: ledger.revocations)
    }

    public let membershipEndpoint: ProfileMembershipHTTPEndpoint
    public let revocationEndpoint: RevocationSnapshotHTTPEndpoint

    private let authority: CredentialAuthority
    private let networkID: NetworkID
    private let environment: String
    private let ledgerURL: URL
    private let ownershipLease: AuthorityLedgerLease?
    private var ledger: AuthorityTrustLedger

    private init(
        authority: CredentialAuthority,
        networkID: NetworkID,
        environment: String,
        ledgerURL: URL,
        ownershipLease: AuthorityLedgerLease?,
        ledger: AuthorityTrustLedger,
        membershipEndpoint: ProfileMembershipHTTPEndpoint,
        revocationEndpoint: RevocationSnapshotHTTPEndpoint
    ) {
        self.authority = authority
        self.networkID = networkID
        self.environment = environment
        self.ledgerURL = ledgerURL
        self.ownershipLease = ownershipLease
        self.ledger = ledger
        self.membershipEndpoint = membershipEndpoint
        self.revocationEndpoint = revocationEndpoint
    }

    public static func open(
        authority: CredentialAuthority,
        networkID: NetworkID,
        environment: String,
        networkDisplayName: String = "Network",
        ledgerURL: URL,
        now: Date = Date()
    ) async throws -> AuthorityTrustStateCoordinator {
        try await openImpl(authority: authority, networkID: networkID, environment: environment,
            networkDisplayName: networkDisplayName, ledgerURL: ledgerURL, now: now, ownershipLease: nil)
    }

    /// Isolated integration prototype. It excludes only cooperating writers;
    /// production callers continue to use the existing startup path.
    static func openExclusively(
        authority: CredentialAuthority, networkID: NetworkID, environment: String,
        networkDisplayName: String = "Network", location: AuthorityOwnershipLocation, now: Date = Date()
    ) async throws -> AuthorityTrustStateCoordinator {
        try await openExclusively(
            authority: authority, networkID: networkID, environment: environment,
            networkDisplayName: networkDisplayName,
            ledgerURL: location.bundleURL.appendingPathComponent(NetworkBootstrap.trustLedgerFilename),
            lockURL: location.lockURL, now: now
        )
    }

    static func openExclusively(
        authority: CredentialAuthority, networkID: NetworkID, environment: String,
        networkDisplayName: String = "Network", ledgerURL: URL, lockURL: URL, now: Date = Date()
    ) async throws -> AuthorityTrustStateCoordinator {
        let lease = try AuthorityLedgerLease(lockURL: lockURL)
        do {
            return try await openImpl(authority: authority, networkID: networkID, environment: environment,
                networkDisplayName: networkDisplayName, ledgerURL: ledgerURL, now: now, ownershipLease: lease)
        } catch {
            lease.unlockScopedLease()
            throw error
        }
    }

    private static func openImpl(
        authority: CredentialAuthority, networkID: NetworkID, environment: String,
        networkDisplayName: String, ledgerURL: URL, now: Date, ownershipLease: AuthorityLedgerLease?
    ) async throws -> AuthorityTrustStateCoordinator {
        let ledger: AuthorityTrustLedger
        if FileManager.default.fileExists(atPath: ledgerURL.path) {
            let data = try Data(contentsOf: ledgerURL)
            guard data.count <= maximumLedgerBytes else { throw AuthorityTrustStateError.ledgerTooLarge }
            ledger = try JSONDecoder().decode(AuthorityTrustLedger.self, from: data)
            guard try encode(ledger) == data else { throw AuthorityTrustStateError.noncanonicalLedger }
        } else {
            let membership = try ProfileMembershipAuthority(
                privateKeyRepresentation: authority.privateKeyRepresentation
            ).sign(.init(
                networkID: networkID,
                networkDisplayName: networkDisplayName,
                generation: 0,
                generatedAtMilliseconds: milliseconds(now),
                records: []
            ))
            ledger = AuthorityTrustLedger(
                membership: membership,
                revocations: try authority.issueRevocationSnapshot(revocations: [], now: now)
            )
            try persist(ledger, to: ledgerURL)
        }
        try verify(ledger, authority: authority, networkID: networkID, environment: environment, now: now)
        let coordinator = AuthorityTrustStateCoordinator(
            authority: authority,
            networkID: networkID,
            environment: environment,
            ledgerURL: ledgerURL,
            ownershipLease: ownershipLease,
            ledger: ledger,
            membershipEndpoint: .init(snapshot: ledger.membership),
            revocationEndpoint: .init(snapshot: ledger.revocations)
        )
        await coordinator.revocationEndpoint.setSnapshotProvider { [weak coordinator] date in
            guard let coordinator else { throw AuthorityTrustStateError.unavailable }
            return try await coordinator.revocationSnapshotForServing(now: date)
        }
        return coordinator
    }

    /// Writes a fresh trust ledger containing only the replacement administrator.
    /// This is used by an immediate authority reset, where credentials issued by
    /// the retiring authority intentionally stop being trusted at cutover.
    public static func writeSingleMemberLedger(
        authority: CredentialAuthority,
        networkID: NetworkID,
        environment: String,
        networkDisplayName: String,
        administratorCredential: NodeCredential,
        certificatePublicKey: Data,
        to ledgerURL: URL,
        now: Date = Date()
    ) throws {
        try CredentialVerifier.verify(
            administratorCredential,
            trustedAuthorityPublicKey: authority.publicKeyRepresentation,
            networkID: networkID,
            environment: environment,
            now: now
        )
        let membership = try ProfileMembershipAuthority(
            privateKeyRepresentation: authority.privateKeyRepresentation
        ).sign(.init(
            networkID: networkID,
            networkDisplayName: networkDisplayName,
            generation: 0,
            generatedAtMilliseconds: milliseconds(now),
            records: [.init(
                credential: administratorCredential,
                certificatePublicKey: certificatePublicKey,
                sessionID: SessionID()
            )]
        ))
        let ledger = AuthorityTrustLedger(
            membership: membership,
            revocations: try authority.issueRevocationSnapshot(revocations: [], now: now)
        )
        try verify(
            ledger,
            authority: authority,
            networkID: networkID,
            environment: environment,
            now: now
        )
        try persist(ledger, to: ledgerURL)
    }

    public func publishEnrollment(
        request: CertificateEnrollmentRequest,
        response: CertificateEnrollmentResponse,
        now: Date
    ) async throws {
        try await approve(
            credential: request.credential,
            certificatePublicKey: response.nodePublicKey,
            now: now
        )
    }

    public func approve(
        credential: NodeCredential,
        certificatePublicKey: Data,
        now: Date = Date()
    ) async throws {
        try CredentialVerifier.verify(
            credential,
            trustedAuthorityPublicKey: authority.publicKeyRepresentation,
            networkID: networkID,
            environment: environment,
            revokedCredentialIDs: Set(ledger.revocations.claims.revocations.map(\.credentialID)),
            now: now
        )
        let nodeID = credential.claims.nodeID
        let session = ledger.membership.claims.records.first {
            $0.credential.claims.nodeID == nodeID
        }?.sessionID ?? SessionID()
        var records = ledger.membership.claims.records.filter {
            $0.credential.claims.nodeID != nodeID
        }
        records.append(.init(
            credential: credential,
            certificatePublicKey: certificatePublicKey,
            sessionID: session
        ))
        try await commit(records: records, revocations: ledger.revocations.claims.revocations, now: now)
    }

    public func removeAndRevoke(
        nodeID: NodeID,
        reason: String,
        now: Date = Date()
    ) async throws {
        guard let record = ledger.membership.claims.records.first(where: {
            $0.credential.claims.nodeID == nodeID
        }) else { throw AuthorityTrustStateError.nodeNotFound }
        var revocations = ledger.revocations.claims.revocations.filter {
            $0.credentialID != record.credential.claims.credentialID
        }
        revocations.append(.init(
            credentialID: record.credential.claims.credentialID,
            revokedAtMilliseconds: Self.milliseconds(now),
            reason: reason
        ))
        try await commit(
            records: ledger.membership.claims.records.filter {
                $0.credential.claims.nodeID != nodeID
            },
            revocations: revocations,
            now: now
        )
    }

    /// Preliminary admission only. Issuance must repeat this check inside the
    /// same non-suspending transaction that commits the durable renewal result.
    func verifyRenewalPreflight(_ request: CredentialRenewalRequest, now: Date) throws {
        try request.verifyProof()
        try RenewalCandidateVerifier.verify(
            request.credential,
            membership: ledger.membership,
            trustedAuthorityPublicKey: authority.publicKeyRepresentation,
            networkID: networkID,
            environment: environment,
            revokedCredentialIDs: Set(ledger.revocations.claims.revocations.map(\.credentialID)),
            now: now
        )
    }

    /// Stages a replayable result without publishing or activating membership.
    /// This prototype has no endpoint; callers must not deliver the result until
    /// replacement activation and revocation-safe replay are implemented.
    func stageRenewal(_ request: CredentialRenewalRequest, validity: TimeInterval,
                      now: Date) throws -> CredentialRenewalResponse {
        guard validity.isFinite, validity > 0, validity <= 366 * 24 * 60 * 60 else {
            throw AuthorityTrustStateError.invalidRenewalValidity
        }
        let records = ledger.renewals ?? []
        if let existing = records.first(where: { $0.request.requestID == request.requestID }) {
            guard existing.request == request, existing.validity == validity else {
                throw AuthorityTrustStateError.renewalConflict
            }
            try request.verifyProof()
            let revoked = Set(ledger.revocations.claims.revocations.map(\.credentialID))
            guard !revoked.contains(request.credential.claims.credentialID) else {
                throw CredentialVerificationError.revoked
            }
            let replacement = try existing.response.verify(for: request,
                trustedAuthorityPublicKey: authority.publicKeyRepresentation, revokedCredentialIDs: revoked, now: now)
            if ledger.membership.claims.records.contains(where: { $0.credential == replacement }) {
                // An already-published result can be recovered after the old
                // credential expires, but only while replacement access remains current.
                try RenewalCandidateVerifier.verify(replacement, membership: ledger.membership,
                    trustedAuthorityPublicKey: authority.publicKeyRepresentation, networkID: networkID,
                    environment: environment, revokedCredentialIDs: revoked, now: now)
            } else {
                try verifyRenewalPreflight(request, now: now)
            }
            return existing.response
        }
        try verifyRenewalPreflight(request, now: now)
        // Keep prior decisions for replay and audit, while permitting a later
        // renewal of the newly installed credential. Two requests for the same
        // credential must still resolve to one durable decision.
        guard !records.contains(where: { $0.request.credential.claims.credentialID == request.credential.claims.credentialID }) else {
            throw AuthorityTrustStateError.renewalConflict
        }
        guard records.count < 256 else { throw AuthorityTrustStateError.renewalCapacityExceeded }
        let old = request.credential.claims
        let replacement = try authority.issue(nodeID: old.nodeID, nodePublicKey: old.nodePublicKey,
            networkID: networkID, environment: environment, validity: validity,
            serviceScopes: old.serviceScopes, now: now)
        let response = try CredentialRenewalResponse.signed(request: request, replacement: replacement, authority: authority)
        _ = try response.verify(for: request, trustedAuthorityPublicKey: authority.publicKeyRepresentation,
                                revokedCredentialIDs: Set(ledger.revocations.claims.revocations.map(\.credentialID)), now: now)
        let updated = (records + [AuthorityRenewalRecord(request: request, response: response, validity: validity)])
            .sorted { $0.request.requestID.uuidString < $1.request.requestID.uuidString }
        let proposed = AuthorityTrustLedger(membership: ledger.membership, revocations: ledger.revocations, renewals: updated)
        try Self.verify(proposed, authority: authority, networkID: networkID, environment: environment, now: now)
        try Self.persist(proposed, to: ledgerURL)
        ledger = proposed
        return response
    }

    /// Applies a staged replacement after a signed device confirmation. The
    /// caller must durably retain the verified response before confirmation.
    /// This remains internal until transport, recovery and compatibility exist.
    func activateRenewal(_ request: CredentialRenewalRequest, confirmation: CredentialRenewalConfirmation,
                         now: Date) async throws -> ProfileMembershipSnapshot {
        guard let record = ledger.renewals?.first(where: { $0.request.requestID == request.requestID }),
              record.request == request else { throw AuthorityTrustStateError.renewalConflict }
        try request.verifyProof()
        try confirmation.verify(for: record.response)
        let revoked = Set(ledger.revocations.claims.revocations.map(\.credentialID))
        let replacement = try record.response.verify(for: request, trustedAuthorityPublicKey: authority.publicKeyRepresentation,
                                                      revokedCredentialIDs: revoked, now: now)
        if ledger.membership.claims.records.contains(where: { $0.credential == replacement }) {
            try RenewalCandidateVerifier.verify(replacement, membership: ledger.membership,
                trustedAuthorityPublicKey: authority.publicKeyRepresentation, networkID: networkID,
                environment: environment, revokedCredentialIDs: revoked, now: now)
            return ledger.membership
        }
        try verifyRenewalPreflight(request, now: now)
        guard let previous = ledger.membership.claims.records.first(where: { $0.credential == request.credential }) else {
            throw AuthorityTrustStateError.renewalConflict
        }
        var members = ledger.membership.claims.records.filter { $0.credential.claims.nodeID != replacement.claims.nodeID }
        members.append(.init(credential: replacement, certificatePublicKey: previous.certificatePublicKey,
                             sessionID: previous.sessionID))
        try await commit(records: members, revocations: ledger.revocations.claims.revocations, now: now)
        // Another actor operation can remove access while endpoint publication suspends.
        try RenewalCandidateVerifier.verify(replacement, membership: ledger.membership,
            trustedAuthorityPublicKey: authority.publicKeyRepresentation, networkID: networkID,
            environment: environment,
            revokedCredentialIDs: Set(ledger.revocations.claims.revocations.map(\.credentialID)), now: now)
        return ledger.membership
    }

    /// Reads both signed snapshots from one actor-isolated ledger state. A
    /// caller must still authenticate transport and verify both on receipt.
    func renewalPublishedTrust(_ request: CredentialRenewalRequest,
                               confirmation: CredentialRenewalConfirmation,
                               now: Date) throws -> CredentialRenewalPublishedTrust {
        guard let record = ledger.renewals?.first(where: { $0.request.requestID == request.requestID }),
              record.request == request else { throw AuthorityTrustStateError.renewalConflict }
        try request.verifyProof()
        try confirmation.verify(for: record.response)
        let revoked = Set(ledger.revocations.claims.revocations.map(\.credentialID))
        guard !revoked.contains(request.credential.claims.credentialID) else {
            throw CredentialVerificationError.revoked
        }
        let replacement = try record.response.verify(for: request,
            trustedAuthorityPublicKey: authority.publicKeyRepresentation, revokedCredentialIDs: revoked, now: now)
        try RenewalCandidateVerifier.verify(replacement, membership: ledger.membership,
            trustedAuthorityPublicKey: authority.publicKeyRepresentation, networkID: networkID,
            environment: environment, revokedCredentialIDs: revoked, now: now)
        return CredentialRenewalPublishedTrust(membership: ledger.membership, revocations: ledger.revocations)
    }

    public func membershipSnapshot() -> ProfileMembershipSnapshot { ledger.membership }
    public func revocationSnapshot() -> CredentialRevocationSnapshot { ledger.revocations }

    /// Installs an already authority-signed membership decision while retaining
    /// the canonical revocation snapshot. Replaying the installed generation is
    /// idempotent; conflicting or skipped generations fail closed.
    public func installMembershipSnapshot(
        _ membership: ProfileMembershipSnapshot,
        now: Date = Date()
    ) async throws {
        if membership == ledger.membership { return }
        guard membership.claims.generation == ledger.membership.claims.generation + 1 else {
            throw AuthorityTrustStateError.noncanonicalLedger
        }
        let proposed = AuthorityTrustLedger(
            membership: membership,
            revocations: ledger.revocations,
            renewals: ledger.renewals
        )
        try Self.verify(
            proposed,
            authority: authority,
            networkID: networkID,
            environment: environment,
            now: now
        )
        try Self.persist(proposed, to: ledgerURL)
        ledger = proposed
        try await membershipEndpoint.replaceSnapshot(membership)
    }

    private func revocationSnapshotForServing(now: Date) throws -> CredentialRevocationSnapshot {
        let generatedAt = Date(timeIntervalSince1970:
            TimeInterval(ledger.revocations.claims.generatedAtMilliseconds) / 1_000)
        if now.timeIntervalSince(generatedAt) >= Self.revocationRenewalInterval {
            try renewRevocationLedger(now: now)
        }
        return ledger.revocations
    }

    /// Re-signs the current revocation set so peers can authenticate after the
    /// previous snapshot's freshness window has elapsed.
    public func refreshRevocationSnapshot(now: Date = Date()) async throws {
        try renewRevocationLedger(now: now)
        try await revocationEndpoint.replaceSnapshot(ledger.revocations)
    }

    // No suspension between reading, persisting, and installing the ledger:
    // request-driven renewal must not overwrite a concurrent membership change.
    private func renewRevocationLedger(now: Date) throws {
        let nextMilliseconds = max(
            Self.milliseconds(now),
            ledger.revocations.claims.generatedAtMilliseconds + 1
        )
        let snapshot = try authority.issueRevocationSnapshot(
            revocations: ledger.revocations.claims.revocations,
            now: Date(timeIntervalSince1970: TimeInterval(nextMilliseconds) / 1_000)
        )
        let proposed = AuthorityTrustLedger(
            membership: ledger.membership,
            revocations: snapshot,
            renewals: ledger.renewals
        )
        try Self.verify(
            proposed,
            authority: authority,
            networkID: networkID,
            environment: environment,
            now: now
        )
        try Self.persist(proposed, to: ledgerURL)
        ledger = proposed
    }

    public func renameNetwork(to displayName: String, now: Date = Date()) async throws {
        try await commit(
            records: ledger.membership.claims.records,
            revocations: ledger.revocations.claims.revocations,
            networkDisplayName: displayName,
            now: now
        )
    }

    private func commit(
        records: [ProfileMembershipRecord],
        revocations: [CredentialRevocation],
        networkDisplayName: String? = nil,
        now: Date
    ) async throws {
        let membership = try ProfileMembershipAuthority(
            privateKeyRepresentation: authority.privateKeyRepresentation
        ).sign(.init(
            networkID: networkID,
            networkDisplayName: networkDisplayName ?? ledger.membership.claims.networkDisplayName,
            generation: ledger.membership.claims.generation + 1,
            generatedAtMilliseconds: Self.milliseconds(now),
            records: records
        ))
        let nextRevocationMilliseconds = max(
            Self.milliseconds(now),
            ledger.revocations.claims.generatedAtMilliseconds + 1
        )
        let revocationSnapshot = try authority.issueRevocationSnapshot(
            revocations: revocations,
            now: Date(timeIntervalSince1970: TimeInterval(nextRevocationMilliseconds) / 1_000)
        )
        let proposed = AuthorityTrustLedger(
            membership: membership,
            revocations: revocationSnapshot,
            renewals: ledger.renewals
        )
        try Self.verify(
            proposed,
            authority: authority,
            networkID: networkID,
            environment: environment,
            now: now
        )
        try Self.persist(proposed, to: ledgerURL)
        ledger = proposed
        try await membershipEndpoint.replaceSnapshot(membership)
        try await revocationEndpoint.replaceSnapshot(revocationSnapshot)
    }

    private static func verify(
        _ ledger: AuthorityTrustLedger,
        authority: CredentialAuthority,
        networkID: NetworkID,
        environment: String,
        now: Date
    ) throws {
        try verify(ledger, trustedAuthorityPublicKey: authority.publicKeyRepresentation,
                   networkID: networkID, environment: environment, now: now)
    }

    private static func verify(
        _ ledger: AuthorityTrustLedger,
        trustedAuthorityPublicKey: Data,
        networkID: NetworkID,
        environment: String,
        now: Date
    ) throws {
        let revoked = try RevocationVerifier.verify(
            ledger.revocations,
            trustedAuthorityPublicKey: trustedAuthorityPublicKey,
            now: now
        )
        try ProfileMembershipVerifier.verify(
            ledger.membership,
            networkID: networkID,
            environment: environment,
            trustedAuthorityPublicKey: trustedAuthorityPublicKey,
            revokedCredentialIDs: revoked,
            now: now,
            allowExpiredRecords: true
        )
        let renewals = ledger.renewals ?? []
        let ids = renewals.map { $0.request.requestID }
        let credentials = renewals.map { $0.request.credential.claims.credentialID }
        guard renewals.count <= 256, Set(ids).count == ids.count, Set(credentials).count == credentials.count,
              ids == ids.sorted(by: { $0.uuidString < $1.uuidString }) else {
            throw AuthorityTrustStateError.noncanonicalLedger
        }
        for record in renewals {
            guard record.validity.isFinite, record.validity > 0,
                  record.validity <= 366 * 24 * 60 * 60 else {
                throw AuthorityTrustStateError.noncanonicalLedger
            }
            let original = record.request.credential
            let issued = Date(timeIntervalSince1970: TimeInterval(original.claims.issuedAtMilliseconds) / 1_000)
            try CredentialVerifier.verify(original, trustedAuthorityPublicKey: trustedAuthorityPublicKey,
                networkID: networkID, environment: environment, now: issued, allowedClockSkew: 0)
            let replacementIssued = Date(timeIntervalSince1970:
                TimeInterval(record.response.replacement.claims.issuedAtMilliseconds) / 1_000)
            _ = try record.response.verify(for: record.request, trustedAuthorityPublicKey: trustedAuthorityPublicKey,
                                           revokedCredentialIDs: [], now: replacementIssued)
        }
    }

    private static func persist(_ ledger: AuthorityTrustLedger, to url: URL) throws {
        let data = try encode(ledger)
        guard data.count <= maximumLedgerBytes else { throw AuthorityTrustStateError.ledgerTooLarge }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
    }

    private static func encode(_ ledger: AuthorityTrustLedger) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(ledger)
    }

    private static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1_000).rounded(.down))
    }
}
