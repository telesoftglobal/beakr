import Foundation
import Security
import BeakrNetCore
import BeakrNetSecurity

/// Unconnected comparison for already authenticated response metadata.
/// This does not verify the certificate chain or its authority signature.
enum CertificateRenewalLeafValidity {
    enum Failure: Error, Equatable {
        case malformedCertificate, invalidValidity, inconsistentResponse, keyMismatch, untrustedChain
    }

    /// Verify a single response against the expected request and independently
    /// configured TLS anchor before any certificate installation is attempted.
    static func verifyForInstallation(response: CertificateEnrollmentResponse,
                                      request: CertificateEnrollmentRequest,
                                      authorityPublicKey: Data, anchorDER: Data, now: Date) throws -> Date {
        let effectiveExpiry = try verifyAuthenticated(response: response, request: request,
            authorityPublicKey: authorityPublicKey, now: now)
        try verifyChain(response: response, anchorDER: anchorDER, now: now)
        return effectiveExpiry
    }

    /// The trust anchor for TLS chain verification is a separate requirement.
    static func verifyAuthenticated(response: CertificateEnrollmentResponse, request: CertificateEnrollmentRequest,
                                    authorityPublicKey: Data, now: Date) throws -> Date {
        try CertificateEnrollmentResponseVerifier.verify(response, for: request,
                                                           trustedAuthorityPublicKey: authorityPublicKey)
        guard let leaf = SecCertificateCreateWithData(nil, response.leafCertificateDER as CFData),
              let key = SecCertificateCopyKey(leaf) else { throw Failure.malformedCertificate }
        var error: Unmanaged<CFError>?
        guard let publicKey = SecKeyCopyExternalRepresentation(key, &error) as Data?,
              publicKey == response.nodePublicKey else { throw Failure.keyMismatch }
        return try verify(leafDER: response.leafCertificateDER,
            signedIssuedAt: Date(timeIntervalSince1970: Double(response.issuedAtMilliseconds) / 1_000),
            signedExpiresAt: Date(timeIntervalSince1970: Double(response.expiresAtMilliseconds) / 1_000), now: now)
    }

    /// Experimental only: the caller must supply the independently configured
    /// anchor, not an anchor selected from the response's certificate chain.
    static func verifyChain(response: CertificateEnrollmentResponse, anchorDER: Data, now: Date) throws {
        guard let leaf = SecCertificateCreateWithData(nil, response.leafCertificateDER as CFData),
              let anchor = SecCertificateCreateWithData(nil, anchorDER as CFData) else {
            throw Failure.malformedCertificate
        }
        let intermediates = try response.certificateChainDER.map { bytes in
            guard let certificate = SecCertificateCreateWithData(nil, bytes as CFData) else {
                throw Failure.malformedCertificate
            }
            return certificate
        }
        for isServer in [true, false] {
            var trust: SecTrust?
            guard SecTrustCreateWithCertificates(([leaf] + intermediates) as CFArray,
                                                 SecPolicyCreateSSL(isServer, nil), &trust) == errSecSuccess,
                  let trust,
                  SecTrustSetAnchorCertificates(trust, [anchor] as CFArray) == errSecSuccess,
                  SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
                  SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
                  SecTrustSetVerifyDate(trust, now as CFDate) == errSecSuccess,
                  SecTrustEvaluateWithError(trust, nil) else { throw Failure.untrustedChain }
        }
    }

    @discardableResult
    static func verify(leafDER: Data, signedIssuedAt: Date, signedExpiresAt: Date,
                       now: Date, issuanceTolerance: TimeInterval = 60) throws -> Date {
        guard issuanceTolerance.isFinite, issuanceTolerance >= 0,
              let leaf = SecCertificateCreateWithData(nil, leafDER as CFData),
              let notBefore = SecCertificateCopyNotValidBeforeDate(leaf) as Date?,
              let notAfter = SecCertificateCopyNotValidAfterDate(leaf) as Date? else {
            throw Failure.malformedCertificate
        }
        guard notBefore <= now, now < notAfter, signedIssuedAt <= now.addingTimeInterval(60),
              signedIssuedAt < signedExpiresAt,
              now < signedExpiresAt else { throw Failure.invalidValidity }
        // The issuer can take time to mint the leaf and X.509 timestamps have
        // second precision. Never use the signed expiry beyond the leaf expiry.
        guard signedIssuedAt >= notBefore.addingTimeInterval(-issuanceTolerance),
              signedIssuedAt < notAfter, signedExpiresAt < notAfter.addingTimeInterval(1) else {
            throw Failure.inconsistentResponse
        }
        return min(signedExpiresAt, notAfter)
    }
}

