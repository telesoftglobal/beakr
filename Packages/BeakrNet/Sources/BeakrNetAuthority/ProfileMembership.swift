import CryptoKit
import Darwin
import Foundation
import BeakrNetCore
import BeakrNetSecurity

public struct ProfileMembershipRecord: Codable, Equatable, Sendable {
    public let credential: NodeCredential
    public let certificatePublicKey: Data
    public let sessionID: SessionID

    public init(credential: NodeCredential, certificatePublicKey: Data, sessionID: SessionID) {
        self.credential = credential
        self.certificatePublicKey = certificatePublicKey
        self.sessionID = sessionID
    }
}

public struct ProfileMembershipClaims: Codable, Equatable, Sendable {
    public static let currentVersion = 2
    public let version: Int
    public let networkID: NetworkID
    public let networkDisplayName: String
    public let generation: UInt64
    public let generatedAtMilliseconds: Int64
    public let records: [ProfileMembershipRecord]

    public init(
        version: Int = Self.currentVersion,
        networkID: NetworkID,
        networkDisplayName: String = "Network",
        generation: UInt64,
        generatedAtMilliseconds: Int64,
        records: [ProfileMembershipRecord]
    ) {
        self.version = version
        self.networkID = networkID
        self.networkDisplayName = networkDisplayName
        self.generation = generation
        self.generatedAtMilliseconds = generatedAtMilliseconds
        self.records = records.sorted {
            $0.credential.claims.nodeID.rawValue.uuidString <
            $1.credential.claims.nodeID.rawValue.uuidString
        }
    }
}

public struct ProfileMembershipSnapshot: Codable, Equatable, Sendable {
    public let claims: ProfileMembershipClaims
    public let authoritySignature: Data

    public init(claims: ProfileMembershipClaims, authoritySignature: Data) {
        self.claims = claims
        self.authoritySignature = authoritySignature
    }
}

public enum ProfileMembershipVerificationError: Error, Equatable, Sendable {
    case unsupportedVersion
    case wrongNetwork
    case invalidNetworkDisplayName
    case generatedInFuture
    case capacityExceeded
    case duplicateNode
    case duplicateCredential
    case duplicateCertificateKey
    case duplicateSession
    case certificateCredentialMismatch
    case invalidSignature
}

public struct ProfileMembershipAuthority: Sendable {
    private let privateKey: P256.Signing.PrivateKey

    public init(privateKeyRepresentation: Data) throws {
        privateKey = try P256.Signing.PrivateKey(rawRepresentation: privateKeyRepresentation)
    }

    public func sign(_ claims: ProfileMembershipClaims) throws -> ProfileMembershipSnapshot {
        let signature = try privateKey.signature(for: Self.transcript(claims))
        return ProfileMembershipSnapshot(
            claims: claims,
            authoritySignature: signature.derRepresentation
        )
    }

    fileprivate static func transcript(_ claims: ProfileMembershipClaims) throws -> Data {
        var data = Data("BeakrNet profile membership v1\0".utf8)
        data.append(try canonicalEncoder().encode(claims))
        return data
    }

    public static func canonicalEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}

/// Scheduling only; callers must independently validate authorization and
/// arrange lifecycle-safe execution. Expired access is never auto-renewed.
struct AccessCredentialRenewalPolicy: Sendable {
    enum Error: Swift.Error, Equatable {
        case invalidPolicy
        case invalidValidity
        case invalidTime
    }

    let renewalFraction: Double
    let scheduleJitterFraction: Double
    let initialRetryDelay: TimeInterval
    let maximumRetryDelay: TimeInterval
    let expirySafetyMargin: TimeInterval

    init(renewalFraction: Double = 2.0 / 3.0, scheduleJitterFraction: Double = 0.05,
         initialRetryDelay: TimeInterval = 30, maximumRetryDelay: TimeInterval = 3_600,
         expirySafetyMargin: TimeInterval = 300) throws {
        guard renewalFraction.isFinite, renewalFraction > 0, renewalFraction < 1,
              scheduleJitterFraction.isFinite, scheduleJitterFraction >= 0, scheduleJitterFraction < 0.5,
              initialRetryDelay.isFinite, initialRetryDelay > 0,
              maximumRetryDelay.isFinite, maximumRetryDelay >= initialRetryDelay,
              expirySafetyMargin.isFinite, expirySafetyMargin >= 0 else { throw Error.invalidPolicy }
        self.renewalFraction = renewalFraction
        self.scheduleJitterFraction = scheduleJitterFraction
        self.initialRetryDelay = initialRetryDelay
        self.maximumRetryDelay = maximumRetryDelay
        self.expirySafetyMargin = expirySafetyMargin
    }

