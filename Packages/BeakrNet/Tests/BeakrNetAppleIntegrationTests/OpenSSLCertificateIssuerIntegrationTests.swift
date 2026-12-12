#if os(macOS)
import Foundation
import CryptoKit
import Security
import Testing
@testable import BeakrNetAuthority
import BeakrNetCore
import BeakrNetSecurity

@Suite(
    "OpenSSL development certificate issuer integration",
    .enabled(if: ProcessInfo.processInfo.environment["BEAKRNET_RUN_CERTIFICATE_ISSUER_INTEGRATION"] == "1"),
    .serialized
)
struct OpenSSLCertificateIssuerIntegrationTests {
    @Test("A real CA issues a verifiable certificate bound to the node key")
    func issueAndVerify() async throws {
        let openssl = try opensslURL()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("beakrnet-openssl-issuer-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: directory) }

        let authorityKey = directory.appendingPathComponent("authority-key.pem")
        let authorityCertificate = directory.appendingPathComponent("authority-cert.pem")
        try run(openssl, [
            "req", "-x509", "-newkey", "ec",
            "-pkeyopt", "ec_paramgen_curve:P-256",
            "-nodes", "-sha256", "-days", "2",
            "-subj", "/CN=BeakrNet Issuer Integration CA",
            "-keyout", authorityKey.path,
            "-out", authorityCertificate.path
        ])

        let identity = NodeIdentity()
        let issuer = OpenSSLDevelopmentCertificateIssuer(
            executableURL: openssl,
            authorityCertificateURL: authorityCertificate,
            authorityPrivateKeyURL: authorityKey
        )
        let material = try await issuer.issueCertificate(
            nodeID: identity.nodeID,
            nodePublicKey: identity.publicKeyRepresentation,
            certificateSigningRequestDER: try identity.certificateSigningRequest(
                commonName: "BeakrNet Node \(identity.nodeID.rawValue.uuidString.lowercased())"
            ),
            validity: 86_400,
            now: Date()
        )

        #expect(material.certificateChainDER.count == 1)
        let certificate = try #require(SecCertificateCreateWithData(nil, material.leafCertificateDER as CFData))
        let notBefore = try #require(SecCertificateCopyNotValidBeforeDate(certificate) as Date?)
        let notAfter = try #require(SecCertificateCopyNotValidAfterDate(certificate) as Date?)
        let validationTime = Date()
        try CertificateRenewalLeafValidity.verify(leafDER: material.leafCertificateDER,
            signedIssuedAt: notBefore, signedExpiresAt: notAfter, now: validationTime)
        #expect(throws: CertificateRenewalLeafValidity.Failure.inconsistentResponse) {
            try CertificateRenewalLeafValidity.verify(leafDER: material.leafCertificateDER,
                signedIssuedAt: notBefore, signedExpiresAt: notAfter.addingTimeInterval(2), now: validationTime)
        }
        #expect(throws: CertificateRenewalLeafValidity.Failure.invalidValidity) {
            try CertificateRenewalLeafValidity.verify(leafDER: material.leafCertificateDER,
                signedIssuedAt: notBefore, signedExpiresAt: notAfter, now: notAfter)
        }
        #expect(throws: CertificateRenewalLeafValidity.Failure.invalidValidity) {
            try CertificateRenewalLeafValidity.verify(leafDER: material.leafCertificateDER,
                signedIssuedAt: validationTime.addingTimeInterval(61), signedExpiresAt: notAfter, now: validationTime)
        }
        #expect(throws: CertificateRenewalLeafValidity.Failure.malformedCertificate) {
            try CertificateRenewalLeafValidity.verify(leafDER: Data("invalid".utf8),
                signedIssuedAt: notBefore, signedExpiresAt: notAfter, now: validationTime)
        }
        let signingAuthority = CredentialAuthority()
        let network = NetworkID()
        let serviceTime = Date()
        let credential = try signingAuthority.issue(nodeID: identity.nodeID,
            nodePublicKey: identity.publicKeyRepresentation, networkID: network, environment: "test",
            validity: 3_600, serviceScopes: ["lan"], now: serviceTime)
        let milliseconds = Int64(serviceTime.timeIntervalSince1970 * 1_000)
        let service = CertificateEnrollmentService(validator: CertificateEnrollmentValidator(
            trustedAuthorityPublicKey: signingAuthority.publicKeyRepresentation, networkID: network, environment: "test"),
            authority: signingAuthority, issuer: issuer)
        let endpoint = CertificateEnrollmentHTTPEndpoint(challenges: try CertificateEnrollmentChallengeService(
            authorityID: signingAuthority.authorityID, environment: "test"), enrollment: service, now: { serviceTime })
        let client = try CertificateEnrollmentNetworkClient(transport: FixtureEnrollmentLoopback(endpoint: endpoint),
            identity: identity, credential: credential, environment: "test", requestedValidity: 172_800)
        let exchange = try await client.renewCertificate()
        let request = exchange.request
        let response = exchange.response
        try CertificateEnrollmentResponseVerifier.verify(response, for: request,
            trustedAuthorityPublicKey: signingAuthority.publicKeyRepresentation)
        let anchor = try #require(material.certificateChainDER.first)
        let effectiveExpiry = try CertificateRenewalLeafValidity.verifyForInstallation(response: response,
            request: request, authorityPublicKey: signingAuthority.publicKeyRepresentation, anchorDER: anchor, now: Date())
        let issuedLeaf = try #require(SecCertificateCreateWithData(nil, response.leafCertificateDER as CFData))
        let leafExpiry = try #require(SecCertificateCopyNotValidAfterDate(issuedLeaf) as Date?)
        #expect(effectiveExpiry <= leafExpiry)
        #expect(throws: CertificateEnrollmentResponseError.wrongIssuer) {
            try CertificateRenewalLeafValidity.verifyForInstallation(response: response, request: request,
                authorityPublicKey: CredentialAuthority().publicKeyRepresentation, anchorDER: anchor, now: Date())
        }
        let otherIdentity = NodeIdentity()
        let otherLeaf = try await issuer.issueCertificate(nodeID: otherIdentity.nodeID,
            nodePublicKey: otherIdentity.publicKeyRepresentation,
            certificateSigningRequestDER: try otherIdentity.certificateSigningRequest(commonName: "Other Device"),
            validity: 86_400, now: serviceTime)
        try CertificateRenewalLeafValidity.verifyChain(response: response, anchorDER: anchor, now: Date())
        #expect(throws: CertificateRenewalLeafValidity.Failure.untrustedChain) {
            try CertificateRenewalLeafValidity.verifyForInstallation(response: response, request: request,
                authorityPublicKey: signingAuthority.publicKeyRepresentation, anchorDER: otherLeaf.leafCertificateDER, now: Date())
        }
        #expect(throws: CertificateRenewalLeafValidity.Failure.malformedCertificate) {
            try CertificateRenewalLeafValidity.verifyChain(response: response,
                anchorDER: Data("invalid".utf8), now: Date())
        }
        let mismatched = try signingAuthority.issueCertificateEnrollmentResponse(for: ValidatedCertificateEnrollment(
            requestID: request.requestID, nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            certificateSigningRequestDER: request.certificateSigningRequestDER, validity: 172_800),
            leafCertificateDER: otherLeaf.leafCertificateDER, certificateChainDER: otherLeaf.certificateChainDER,
            now: serviceTime)
        #expect(throws: CertificateRenewalLeafValidity.Failure.keyMismatch) {
            try CertificateRenewalLeafValidity.verifyForInstallation(response: mismatched, request: request,
                authorityPublicKey: signingAuthority.publicKeyRepresentation, anchorDER: anchor, now: Date())
        }
        let recordingInstaller = FixtureCertificateInstaller()
        let trustAuthority = try await AuthorityTrustStateCoordinator.open(authority: signingAuthority,
            networkID: network, environment: "test", ledgerURL: directory.appendingPathComponent("trust-ledger.json"), now: serviceTime)
        try await trustAuthority.approve(credential: credential, certificatePublicKey: identity.publicKeyRepresentation, now: serviceTime)
        let trust = CredentialRenewalPublishedTrust(membership: await trustAuthority.membershipSnapshot(),
                                                     revocations: await trustAuthority.revocationSnapshot())
        let revokedSnapshot = try signingAuthority.issueRevocationSnapshot(revocations: [CredentialRevocation(
            credentialID: credential.claims.credentialID, revokedAtMilliseconds: milliseconds, reason: "fixture")], now: serviceTime)
        let revokedTrust = CredentialRenewalPublishedTrust(membership: trust.membership, revocations: revokedSnapshot)
        let staleTrust = CredentialRenewalPublishedTrust(membership: trust.membership,
            revocations: try signingAuthority.issueRevocationSnapshot(revocations: [], now: serviceTime.addingTimeInterval(-86_500)))
        #expect(throws: CertificateRenewalLeafValidity.Failure.untrustedChain) {
            try VerifiedCertificateRenewalInstallation.install(exchange: exchange, identity: identity,
                authorityPublicKey: signingAuthority.publicKeyRepresentation, anchorDER: otherLeaf.leafCertificateDER,
                loadCurrentLeaf: { material.leafCertificateDER }, networkID: network, environment: "test",
                loadTrust: { trust }, installer: recordingInstaller)
        }
        #expect(throws: CertificateRenewalError.nodeIdentityMismatch) {
            try VerifiedCertificateRenewalInstallation.install(exchange: exchange, identity: otherIdentity,
                authorityPublicKey: signingAuthority.publicKeyRepresentation, anchorDER: anchor,
                loadCurrentLeaf: { material.leafCertificateDER }, networkID: network, environment: "test",
                loadTrust: { trust }, installer: recordingInstaller)
        }
        #expect(throws: CertificateRenewalError.nonAdvancingOrExpiredCertificate) {
            try VerifiedCertificateRenewalInstallation.install(exchange: exchange, identity: identity,
                authorityPublicKey: signingAuthority.publicKeyRepresentation, anchorDER: anchor,
                loadCurrentLeaf: { response.leafCertificateDER }, networkID: network, environment: "test",
                loadTrust: { trust }, installer: recordingInstaller)
        }
        #expect(throws: CertificateRenewalLeafValidity.Failure.keyMismatch) {
            try VerifiedCertificateRenewalInstallation.install(exchange: exchange, identity: identity,
                authorityPublicKey: signingAuthority.publicKeyRepresentation, anchorDER: anchor,
                loadCurrentLeaf: { otherLeaf.leafCertificateDER }, networkID: network, environment: "test",
                loadTrust: { trust }, installer: recordingInstaller)
        }
        #expect(throws: CredentialVerificationError.revoked) {
            try VerifiedCertificateRenewalInstallation.install(exchange: exchange, identity: identity,
                authorityPublicKey: signingAuthority.publicKeyRepresentation, anchorDER: anchor,
                loadCurrentLeaf: { material.leafCertificateDER }, networkID: network, environment: "test",
                loadTrust: { revokedTrust }, installer: recordingInstaller)
        }
        #expect(throws: LANHandshakeError.staleRevocationSnapshot) {
            try VerifiedCertificateRenewalInstallation.install(exchange: exchange, identity: identity,
                authorityPublicKey: signingAuthority.publicKeyRepresentation, anchorDER: anchor,
                loadCurrentLeaf: { material.leafCertificateDER }, networkID: network, environment: "test",
                loadTrust: { staleTrust }, installer: recordingInstaller)
        }
        let clock = FixtureCertificateClock(Date())
        #expect(throws: CertificateRenewalLeafValidity.Failure.invalidValidity) {
            try VerifiedCertificateRenewalInstallation.install(exchange: exchange, identity: identity,
                authorityPublicKey: signingAuthority.publicKeyRepresentation, anchorDER: anchor,
                loadCurrentLeaf: { material.leafCertificateDER }, networkID: network, environment: "test",
                loadTrust: { clock.set(leafExpiry); return trust }, installer: recordingInstaller, now: { clock.now() })
        }
        let advancingClock = FixtureAdvancingCertificateClock(times: [Date(), Date(), serviceTime.addingTimeInterval(3_601)])
        #expect(throws: CredentialVerificationError.expired) {
            try VerifiedCertificateRenewalInstallation.install(exchange: exchange, identity: identity,
                authorityPublicKey: signingAuthority.publicKeyRepresentation, anchorDER: anchor,
                loadCurrentLeaf: { material.leafCertificateDER }, networkID: network, environment: "test",
                loadTrust: { trust }, installer: recordingInstaller, now: { advancingClock.now() })
        }
        #expect(recordingInstaller.installCount == 0)
        let profileID = NetworkProfileID()
        let protectedFile = directory.appendingPathComponent("fixture-protected-state")
        let currentLeafFile = directory.appendingPathComponent("fixture-current-leaf.der")
        try material.leafCertificateDER.write(to: currentLeafFile)
        try Data("original".utf8).write(to: protectedFile)
        func competingWrite() throws {
            try CredentialTrustMutationLease.withLease(lockRoot: directory, profileID: profileID) {
                try Data("competing".utf8).write(to: protectedFile, options: .atomic)
            }
        }
        let protectedInstaller = FixtureCertificateInstaller(onInstall: {
            #expect(throws: AuthorityLedgerLease.Failure.alreadyOwned) { try competingWrite() }
        })
        #expect(throws: VerifiedCertificateRenewalInstallation.Failure.pendingAccessRenewal) {
            try VerifiedCertificateRenewalInstallation.installExclusively(exchange: exchange, identity: identity,
                authorityPublicKey: signingAuthority.publicKeyRepresentation, anchorDER: anchor,
                lockRoot: directory, profileID: profileID, hasPendingAccessRenewal: { true },
                loadCurrentLeaf: { throw OpenSSLIntegrationError.commandFailed }, networkID: network, environment: "test",
                loadTrust: { throw OpenSSLIntegrationError.commandFailed }, installer: protectedInstaller)
        }
        #expect(throws: OpenSSLIntegrationError.commandFailed) {
            try VerifiedCertificateRenewalInstallation.installExclusively(exchange: exchange, identity: identity,
                authorityPublicKey: signingAuthority.publicKeyRepresentation, anchorDER: anchor,
                lockRoot: directory, profileID: profileID, hasPendingAccessRenewal: { throw OpenSSLIntegrationError.commandFailed },
                loadCurrentLeaf: { material.leafCertificateDER }, networkID: network, environment: "test",
                loadTrust: { trust }, installer: protectedInstaller)
        }
        #expect(protectedInstaller.installCount == 0)
        let installedExpiry = try VerifiedCertificateRenewalInstallation.installExclusively(exchange: exchange, identity: identity,
            authorityPublicKey: signingAuthority.publicKeyRepresentation, anchorDER: anchor,
            lockRoot: directory, profileID: profileID, hasPendingAccessRenewal: {
                #expect(throws: AuthorityLedgerLease.Failure.alreadyOwned) { try competingWrite() }
                return false
            }, loadCurrentLeaf: {
                #expect(throws: AuthorityLedgerLease.Failure.alreadyOwned) { try competingWrite() }
                return try Data(contentsOf: currentLeafFile)
            }, networkID: network, environment: "test", loadTrust: {
                #expect(throws: AuthorityLedgerLease.Failure.alreadyOwned) { try competingWrite() }
                return trust
            }, installer: protectedInstaller)
        #expect(installedExpiry <= leafExpiry)
        #expect(protectedInstaller.installCount == 1)
        #expect(try Data(contentsOf: protectedFile) == Data("original".utf8))
        try competingWrite()
        #expect(try Data(contentsOf: protectedFile) == Data("competing".utf8))
        let pendingURL = directory.appendingPathComponent("fixture-pending-access.json")
        let pendingStore = try PendingCredentialRenewalStore.open(fileURL: pendingURL,
            networkID: network, nodeID: identity.nodeID)
        let pendingRequest = try CredentialRenewalRequest.signed(credential: credential, identity: identity, requestID: UUID())
        try await pendingStore.stage(pendingRequest)
        let pendingDigest = Data(SHA256.hash(data: try Data(contentsOf: pendingURL)))
        let simulatedCheckpoint = AuthorityRenewalCheckpoint.stable(digest: pendingDigest)
        let pendingReader: @Sendable () async throws -> Bool = {
            let reopened = try PendingCredentialRenewalStore.open(fileURL: pendingURL,
                networkID: network, nodeID: identity.nodeID, checkpoint: simulatedCheckpoint)
            return await reopened.pending() != nil
        }
        await #expect(throws: VerifiedCertificateRenewalInstallation.Failure.pendingAccessRenewal) {
            try await VerifiedCertificateRenewalInstallation.installExclusivelyAsync(exchange: exchange, identity: identity,
                authorityPublicKey: signingAuthority.publicKeyRepresentation, anchorDER: anchor, lockRoot: directory,
                profileID: profileID, hasPendingAccessRenewal: pendingReader,
                loadCurrentLeaf: { try Data(contentsOf: currentLeafFile) }, networkID: network, environment: "test",
                loadTrust: { trust }, installer: protectedInstaller)
        }
        let corruptURL = directory.appendingPathComponent("fixture-corrupt-access.json")
        try Data("invalid".utf8).write(to: corruptURL)
        await #expect(throws: PendingCredentialRenewalStore.Error.invalidSnapshot) {
            try await VerifiedCertificateRenewalInstallation.installExclusivelyAsync(exchange: exchange, identity: identity,
                authorityPublicKey: signingAuthority.publicKeyRepresentation, anchorDER: anchor, lockRoot: directory,
                profileID: profileID, hasPendingAccessRenewal: {
                    let reopened = try PendingCredentialRenewalStore.open(fileURL: corruptURL,
                        networkID: network, nodeID: identity.nodeID)
                    return await reopened.pending() != nil
                }, loadCurrentLeaf: { try Data(contentsOf: currentLeafFile) }, networkID: network, environment: "test",
                loadTrust: { trust }, installer: protectedInstaller)
        }
        #expect(protectedInstaller.installCount == 1)
        let missingURL = directory.appendingPathComponent("fixture-missing-expected-access.json")
        await #expect(throws: AuthorityRenewalCheckpoint.Failure.mismatch) {
            try await VerifiedCertificateRenewalInstallation.installExclusivelyAsync(exchange: exchange, identity: identity,
                authorityPublicKey: signingAuthority.publicKeyRepresentation, anchorDER: anchor, lockRoot: directory,
                profileID: profileID, hasPendingAccessRenewal: {
                    let reopened = try PendingCredentialRenewalStore.open(fileURL: missingURL,
                        networkID: network, nodeID: identity.nodeID, checkpoint: simulatedCheckpoint)
                    return await reopened.pending() != nil
                }, loadCurrentLeaf: { try Data(contentsOf: currentLeafFile) }, networkID: network, environment: "test",
                loadTrust: { trust }, installer: protectedInstaller)
        }
        #expect(protectedInstaller.installCount == 1)
        let cancellationGate = FixtureCertificateGate()
        let cancelledInstallation = Task {
            try await VerifiedCertificateRenewalInstallation.installExclusivelyAsync(exchange: exchange, identity: identity,
                authorityPublicKey: signingAuthority.publicKeyRepresentation, anchorDER: anchor, lockRoot: directory,
                profileID: profileID, hasPendingAccessRenewal: {
                    await cancellationGate.hold()
                    return false
                }, loadCurrentLeaf: { try Data(contentsOf: currentLeafFile) }, networkID: network, environment: "test",
                loadTrust: { trust }, installer: protectedInstaller)
        }
        await cancellationGate.waitUntilEntered()
        cancelledInstallation.cancel()
        #expect(throws: AuthorityLedgerLease.Failure.alreadyOwned) { try competingWrite() }
        await cancellationGate.release()
        await #expect(throws: CancellationError.self) { try await cancelledInstallation.value }
        #expect(protectedInstaller.installCount == 1)
        let cleanURL = directory.appendingPathComponent("fixture-clean-access.json")
        _ = try await VerifiedCertificateRenewalInstallation.installExclusivelyAsync(exchange: exchange, identity: identity,
            authorityPublicKey: signingAuthority.publicKeyRepresentation, anchorDER: anchor, lockRoot: directory,
            profileID: profileID, hasPendingAccessRenewal: {
                let reopened = try PendingCredentialRenewalStore.open(fileURL: cleanURL,
                    networkID: network, nodeID: identity.nodeID)
                return await reopened.pending() != nil
            }, loadCurrentLeaf: { try Data(contentsOf: currentLeafFile) }, networkID: network, environment: "test",
            loadTrust: { trust }, installer: protectedInstaller)
        #expect(protectedInstaller.installCount == 2)
        let certificateKey = try #require(SecCertificateCopyKey(certificate))
        var keyError: Unmanaged<CFError>?
        let externalKey = try #require(SecKeyCopyExternalRepresentation(certificateKey, &keyError) as Data?)
        #expect(externalKey == identity.publicKeyRepresentation)

        let leafDER = directory.appendingPathComponent("leaf.der")
        let leafPEM = directory.appendingPathComponent("leaf.pem")
        try material.leafCertificateDER.write(to: leafDER, options: .atomic)
        try run(openssl, [
            "x509", "-inform", "DER", "-in", leafDER.path,
            "-outform", "PEM", "-out", leafPEM.path
        ])
        try run(openssl, [
            "verify", "-CAfile", authorityCertificate.path, leafPEM.path
        ])

        if ProcessInfo.processInfo.environment["BEAKRNET_RUN_KEYCHAIN_IDENTITY_INTEGRATION"] == "1" {
            try await verifyKeychainInstallation(material: material, issuer: issuer, identity: identity)
        }
    }

    private func verifyKeychainInstallation(
        material: IssuedCertificateMaterial,
        issuer: OpenSSLDevelopmentCertificateIssuer,
        identity: NodeIdentity
    ) async throws {
        let keychainStore = KeychainLANTLSIdentityStore(
            service: "org.beakrnet.tests.lan-tls.\(UUID().uuidString)"
        )
        defer { try? keychainStore.delete() }
        #expect(throws: KeychainLANTLSIdentityStoreError.certificateKeyMismatch) {
            try keychainStore.install(
                leafCertificateDER: material.leafCertificateDER,
                certificateChainDER: material.certificateChainDER,
                nodeIdentity: NodeIdentity()
            )
        }
        let installed = try keychainStore.install(
            leafCertificateDER: material.leafCertificateDER,
            certificateChainDER: material.certificateChainDER,
            nodeIdentity: identity
        )
        #expect(SecCertificateCopyData(installed.leafCertificate) as Data == material.leafCertificateDER)
        #expect(installed.certificateChain.count == 1)

        let replacement = try await issuer.issueCertificate(
            nodeID: identity.nodeID,
            nodePublicKey: identity.publicKeyRepresentation,
            certificateSigningRequestDER: try identity.certificateSigningRequest(
                commonName: "BeakrNet Node \(identity.nodeID.rawValue.uuidString.lowercased())"
            ),
            validity: 86_400,
            now: Date()
        )
        #expect(replacement.leafCertificateDER != material.leafCertificateDER)
        _ = try keychainStore.install(
            leafCertificateDER: replacement.leafCertificateDER,
            certificateChainDER: replacement.certificateChainDER,
            nodeIdentity: identity
        )
        let loaded = try #require(try keychainStore.load())
        #expect(SecCertificateCopyData(loaded.leafCertificate) as Data == replacement.leafCertificateDER)
        #expect(loaded.certificateChain.count == 1)
    }

    private func opensslURL() throws -> URL {
        let environment = ProcessInfo.processInfo.environment
        let candidates = [
            environment["BEAKRNET_TEST_OPENSSL"],
            "/opt/homebrew/bin/openssl",
            "/usr/local/bin/openssl",
            "/usr/bin/openssl"
        ].compactMap { $0 }
        return try #require(
            candidates.map(URL.init(fileURLWithPath:)).first {
                FileManager.default.isExecutableFile(atPath: $0.path)
            },
            "Set BEAKRNET_TEST_OPENSSL to an OpenSSL executable"
        )
    }

    private func run(_ executable: URL, _ arguments: [String]) throws {
        let process = Process()
        let errors = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let data = errors.fileHandleForReading.readDataToEndOfFile()
            let reason = String(data: data, encoding: .utf8) ?? "unknown OpenSSL error"
            Issue.record("OpenSSL failed: \(reason)")
            throw OpenSSLIntegrationError.commandFailed
        }
    }
}