public struct CertificateRenewalPolicy: Equatable, Sendable {
    public let renewalFraction: Double
    public let scheduleJitterFraction: Double
    public let initialRetryDelay: TimeInterval
    public let maximumRetryDelay: TimeInterval
    public let retryJitterFraction: Double
    public let expirySafetyMargin: TimeInterval

    public init(
        renewalFraction: Double = 2.0 / 3.0,
        scheduleJitterFraction: Double = 0.05,
        initialRetryDelay: TimeInterval = 30,
        maximumRetryDelay: TimeInterval = 3_600,
        retryJitterFraction: Double = 0.2,
        expirySafetyMargin: TimeInterval = 300
    ) throws {
        guard renewalFraction.isFinite, renewalFraction > 0, renewalFraction < 1,
              scheduleJitterFraction.isFinite, scheduleJitterFraction >= 0, scheduleJitterFraction < 0.5,
              initialRetryDelay.isFinite, initialRetryDelay > 0,
              maximumRetryDelay.isFinite, maximumRetryDelay >= initialRetryDelay,
              retryJitterFraction.isFinite, retryJitterFraction >= 0, retryJitterFraction < 1,
              expirySafetyMargin.isFinite, expirySafetyMargin >= 0 else {
            throw CertificateRenewalError.invalidPolicy
        }
        self.renewalFraction = renewalFraction
        self.scheduleJitterFraction = scheduleJitterFraction
        self.initialRetryDelay = initialRetryDelay
        self.maximumRetryDelay = maximumRetryDelay
        self.retryJitterFraction = retryJitterFraction
        self.expirySafetyMargin = expirySafetyMargin
    }

    public func scheduledRenewalDate(
        for response: CertificateEnrollmentResponse,
        jitterUnit: Double
    ) -> Date {
        let issued = date(milliseconds: response.issuedAtMilliseconds)
        let expires = date(milliseconds: response.expiresAtMilliseconds)
        let validity = max(0, expires.timeIntervalSince(issued))
        let boundedJitter = min(1, max(-1, jitterUnit))
        let baseOffset = validity * renewalFraction
        let jitter = validity * scheduleJitterFraction * boundedJitter
        let latest = max(issued, expires.addingTimeInterval(-expirySafetyMargin))
        return min(max(issued, issued.addingTimeInterval(baseOffset + jitter)), latest)
    }

    public func retryDate(
        after failureCount: Int,
        now: Date,
        expiresAt: Date,
        jitterUnit: Double
    ) -> Date {
        let exponent = min(max(1, failureCount) - 1, 30)
        let base = min(maximumRetryDelay, initialRetryDelay * pow(2, Double(exponent)))
        let boundedJitter = min(1, max(-1, jitterUnit))
        let delay = max(0, base * (1 + retryJitterFraction * boundedJitter))
        let latest = expiresAt.addingTimeInterval(-expirySafetyMargin)
        // Once the safety margin is reached, retain backoff instead of
        // scheduling repeated immediate attempts while the authority is offline.
        guard now < latest else { return now.addingTimeInterval(delay) }
        return min(now.addingTimeInterval(delay), latest)
    }

    private func date(milliseconds: Int64) -> Date {
        Date(timeIntervalSince1970: TimeInterval(milliseconds) / 1_000)
    }
}

public struct CertificateRenewalExchange: Sendable {
    public let request: CertificateEnrollmentRequest
    public let response: CertificateEnrollmentResponse

    public init(request: CertificateEnrollmentRequest, response: CertificateEnrollmentResponse) {
        self.request = request
        self.response = response
    }
}

public protocol CertificateRenewalRequesting: Sendable {
    func renewCertificate() async throws -> CertificateRenewalExchange
}

public protocol CertificateIdentityInstalling: Sendable {
    func install(
        response: CertificateEnrollmentResponse,
        nodeIdentity: NodeIdentity
    ) throws
}

/// Unconnected installation experiment. The caller must coordinate ownership,
/// profile lifetime, and active LAN sessions around the entire operation.
enum VerifiedCertificateRenewalInstallation {
    enum Failure: Error, Equatable { case pendingAccessRenewal }