    func nextAttempt(for credential: NodeCredential, now: Date, jitterUnit: Double) throws -> Date? {
        guard now.timeIntervalSince1970.isFinite, jitterUnit.isFinite else { throw Error.invalidTime }
        let issued = TimeInterval(credential.claims.issuedAtMilliseconds) / 1_000
        let expires = TimeInterval(credential.claims.expiresAtMilliseconds) / 1_000
        guard expires > issued else { throw Error.invalidValidity }
        guard now.timeIntervalSince1970 < expires else { return nil }
        let lifetime = expires - issued
        let jitter = min(1, max(-1, jitterUnit)) * scheduleJitterFraction
        let latest = max(issued, expires - max(expirySafetyMargin, 0.001))
        let scheduled = min(max(issued, issued + lifetime * (renewalFraction + jitter)), latest)
        return max(now, Date(timeIntervalSince1970: scheduled))
    }

    func retry(after failureCount: Int, now: Date, expiresAt: Date) throws -> Date? {
        guard now.timeIntervalSince1970.isFinite, expiresAt.timeIntervalSince1970.isFinite else {
            throw Error.invalidTime
        }
        guard now < expiresAt else { return nil }
        let exponent = min(30, max(1, failureCount) - 1)
        let delay = min(maximumRetryDelay, initialRetryDelay * pow(2, Double(exponent)))
        let retry = now.addingTimeInterval(delay)
        // A retry at or after expiry is not an automatic renewal attempt.
        return retry < expiresAt ? retry : nil
    }
}

/// A proof-of-possession building block; this is not an enabled wire endpoint.
struct CredentialRenewalRequest: Codable, Equatable, Sendable {
    private struct Claims: Codable, Equatable, Sendable {
        let version: Int
        let requestID: UUID
        let credential: NodeCredential
    }

    enum Error: Swift.Error, Equatable {
        case identityMismatch
        case unsupportedVersion
        case invalidSignature
    }

    private let claims: Claims
    private let signature: Data

    var requestID: UUID { claims.requestID }
    var credential: NodeCredential { claims.credential }

    static func signed(credential: NodeCredential, identity: NodeIdentity, requestID: UUID) throws -> Self {
        guard credential.claims.nodeID == identity.nodeID,
              credential.claims.nodePublicKey == identity.publicKeyRepresentation else {
            throw Error.identityMismatch
        }
        let claims = Claims(version: 1, requestID: requestID, credential: credential)
        return Self(claims: claims, signature: try identity.signature(
            forCertificateEnrollmentTranscript: transcript(claims)
        ))
    }

    func verifyProof() throws {
        guard claims.version == 1 else { throw Error.unsupportedVersion }
        guard signature.count <= 80,
              NodeIdentity.nodeID(forPublicKeyRepresentation: credential.claims.nodePublicKey) == credential.claims.nodeID,
              let publicKey = try? P256.Signing.PublicKey(x963Representation: credential.claims.nodePublicKey),
              let signature = try? P256.Signing.ECDSASignature(derRepresentation: signature),
              publicKey.isValidSignature(signature, for: try Self.transcript(claims)) else {
            throw Error.invalidSignature
        }
    }

    private static func transcript(_ claims: Claims) throws -> Data {
        Data("BeakrNet credential renewal request v1\0".utf8)
            + (try ProfileMembershipAuthority.canonicalEncoder().encode(claims))
    }
}