private final class FixtureCertificateInstaller: CertificateIdentityInstalling, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private let onInstall: () -> Void
    init(onInstall: @escaping () -> Void = {}) { self.onInstall = onInstall }
    var installCount: Int { lock.withLock { count } }
    func install(response: CertificateEnrollmentResponse, nodeIdentity: NodeIdentity) throws {
        onInstall()
        lock.withLock { count += 1 }
    }
}

private struct FixtureEnrollmentLoopback: CertificateEnrollmentHTTPTransport {
    let endpoint: CertificateEnrollmentHTTPEndpoint
    func send(_ request: CertificateEnrollmentHTTPRequest) async throws -> CertificateEnrollmentHTTPResponse {
        await endpoint.handle(request)
    }
}

private actor FixtureCertificateGate {
    private var entered = false
    private var entryWaiter: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<Void, Never>?
    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { entryWaiter = $0 }
    }
    func hold() async {
        entered = true
        entryWaiter?.resume()
        entryWaiter = nil
        await withCheckedContinuation { releaseWaiter = $0 }
    }
    func release() { releaseWaiter?.resume(); releaseWaiter = nil }
}

private final class FixtureCertificateClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date
    init(_ value: Date) { self.value = value }
    func now() -> Date { lock.withLock { value } }
    func set(_ date: Date) { lock.withLock { value = date } }
}

private final class FixtureAdvancingCertificateClock: @unchecked Sendable {
    private let lock = NSLock()
    private var times: [Date]
    init(times: [Date]) { self.times = times }
    func now() -> Date {
        lock.withLock {
            if times.count > 1 { return times.removeFirst() }
            return times[0]
        }
    }
}

private enum OpenSSLIntegrationError: Error {
    case commandFailed
}
#endif