    /// The reader must reopen durable pending state under this same lease and
    /// fail if its state cannot be established. No app storage is connected.
    static func installExclusivelyAsync(exchange: CertificateRenewalExchange, identity: NodeIdentity,
                                        authorityPublicKey: Data, anchorDER: Data,
                                        lockRoot: URL, profileID: NetworkProfileID,
                                        hasPendingAccessRenewal: @Sendable () async throws -> Bool,
                                        loadCurrentLeaf: @Sendable () throws -> Data,
                                        networkID: NetworkID, environment: String,
                                        loadTrust: @Sendable () throws -> CredentialRenewalPublishedTrust,
                                        installer: any CertificateIdentityInstalling,
                                        now: @escaping @Sendable () -> Date = Date.init) async throws -> Date {
        try await CredentialTrustMutationLease.withAsyncLease(lockRoot: lockRoot, profileID: profileID) {
            guard try await !hasPendingAccessRenewal() else { throw Failure.pendingAccessRenewal }
            try Task.checkCancellation()
            return try install(exchange: exchange, identity: identity, authorityPublicKey: authorityPublicKey,
                anchorDER: anchorDER, loadCurrentLeaf: loadCurrentLeaf, networkID: networkID,
                environment: environment, loadTrust: loadTrust, installer: installer, now: now)
        }
    }

    /// Experimental composition only. All other writers must use the same
    /// stable lease and the pending-state reader must fail on uncertainty.
    static func installExclusively(exchange: CertificateRenewalExchange, identity: NodeIdentity,
                                   authorityPublicKey: Data, anchorDER: Data,
                                   lockRoot: URL, profileID: NetworkProfileID,
                                   hasPendingAccessRenewal: () throws -> Bool,
                                   loadCurrentLeaf: () throws -> Data,
                                   networkID: NetworkID, environment: String,
                                   loadTrust: () throws -> CredentialRenewalPublishedTrust,
                                   installer: any CertificateIdentityInstalling,
                                   now: @Sendable () -> Date = Date.init) throws -> Date {
        try CredentialTrustMutationLease.withLease(lockRoot: lockRoot, profileID: profileID) {
            try Task.checkCancellation()
            guard try !hasPendingAccessRenewal() else { throw Failure.pendingAccessRenewal }
            return try install(exchange: exchange, identity: identity, authorityPublicKey: authorityPublicKey,
                anchorDER: anchorDER, loadCurrentLeaf: loadCurrentLeaf, networkID: networkID,
                environment: environment, loadTrust: loadTrust, installer: installer, now: now)
        }
    }

    static func install(exchange: CertificateRenewalExchange, identity: NodeIdentity,
                        authorityPublicKey: Data, anchorDER: Data, loadCurrentLeaf: () throws -> Data,
                        networkID: NetworkID, environment: String,
                        loadTrust: () throws -> CredentialRenewalPublishedTrust,
                        installer: any CertificateIdentityInstalling,
                        now: @Sendable () -> Date = Date.init) throws -> Date {
        try Task.checkCancellation()
        guard exchange.response.nodeID == identity.nodeID,
              exchange.response.nodePublicKey == identity.publicKeyRepresentation else {
            throw CertificateRenewalError.nodeIdentityMismatch
        }
        let currentLeafDER = try loadCurrentLeaf()
        guard let currentLeaf = SecCertificateCreateWithData(nil, currentLeafDER as CFData),
              let currentKey = SecCertificateCopyKey(currentLeaf),
              let currentExpiry = SecCertificateCopyNotValidAfterDate(currentLeaf) as Date? else {
            throw CertificateRenewalLeafValidity.Failure.malformedCertificate
        }
        var keyError: Unmanaged<CFError>?
        guard let currentPublicKey = SecKeyCopyExternalRepresentation(currentKey, &keyError) as Data?,
              currentPublicKey == identity.publicKeyRepresentation else {
            throw CertificateRenewalLeafValidity.Failure.keyMismatch
        }
        let expiry = try CertificateRenewalLeafValidity.verifyForInstallation(response: exchange.response,
            request: exchange.request, authorityPublicKey: authorityPublicKey, anchorDER: anchorDER, now: now())
        try Task.checkCancellation()
        guard expiry > currentExpiry else { throw CertificateRenewalError.nonAdvancingOrExpiredCertificate }
        let trust = try loadTrust()
        let commitTime = now()
        guard commitTime < expiry else { throw CertificateRenewalLeafValidity.Failure.invalidValidity }
        let revoked = try LANHandshakeAuthenticator.validatedRevokedCredentialIDs(in: trust.revocations,
            trustedAuthorityPublicKey: authorityPublicKey, now: commitTime)
        try RenewalCandidateVerifier.verify(exchange.request.credential, membership: trust.membership,
            trustedAuthorityPublicKey: authorityPublicKey, networkID: networkID, environment: environment,
            revokedCredentialIDs: revoked, now: commitTime)
        try Task.checkCancellation()
        let finalTime = now()
        guard finalTime < expiry else { throw CertificateRenewalLeafValidity.Failure.invalidValidity }
        let finalRevoked = try LANHandshakeAuthenticator.validatedRevokedCredentialIDs(in: trust.revocations,
            trustedAuthorityPublicKey: authorityPublicKey, now: finalTime)
        try RenewalCandidateVerifier.verify(exchange.request.credential, membership: trust.membership,
            trustedAuthorityPublicKey: authorityPublicKey, networkID: networkID, environment: environment,
            revokedCredentialIDs: finalRevoked, now: finalTime)
        try Task.checkCancellation()
        try installer.install(response: exchange.response, nodeIdentity: identity)
        return expiry
    }
}