/// Persists one exact signed request for a profile. Its owner must ensure only
/// one store instance accesses this file and finish it only after durable install.
actor PendingCredentialRenewalStore {
    private struct Snapshot: Codable {
        let version: Int
        let request: CredentialRenewalRequest?
        let response: CredentialRenewalResponse?
        let confirmation: CredentialRenewalConfirmation?
        let baseline: CredentialRenewalPublishedTrust?
    }

    enum Error: Swift.Error, Equatable {
        case invalidSnapshot
        case tooLarge
        case wrongProfile
        case conflictingRequest
        case conflictingResponse
        case conflictingConfirmation
        case missingResponse
        case missingConfirmation
        case conflictingBaseline
        case invalidFileType
        case storage(Int32)
        case checkpointRecoveryRequired
        case checkpointReadOnly
    }

    private static let maximumBytes = 3_200_000
    private let fileURL: URL
    private let networkID: NetworkID
    private let nodeID: NodeID
    private let checkpointReadOnly: Bool
    private var request: CredentialRenewalRequest?
    private var response: CredentialRenewalResponse?
    private var confirmation: CredentialRenewalConfirmation?
    private var baseline: CredentialRenewalPublishedTrust?

    private init(fileURL: URL, networkID: NetworkID, nodeID: NodeID,
                 request: CredentialRenewalRequest?, response: CredentialRenewalResponse?,
                 confirmation: CredentialRenewalConfirmation?, baseline: CredentialRenewalPublishedTrust?,
                 checkpointReadOnly: Bool) {
        self.fileURL = fileURL
        self.networkID = networkID
        self.nodeID = nodeID
        self.checkpointReadOnly = checkpointReadOnly
        self.request = request
        self.response = response
        self.confirmation = confirmation
        self.baseline = baseline
    }

    /// The optional checkpoint must come from independently protected storage.
    /// This prototype does not implement or persist that storage.
    static func open(fileURL: URL, networkID: NetworkID, nodeID: NodeID,
                     checkpoint: AuthorityRenewalCheckpoint? = nil) throws -> PendingCredentialRenewalStore {
        func verifyCheckpoint(_ bytes: Data?) throws {
            guard let checkpoint else { return }
            let digest = bytes.map { Data(SHA256.hash(data: $0)) }
            guard try checkpoint.recover(observedDigest: digest) == .ready else {
                throw Error.checkpointRecoveryRequired
            }
        }
        let parentURL = fileURL.deletingLastPathComponent()
        let directory = parentURL.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return Darwin.open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard directory >= 0 else { throw Error.storage(errno) }
        defer { Darwin.close(directory) }
        let descriptor = fileURL.lastPathComponent.withCString { name in
            Darwin.openat(directory, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        }
        if descriptor < 0 {
            let code = errno
            guard code == ENOENT else { throw Error.storage(code) }
            try verifyCheckpoint(nil)
            return Self(fileURL: fileURL, networkID: networkID, nodeID: nodeID, request: nil, response: nil,
                        confirmation: nil, baseline: nil, checkpointReadOnly: checkpoint != nil)
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            let code = errno
            Darwin.close(descriptor)
            throw Error.storage(code)
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            Darwin.close(descriptor)
            throw Error.invalidFileType
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var data = Data()
        while data.count <= maximumBytes {
            let chunk = try handle.read(upToCount: min(16_384, maximumBytes + 1 - data.count)) ?? Data()
            if chunk.isEmpty { break }
            data.append(chunk)
        }
        guard data.count <= maximumBytes else { throw Error.tooLarge }
        try verifyCheckpoint(data)
        guard let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data),
              snapshot.version == 1,
              try ProfileMembershipAuthority.canonicalEncoder().encode(snapshot) == data else {
            throw Error.invalidSnapshot
        }
        if let request = snapshot.request {
            try validate(request, networkID: networkID, nodeID: nodeID)
        }
        guard (snapshot.request != nil || snapshot.response == nil),
              (snapshot.response != nil || snapshot.confirmation == nil),
              (snapshot.request != nil || snapshot.baseline == nil) else { throw Error.invalidSnapshot }
        return Self(fileURL: fileURL, networkID: networkID, nodeID: nodeID,
                    request: snapshot.request, response: snapshot.response, confirmation: snapshot.confirmation,
                    baseline: snapshot.baseline, checkpointReadOnly: checkpoint != nil)
    }

    func pending() -> CredentialRenewalRequest? { request }

    /// Retain the verified pre-install trust as recovery evidence. This is not
    /// a substitute for checking the latest revocations before each write.
    func stageBaseline(_ proposed: CredentialRenewalPublishedTrust, trustedAuthorityPublicKey: Data,
                       now: Date) throws {
        guard let request else { throw Error.conflictingRequest }
        try Self.verifyBaseline(proposed, request: request, trustedAuthorityPublicKey: trustedAuthorityPublicKey, now: now)
        if let baseline {
            guard baseline == proposed else { throw Error.conflictingBaseline }
            return
        }
        try persist(request: request, response: response, confirmation: confirmation, baseline: proposed)
        baseline = proposed
    }

    func verifiedBaseline(trustedAuthorityPublicKey: Data, now: Date) throws -> CredentialRenewalPublishedTrust? {
        guard let request, let baseline else { return nil }
        let hasConfirmedResponse: Bool
        if let response, let confirmation {
            _ = try response.verify(for: request, trustedAuthorityPublicKey: trustedAuthorityPublicKey,
                                    revokedCredentialIDs: [], now: now)
            try confirmation.verify(for: response)
            hasConfirmedResponse = true
        } else {
            hasConfirmedResponse = false
        }
        try Self.verifyBaseline(baseline, request: request, trustedAuthorityPublicKey: trustedAuthorityPublicKey,
                                now: now, allowHistoricalCredential: hasConfirmedResponse)
        return baseline
    }

    private static func verifyBaseline(_ baseline: CredentialRenewalPublishedTrust, request: CredentialRenewalRequest,
                                       trustedAuthorityPublicKey: Data, now: Date,
                                       allowHistoricalCredential: Bool = false) throws {
        let revoked: Set<UUID>
        if allowHistoricalCredential {
            // Historical baseline evidence needs signature integrity; current
            // revocation freshness is checked separately before installation.
            revoked = try RevocationVerifier.verify(baseline.revocations,
                trustedAuthorityPublicKey: trustedAuthorityPublicKey, now: now)
        } else {
            revoked = try LANHandshakeAuthenticator.validatedRevokedCredentialIDs(in: baseline.revocations,
                trustedAuthorityPublicKey: trustedAuthorityPublicKey, now: now)
        }
        try ProfileMembershipVerifier.verify(baseline.membership, networkID: request.credential.claims.networkID,
            environment: request.credential.claims.environment, trustedAuthorityPublicKey: trustedAuthorityPublicKey,
            revokedCredentialIDs: revoked, now: now, allowExpiredRecords: true)
        if allowHistoricalCredential {
            let credential = request.credential
            let issued = Date(timeIntervalSince1970: TimeInterval(credential.claims.issuedAtMilliseconds) / 1_000)
            try CredentialVerifier.verify(credential, trustedAuthorityPublicKey: trustedAuthorityPublicKey,
                networkID: credential.claims.networkID, environment: credential.claims.environment,
                revokedCredentialIDs: revoked, now: issued, allowedClockSkew: 0)
            guard baseline.membership.claims.records.contains(where: {
                $0.credential == credential && $0.certificatePublicKey == credential.claims.nodePublicKey
            }) else { throw RenewalCandidateVerifier.Error.notCurrentMember }
        } else {
            try RenewalCandidateVerifier.verify(request.credential, membership: baseline.membership,
                trustedAuthorityPublicKey: trustedAuthorityPublicKey, networkID: request.credential.claims.networkID,
                environment: request.credential.claims.environment, revokedCredentialIDs: revoked, now: now)
        }
    }

    func stage(_ proposed: CredentialRenewalRequest) throws {
        try Self.validate(proposed, networkID: networkID, nodeID: nodeID)
        if let request {
            guard request == proposed else { throw Error.conflictingRequest }
            return
        }
        try persist(request: proposed, response: nil, confirmation: nil, baseline: nil)
        request = proposed
    }

    func stageResponse(_ proposed: CredentialRenewalResponse, trustedAuthorityPublicKey: Data,
                       revokedCredentialIDs: Set<UUID>, now: Date) throws {
        guard let request else { throw Error.conflictingRequest }
        _ = try proposed.verify(for: request, trustedAuthorityPublicKey: trustedAuthorityPublicKey,
                                revokedCredentialIDs: revokedCredentialIDs, now: now)
        if let response {
            guard response == proposed else { throw Error.conflictingResponse }
            return
        }
        try persist(request: request, response: proposed, confirmation: nil, baseline: baseline)
        response = proposed
    }

    /// Reverify after reopening or changes to revocation state, before installation.
    func verifiedReplacement(trustedAuthorityPublicKey: Data, revokedCredentialIDs: Set<UUID>,
                             now: Date) throws -> NodeCredential? {
        guard let request, let response else { return nil }
        return try response.verify(for: request, trustedAuthorityPublicKey: trustedAuthorityPublicKey,
                                   revokedCredentialIDs: revokedCredentialIDs, now: now)
    }

    /// Call only after the verified response is durable and recoverable.
    func stageConfirmation(_ proposed: CredentialRenewalConfirmation) throws {
        guard let request, let response else { throw Error.missingResponse }
        try proposed.verify(for: response)
        if let confirmation {
            guard confirmation == proposed else { throw Error.conflictingConfirmation }
            return
        }
        try persist(request: request, response: response, confirmation: proposed, baseline: baseline)
        confirmation = proposed
    }

    /// Recheck the stored response and confirmation against current trust before sending.
    func verifiedConfirmation(trustedAuthorityPublicKey: Data, revokedCredentialIDs: Set<UUID>,
                              now: Date) throws -> CredentialRenewalConfirmation? {
        guard let request, let response, let confirmation else { return nil }
        _ = try response.verify(for: request, trustedAuthorityPublicKey: trustedAuthorityPublicKey,
                                revokedCredentialIDs: revokedCredentialIDs, now: now)
        try confirmation.verify(for: response)
        return confirmation
    }

    /// Call only after the authority has durably acknowledged the confirmation.
    func finish(_ completed: CredentialRenewalRequest) throws {
        guard let request else { return }
        guard request == completed else { throw Error.conflictingRequest }
        guard response != nil else { throw Error.missingResponse }
        guard confirmation != nil else { throw Error.missingConfirmation }
        try persist(request: nil, response: nil, confirmation: nil, baseline: nil)
        self.request = nil
        response = nil
        confirmation = nil
        baseline = nil
    }

    private static func validate(_ request: CredentialRenewalRequest, networkID: NetworkID, nodeID: NodeID) throws {
        guard request.credential.claims.networkID == networkID,
              request.credential.claims.nodeID == nodeID else { throw Error.wrongProfile }
        try request.verifyProof()
    }

    private func persist(request: CredentialRenewalRequest?, response: CredentialRenewalResponse?,
                         confirmation: CredentialRenewalConfirmation?, baseline: CredentialRenewalPublishedTrust?) throws {
        guard !checkpointReadOnly else { throw Error.checkpointReadOnly }
        let data = try ProfileMembershipAuthority.canonicalEncoder().encode(
            Snapshot(version: 1, request: request, response: response, confirmation: confirmation, baseline: baseline)
        )
        guard data.count <= Self.maximumBytes else { throw Error.tooLarge }
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: fileURL, options: .atomic)
    }
}

/// Signed response building block. Installation additionally requires current
/// signed membership, revocation evidence, and durable transaction handling.
struct CredentialRenewalResponse: Codable, Equatable, Sendable {
    private struct Claims: Codable, Equatable, Sendable {
        let version: Int
        let request: CredentialRenewalRequest
        let replacement: NodeCredential
    }

    enum Error: Swift.Error, Equatable {
        case unsupportedVersion
        case requestMismatch
        case replacementMismatch
        case invalidSignature
    }

    private let claims: Claims
    private let signature: Data

    var replacement: NodeCredential { claims.replacement }

    static func signed(request: CredentialRenewalRequest, replacement: NodeCredential,
                       authority: CredentialAuthority) throws -> Self {
        let claims = Claims(version: 1, request: request, replacement: replacement)
        let key = try P256.Signing.PrivateKey(rawRepresentation: authority.privateKeyRepresentation)
        return Self(claims: claims, signature: try key.signature(for: transcript(claims)).derRepresentation)
    }

    func verify(for request: CredentialRenewalRequest, trustedAuthorityPublicKey: Data,
                revokedCredentialIDs: Set<UUID>, now: Date) throws -> NodeCredential {
        guard claims.version == 1 else { throw Error.unsupportedVersion }
        guard claims.request == request else { throw Error.requestMismatch }
        try request.verifyProof()
        guard signature.count <= 80,
              let key = try? P256.Signing.PublicKey(x963Representation: trustedAuthorityPublicKey),
              let signature = try? P256.Signing.ECDSASignature(derRepresentation: signature),
              key.isValidSignature(signature, for: try Self.transcript(claims)) else {
            throw Error.invalidSignature
        }
        let old = request.credential.claims
        let replacement = claims.replacement
        let new = replacement.claims
        guard new.nodeID == old.nodeID, new.nodePublicKey == old.nodePublicKey,
              new.networkID == old.networkID, new.environment == old.environment,
              new.issuerID == old.issuerID, new.serviceScopes == old.serviceScopes,
              new.credentialID != old.credentialID,
              new.expiresAtMilliseconds > old.expiresAtMilliseconds else {
            throw Error.replacementMismatch
        }
        try CredentialVerifier.verify(replacement, trustedAuthorityPublicKey: trustedAuthorityPublicKey,
            networkID: old.networkID, environment: old.environment,
            revokedCredentialIDs: revokedCredentialIDs, now: now, allowedClockSkew: 0)
        return replacement
    }