extension KeychainLANTLSIdentityStore: CertificateIdentityInstalling {
    public func install(
        response: CertificateEnrollmentResponse,
        nodeIdentity: NodeIdentity
    ) throws {
        _ = try install(
            leafCertificateDER: response.leafCertificateDER,
            certificateChainDER: response.certificateChainDER,
            nodeIdentity: nodeIdentity
        )
    }
}

public enum CertificateRenewalOutcome: Equatable, Sendable {
    case installed(expiresAt: Date)
    case retryScheduled(at: Date, failureCount: Int)
    case alreadyInProgress
    case cancelled
}

public actor CertificateRenewalScheduler {
    private let nodeIdentity: NodeIdentity
    private let trustedAuthorityPublicKey: Data
    private let requester: any CertificateRenewalRequesting
    private let installer: any CertificateIdentityInstalling
    private let policy: CertificateRenewalPolicy
    private let clock: @Sendable () -> Date
    private var currentResponse: CertificateEnrollmentResponse
    private var failureCount = 0
    private var retryAt: Date?
    private var inProgress = false

    public init(
        currentResponse: CertificateEnrollmentResponse,
        nodeIdentity: NodeIdentity,
        trustedAuthorityPublicKey: Data,
        requester: any CertificateRenewalRequesting,
        installer: any CertificateIdentityInstalling,
        policy: CertificateRenewalPolicy,
        clock: @escaping @Sendable () -> Date = Date.init
    ) {
        self.currentResponse = currentResponse
        self.nodeIdentity = nodeIdentity
        self.trustedAuthorityPublicKey = trustedAuthorityPublicKey
        self.requester = requester
        self.installer = installer
        self.policy = policy
        self.clock = clock
    }

    public func nextAttemptDate(jitterUnit: Double) -> Date {
        retryAt ?? policy.scheduledRenewalDate(for: currentResponse, jitterUnit: jitterUnit)
    }

    @discardableResult
    public func attemptRenewal(
        now: Date = Date(),
        retryJitterUnit: Double = 0
    ) async -> CertificateRenewalOutcome {
        guard !inProgress else { return .alreadyInProgress }
        guard !Task.isCancelled else { return .cancelled }
        inProgress = true
        defer { inProgress = false }
        do {
            let exchange = try await requester.renewCertificate()
            try Task.checkCancellation()
            try CertificateEnrollmentResponseVerifier.verify(
                exchange.response,
                for: exchange.request,
                trustedAuthorityPublicKey: trustedAuthorityPublicKey
            )
            guard exchange.response.nodeID == nodeIdentity.nodeID,
                  exchange.response.nodePublicKey == nodeIdentity.publicKeyRepresentation else {
                throw CertificateRenewalError.nodeIdentityMismatch
            }
            let validationTime = max(now, clock())
            guard exchange.response.expiresAtMilliseconds > currentResponse.expiresAtMilliseconds,
                  date(milliseconds: exchange.response.expiresAtMilliseconds) > validationTime,
                  date(milliseconds: exchange.response.issuedAtMilliseconds) <= validationTime.addingTimeInterval(60) else {
                throw CertificateRenewalError.nonAdvancingOrExpiredCertificate
            }
            try Task.checkCancellation()
            try installer.install(response: exchange.response, nodeIdentity: nodeIdentity)
            currentResponse = exchange.response
            failureCount = 0
            retryAt = nil
            return .installed(expiresAt: date(milliseconds: exchange.response.expiresAtMilliseconds))
        } catch is CancellationError {
            return .cancelled
        } catch {
            if Task.isCancelled { return .cancelled }
            failureCount += 1
            let expiry = date(milliseconds: currentResponse.expiresAtMilliseconds)
            let scheduled = policy.retryDate(
                after: failureCount,
                now: max(now, clock()),
                expiresAt: expiry,
                jitterUnit: retryJitterUnit
            )
            retryAt = scheduled
            return .retryScheduled(at: scheduled, failureCount: failureCount)
        }
    }

    public func activeResponse() -> CertificateEnrollmentResponse {
        currentResponse
    }

    private func date(milliseconds: Int64) -> Date {
        Date(timeIntervalSince1970: TimeInterval(milliseconds) / 1_000)
    }
}

public enum CertificateRenewalError: Error, Equatable, Sendable {
    case invalidPolicy
    case nodeIdentityMismatch
    case nonAdvancingOrExpiredCertificate
}