    private static func transcript(_ claims: Claims) throws -> Data {
        Data("BeakrNet credential renewal response v1\0".utf8)
            + (try ProfileMembershipAuthority.canonicalEncoder().encode(claims))
    }
}

/// Validates an activated replacement against authenticated trust state before
/// an installer may commit it. The caller must supply its last durable snapshots.
enum CredentialRenewalInstallationVerifier {
    enum Error: Swift.Error, Equatable {
        case membershipRollback
        case revocationRollback
    }

    static func verify(response: CredentialRenewalResponse, request: CredentialRenewalRequest,
                       membership: ProfileMembershipSnapshot, revocations: CredentialRevocationSnapshot,
                       previousMembership: ProfileMembershipSnapshot, previousRevocations: CredentialRevocationSnapshot,
                       trustedAuthorityPublicKey: Data, now: Date) throws -> NodeCredential {
        let networkID = request.credential.claims.networkID
        let environment = request.credential.claims.environment
        let previousRevoked = try RevocationVerifier.verify(previousRevocations,
            trustedAuthorityPublicKey: trustedAuthorityPublicKey, now: now)
        try ProfileMembershipVerifier.verify(previousMembership, networkID: networkID, environment: environment,
            trustedAuthorityPublicKey: trustedAuthorityPublicKey, revokedCredentialIDs: previousRevoked,
            now: now, allowExpiredRecords: true)
        let revoked = try LANHandshakeAuthenticator.validatedRevokedCredentialIDs(in: revocations,
            trustedAuthorityPublicKey: trustedAuthorityPublicKey, now: now)
        guard !revoked.contains(request.credential.claims.credentialID) else {
            throw CredentialVerificationError.revoked
        }
        let oldTime = previousRevocations.claims.generatedAtMilliseconds
        let newTime = revocations.claims.generatedAtMilliseconds
        guard newTime >= oldTime, previousRevoked.isSubset(of: revoked),
              newTime != oldTime || revocations == previousRevocations else { throw Error.revocationRollback }
        let oldGeneration = previousMembership.claims.generation
        let newGeneration = membership.claims.generation
        guard newGeneration >= oldGeneration,
              newGeneration != oldGeneration || membership == previousMembership else { throw Error.membershipRollback }
        let replacement = try response.verify(for: request, trustedAuthorityPublicKey: trustedAuthorityPublicKey,
                                              revokedCredentialIDs: revoked, now: now)
        try RenewalCandidateVerifier.verify(replacement, membership: membership,
            trustedAuthorityPublicKey: trustedAuthorityPublicKey, networkID: networkID,
            environment: environment, revokedCredentialIDs: revoked, now: now)
        return replacement
    }
}

/// Transport and installer are deliberately injectable; no production endpoint
/// or application storage adapter is connected to this coordinator yet.
protocol CredentialRenewalTransport: Sendable {
    func request(_ request: CredentialRenewalRequest, now: Date) async throws -> CredentialRenewalResponse
    func confirm(_ request: CredentialRenewalRequest, confirmation: CredentialRenewalConfirmation,
                 now: Date) async throws -> CredentialRenewalPublishedTrust
}

protocol CredentialRenewalInstalling: Sendable {
    func currentTrust() async throws -> CredentialRenewalPublishedTrust
    /// Atomically or recoverably install all three values. Reject a changed
    /// baseline, recheck credential validity and trust freshness at commit, and
    /// support replay after an interrupted or ambiguous commit.
    func install(_ credential: NodeCredential, trust: CredentialRenewalPublishedTrust,
                 replacing baseline: CredentialRenewalPublishedTrust, request: CredentialRenewalRequest,
                 response: CredentialRenewalResponse, authorityPublicKey: Data,
                 now: @Sendable () -> Date) async throws
}

/// Must authenticate, enforce monotonic revocations and safely persist current
/// trust under exclusive ownership before return.
/// A caller must reread and revalidate it; no production adapter is connected.
protocol CredentialRenewalTrustRefreshing: Sendable {
    func refresh() async throws
}

actor CredentialRenewalRecoveryCoordinator {
    enum Error: Swift.Error, Equatable { case busy, requestMissing }

    private let store: PendingCredentialRenewalStore
    private let identity: NodeIdentity
    private let authorityPublicKey: Data
    private let transport: any CredentialRenewalTransport
    private let installer: any CredentialRenewalInstalling
    private let trustRefresher: (any CredentialRenewalTrustRefreshing)?
    private var running = false

    init(store: PendingCredentialRenewalStore, identity: NodeIdentity, authorityPublicKey: Data,
         transport: any CredentialRenewalTransport, installer: any CredentialRenewalInstalling,
         trustRefresher: (any CredentialRenewalTrustRefreshing)? = nil) {
        self.store = store
        self.identity = identity
        self.authorityPublicKey = authorityPublicKey
        self.transport = transport
        self.installer = installer
        self.trustRefresher = trustRefresher
    }

    func resume(now: @Sendable () -> Date = Date.init) async throws {
        guard !running else { throw Error.busy }
        running = true
        defer { running = false }
        try Task.checkCancellation()
        guard let request = await store.pending() else { throw Error.requestMissing }
        var currentTrust = try await installer.currentTrust()
        try Task.checkCancellation()
        let revoked: Set<UUID>
        do {
            revoked = try LANHandshakeAuthenticator.validatedRevokedCredentialIDs(in: currentTrust.revocations,
                trustedAuthorityPublicKey: authorityPublicKey, now: now())
        } catch LANHandshakeError.staleRevocationSnapshot {
            guard let trustRefresher else { throw LANHandshakeError.staleRevocationSnapshot }
            try await trustRefresher.refresh()
            try Task.checkCancellation()
            currentTrust = try await installer.currentTrust()
            revoked = try LANHandshakeAuthenticator.validatedRevokedCredentialIDs(in: currentTrust.revocations,
                trustedAuthorityPublicKey: authorityPublicKey, now: now())
        }
        try ProfileMembershipVerifier.verify(currentTrust.membership, networkID: request.credential.claims.networkID,
            environment: request.credential.claims.environment, trustedAuthorityPublicKey: authorityPublicKey,
            revokedCredentialIDs: revoked, now: now(), allowExpiredRecords: true)
        guard !revoked.contains(request.credential.claims.credentialID) else {
            throw CredentialVerificationError.revoked
        }
        let baseline: CredentialRenewalPublishedTrust
        if let retained = try await store.verifiedBaseline(trustedAuthorityPublicKey: authorityPublicKey, now: now()) {
            baseline = retained
        } else {
            try await store.stageBaseline(currentTrust, trustedAuthorityPublicKey: authorityPublicKey, now: now())
            baseline = currentTrust
        }
        let response = try await transport.request(request, now: now())
        try Task.checkCancellation()
        try await store.stageResponse(response, trustedAuthorityPublicKey: authorityPublicKey,
                                      revokedCredentialIDs: revoked, now: now())
        try Task.checkCancellation()
        let confirmation: CredentialRenewalConfirmation
        if let existing = try await store.verifiedConfirmation(trustedAuthorityPublicKey: authorityPublicKey,
                                                                revokedCredentialIDs: revoked, now: now()) {
            confirmation = existing
        } else {
            confirmation = try CredentialRenewalConfirmation.signed(response: response, identity: identity)
            try await store.stageConfirmation(confirmation)
        }
        try Task.checkCancellation()
        let published = try await transport.confirm(request, confirmation: confirmation, now: now())
        try Task.checkCancellation()
        let replacement = try CredentialRenewalInstallationVerifier.verify(response: response, request: request,
            membership: published.membership, revocations: published.revocations,
            previousMembership: baseline.membership, previousRevocations: baseline.revocations,
            trustedAuthorityPublicKey: authorityPublicKey, now: now())
        _ = try CredentialRenewalInstallationVerifier.verify(response: response, request: request,
            membership: published.membership, revocations: published.revocations,
            previousMembership: currentTrust.membership, previousRevocations: currentTrust.revocations,
            trustedAuthorityPublicKey: authorityPublicKey, now: now())
        try await installer.install(replacement, trust: published, replacing: baseline, request: request,
                                    response: response, authorityPublicKey: authorityPublicKey, now: now)
        try Task.checkCancellation()
        try await store.finish(request)
    }
}

/// Unconnected entry point: every access to this profile's mutable trust state
/// must cooperate with the same stable lease for this boundary to be effective.
enum CredentialRenewalExclusiveRecovery {
    static func resume(lockRoot: URL, profileID: NetworkProfileID, pendingURL: URL,
                       networkID: NetworkID, identity: NodeIdentity, authorityPublicKey: Data,
                       transport: any CredentialRenewalTransport, installer: any CredentialRenewalInstalling,
                       trustRefresher: (any CredentialRenewalTrustRefreshing)? = nil,
                       now: @escaping @Sendable () -> Date = Date.init) async throws {
        try await CredentialTrustMutationLease.withAsyncLease(lockRoot: lockRoot, profileID: profileID) {
            let store = try PendingCredentialRenewalStore.open(fileURL: pendingURL,
                                                               networkID: networkID, nodeID: identity.nodeID)
            let coordinator = CredentialRenewalRecoveryCoordinator(store: store, identity: identity,
                authorityPublicKey: authorityPublicKey, transport: transport, installer: installer,
                trustRefresher: trustRefresher)
            try await coordinator.resume(now: now)
        }
    }
}

/// Device acknowledgment of one exact response. This proves possession of the
/// node key; durable installation must be established by the device separately.
struct CredentialRenewalConfirmation: Codable, Equatable, Sendable {
    private struct Claims: Codable, Equatable, Sendable {
        let version: Int
        let response: CredentialRenewalResponse
    }

    enum Error: Swift.Error, Equatable {
        case identityMismatch
        case unsupportedVersion
        case responseMismatch
        case invalidSignature
    }

    private let claims: Claims
    private let signature: Data

    static func signed(response: CredentialRenewalResponse, identity: NodeIdentity) throws -> Self {
        let credential = response.replacement.claims
        guard credential.nodeID == identity.nodeID,
              credential.nodePublicKey == identity.publicKeyRepresentation else { throw Error.identityMismatch }
        let claims = Claims(version: 1, response: response)
        return Self(claims: claims, signature: try identity.signature(
            forCertificateEnrollmentTranscript: transcript(claims)
        ))
    }

    func verify(for response: CredentialRenewalResponse) throws {
        guard claims.version == 1 else { throw Error.unsupportedVersion }
        guard claims.response == response else { throw Error.responseMismatch }
        let credential = response.replacement.claims
        guard signature.count <= 80,
              NodeIdentity.nodeID(forPublicKeyRepresentation: credential.nodePublicKey) == credential.nodeID,
              let key = try? P256.Signing.PublicKey(x963Representation: credential.nodePublicKey),
              let signature = try? P256.Signing.ECDSASignature(derRepresentation: signature),
              key.isValidSignature(signature, for: try Self.transcript(claims)) else {
            throw Error.invalidSignature
        }
    }

    private static func transcript(_ claims: Claims) throws -> Data {
        Data("BeakrNet credential renewal confirmation v1\0".utf8)
            + (try ProfileMembershipAuthority.canonicalEncoder().encode(claims))
    }
}

/// Checks a candidate against authority-owned membership and revocation evidence.
/// This is only one renewal admission step: the caller must authenticate proof
/// of possession and serialize this check with revocation and issuance.
enum RenewalCandidateVerifier {
    enum Error: Swift.Error, Equatable {
        case notCurrentMember
    }

    static func verify(
        _ credential: NodeCredential,
        membership: ProfileMembershipSnapshot,
        trustedAuthorityPublicKey: Data,
        networkID: NetworkID,
        environment: String,
        revokedCredentialIDs: Set<UUID>,
        now: Date
    ) throws {
        // Renewal must stop at the authority's expiry instant, without the
        // clock-skew grace used by ordinary connection authentication.
        try CredentialVerifier.verify(
            credential,
            trustedAuthorityPublicKey: trustedAuthorityPublicKey,
            networkID: networkID,
            environment: environment,
            revokedCredentialIDs: revokedCredentialIDs,
            now: now,
            allowedClockSkew: 0
        )
        try ProfileMembershipVerifier.verify(
            membership,
            networkID: networkID,
            environment: environment,
            trustedAuthorityPublicKey: trustedAuthorityPublicKey,
            revokedCredentialIDs: revokedCredentialIDs,
            now: now,
            allowExpiredRecords: true
        )
        guard membership.claims.records.contains(where: {
            $0.credential == credential && $0.certificatePublicKey == credential.claims.nodePublicKey
        }) else {
            throw Error.notCurrentMember
        }
    }
}

public enum ProfileMembershipVerifier {
    public static func verify(
        _ snapshot: ProfileMembershipSnapshot,
        networkID: NetworkID,
        environment: String,
        trustedAuthorityPublicKey: Data,
        revokedCredentialIDs: Set<UUID>,
        maximumRecords: Int = 1_024,
        now: Date = Date(),
        allowedClockSkew: TimeInterval = 60,
        allowExpiredRecords: Bool = false
    ) throws {
        let claims = snapshot.claims
        guard claims.version == ProfileMembershipClaims.currentVersion else {
            throw ProfileMembershipVerificationError.unsupportedVersion
        }
        guard claims.networkID == networkID else {
            throw ProfileMembershipVerificationError.wrongNetwork
        }
        guard !claims.networkDisplayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              claims.networkDisplayName.utf8.count <= NetworkProfile.maximumDisplayNameBytes else {
            throw ProfileMembershipVerificationError.invalidNetworkDisplayName
        }
        guard claims.records.count <= maximumRecords else {
            throw ProfileMembershipVerificationError.capacityExceeded
        }
        let nowMilliseconds = Int64((now.timeIntervalSince1970 * 1_000).rounded(.down))
        guard claims.generatedAtMilliseconds <= nowMilliseconds + Int64(allowedClockSkew * 1_000) else {
            throw ProfileMembershipVerificationError.generatedInFuture
        }
        let nodeIDs = claims.records.map { $0.credential.claims.nodeID }
        let credentialIDs = claims.records.map { $0.credential.claims.credentialID }
        let certificateKeys = claims.records.map(\.certificatePublicKey)
        let sessionIDs = claims.records.map(\.sessionID)
        guard Set(nodeIDs).count == nodeIDs.count else {
            throw ProfileMembershipVerificationError.duplicateNode
        }
        guard Set(credentialIDs).count == credentialIDs.count else {
            throw ProfileMembershipVerificationError.duplicateCredential
        }
        guard Set(certificateKeys).count == certificateKeys.count else {
            throw ProfileMembershipVerificationError.duplicateCertificateKey
        }
        guard Set(sessionIDs).count == sessionIDs.count else {
            throw ProfileMembershipVerificationError.duplicateSession
        }
        for record in claims.records {
            let credential = record.credential
            guard record.certificatePublicKey == credential.claims.nodePublicKey else {
                throw ProfileMembershipVerificationError.certificateCredentialMismatch
            }
            do {
                try CredentialVerifier.verify(
                    credential,
                    trustedAuthorityPublicKey: trustedAuthorityPublicKey,
                    networkID: networkID,
                    environment: environment,
                    revokedCredentialIDs: revokedCredentialIDs,
                    now: now,
                    allowedClockSkew: allowedClockSkew
                )
            } catch CredentialVerificationError.expired where allowExpiredRecords {
                // Retain signed historical membership without treating it as current authorization.
                // Verify again within its validity window so signature and scope checks still run.
                let lastValidInstant = Date(timeIntervalSince1970: Double(credential.claims.expiresAtMilliseconds - 1) / 1_000)
                try CredentialVerifier.verify(
                    credential,
                    trustedAuthorityPublicKey: trustedAuthorityPublicKey,
                    networkID: networkID,
                    environment: environment,
                    revokedCredentialIDs: revokedCredentialIDs,
                    now: lastValidInstant,
                    allowedClockSkew: 0
                )
            }
        }
        guard let key = try? P256.Signing.PublicKey(x963Representation: trustedAuthorityPublicKey),
              let signature = try? P256.Signing.ECDSASignature(
                derRepresentation: snapshot.authoritySignature
              ),
              key.isValidSignature(signature, for: try ProfileMembershipAuthority.transcript(claims))
        else {
            throw ProfileMembershipVerificationError.invalidSignature
        }
    }
}
