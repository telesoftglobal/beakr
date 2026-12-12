import Foundation
import Darwin
import Testing
@testable import BeakrNetAuthority
import BeakrNetCore
import BeakrNetEnrollment
import BeakrNetSecurity

// Test-only model: both authority and profile writers must voluntarily participate.
private actor FixtureTrustReservation {
    enum Failure: Error { case busy }
    struct Token: Hashable { let id: UUID; let profile: UUID; let recovery: Bool }
    private var tokens: Set<Token> = []

    func beginWriter(profile: UUID) throws -> Token {
        guard !tokens.contains(where: { $0.profile == profile && $0.recovery }) else { throw Failure.busy }
        let token = Token(id: UUID(), profile: profile, recovery: false)
        tokens.insert(token)
        return token
    }

    func beginRecovery(profile: UUID) throws -> Token {
        guard !tokens.contains(where: { $0.profile == profile }) else { throw Failure.busy }
        let token = Token(id: UUID(), profile: profile, recovery: true)
        tokens.insert(token)
        return token
    }

    func end(_ token: Token) { tokens.remove(token) }
}

@Suite("Authority key rotation installation")
struct AuthorityKeyRotationInstallerTests {
    @Test("A cooperating lease spans disposable authority rotation and ledger promotion")
    func authorityLeaseAcrossRotation() async throws {
        let fixture = try await RotationFixture.make()
        defer { fixture.remove() }
        let lock = fixture.rootURL.appendingPathComponent("authority-owner.lock")
        func attemptCompetingOwner() {
            #expect(throws: AuthorityLedgerLease.Failure.alreadyOwned) {
                _ = try AuthorityLedgerLease(lockURL: lock)
            }
        }
        func rotate() throws {
            let owner = try AuthorityLedgerLease(lockURL: lock)
            try withExtendedLifetime(owner) {
                attemptCompetingOwner()
                try fixture.prepare()
                attemptCompetingOwner()
                try AuthorityKeyRotationInstaller.markKeyActivated(bundleURL: fixture.bundleURL)
                attemptCompetingOwner()
                #expect(try AuthorityKeyRotationInstaller.recover(bundleURL: fixture.bundleURL) == .none)
                attemptCompetingOwner()
                let manifest = try NetworkBootstrap.loadManifest(from: fixture.bundleURL)
                #expect(manifest.authorityID == fixture.replacement.authorityID)
            }
        }
        try rotate()
        let next = try AuthorityLedgerLease(lockURL: lock)
        withExtendedLifetime(next) { attemptCompetingOwner() }
    }

    @Test("A new cooperating owner resumes staged authority rotation", arguments: [false, true])
    func authorityLeaseReacquisitionForRotation(keyActivated: Bool) async throws {
        let fixture = try await RotationFixture.make()
        defer { fixture.remove() }
        let lock = fixture.rootURL.appendingPathComponent("authority-owner.lock")
        func stage() throws {
            let owner = try AuthorityLedgerLease(lockURL: lock)
            try withExtendedLifetime(owner) {
                try fixture.prepare()
                if keyActivated {
                    try AuthorityKeyRotationInstaller.markKeyActivated(bundleURL: fixture.bundleURL)
                }
            }
        }
        try stage()
        let recoveryOwner = try AuthorityLedgerLease(lockURL: lock)
        try withExtendedLifetime(recoveryOwner) {
            #expect(throws: AuthorityLedgerLease.Failure.alreadyOwned) {
                _ = try AuthorityLedgerLease(lockURL: lock)
            }
            if !keyActivated {
                #expect(try AuthorityKeyRotationInstaller.recover(bundleURL: fixture.bundleURL)
                        == .activateStagedPrivateKey(replacementAuthorityID: fixture.replacement.authorityID))
                try AuthorityKeyRotationInstaller.markKeyActivated(bundleURL: fixture.bundleURL)
            }
            #expect(try AuthorityKeyRotationInstaller.recover(bundleURL: fixture.bundleURL) == .none)
            #expect(try AuthorityKeyRotationInstaller.recover(bundleURL: fixture.bundleURL) == .none)
            let manifest = try NetworkBootstrap.loadManifest(from: fixture.bundleURL)
            #expect(manifest.authorityID == fixture.replacement.authorityID)
        }
    }

    #if os(macOS)
    @Test("A cooperating owner can recover staged rotation after another process is killed",
          .timeLimit(.minutes(1)))
    func authorityLeaseReacquiredAfterProcessExit() async throws {
        let fixture = try await RotationFixture.make()
        defer { fixture.remove() }
        let lock = fixture.rootURL.appendingPathComponent("authority-owner.lock")
        try fixture.prepare()
        // Create the lock inode before the child independently opens it.
        do {
            let initial = try AuthorityLedgerLease(lockURL: lock)
            withExtendedLifetime(initial) {}
        }
        let ready = Pipe()
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        child.arguments = ["-e", "open(my $f, '+<', $ARGV[0]) or exit 3; flock($f, 6) or exit 2; $|=1; print 'R'; sleep 60;", lock.path]
        child.standardOutput = ready
        try child.run()
        defer { if child.isRunning { child.terminate(); child.waitUntilExit() } }
        try #require(ready.fileHandleForReading.readData(ofLength: 1) == Data("R".utf8))
        try #require(child.isRunning)
        #expect(throws: AuthorityLedgerLease.Failure.alreadyOwned) {
            _ = try AuthorityLedgerLease(lockURL: lock)
        }
        #expect(Darwin.kill(child.processIdentifier, SIGKILL) == 0)
        child.waitUntilExit()
        #expect(child.terminationReason == .uncaughtSignal)
        let recoveryOwner = try AuthorityLedgerLease(lockURL: lock)
        try withExtendedLifetime(recoveryOwner) {
            #expect(try AuthorityKeyRotationInstaller.recover(bundleURL: fixture.bundleURL)
                    == .activateStagedPrivateKey(replacementAuthorityID: fixture.replacement.authorityID))
            try AuthorityKeyRotationInstaller.markKeyActivated(bundleURL: fixture.bundleURL)
            #expect(try AuthorityKeyRotationInstaller.recover(bundleURL: fixture.bundleURL) == .none)
            let manifest = try NetworkBootstrap.loadManifest(from: fixture.bundleURL)
            #expect(manifest.authorityID == fixture.replacement.authorityID)
        }
    }
    #endif

    @Test("Fixture reservation excludes recovery and participating writers per profile")
    func fixtureRecoveryReservation() async throws {
        let reservation = FixtureTrustReservation()
        let first = UUID()
        let second = UUID()
        let authorityWriter = try await reservation.beginWriter(profile: first)
        let profileWriter = try await reservation.beginWriter(profile: first)
        await #expect(throws: FixtureTrustReservation.Failure.busy) {
            try await reservation.beginRecovery(profile: first)
        }
        let independent = try await reservation.beginRecovery(profile: second)
        await reservation.end(authorityWriter)
        await #expect(throws: FixtureTrustReservation.Failure.busy) {
            try await reservation.beginRecovery(profile: first)
        }
        await reservation.end(profileWriter)
        let recovery = try await reservation.beginRecovery(profile: first)
        await #expect(throws: FixtureTrustReservation.Failure.busy) {
            try await reservation.beginWriter(profile: first)
        }
        await #expect(throws: FixtureTrustReservation.Failure.busy) {
            try await reservation.beginRecovery(profile: first)
        }
        await reservation.end(profileWriter) // A stale release must not release recovery.
        await #expect(throws: FixtureTrustReservation.Failure.busy) {
            try await reservation.beginWriter(profile: first)
        }
        await reservation.end(recovery)
        let nextWriter = try await reservation.beginWriter(profile: first)
        await reservation.end(nextWriter)
        await reservation.end(independent)
    }

    @Test("A changed ledger invalidates a fixture recovery observation, but rechecking alone is not ownership")
    func competingLedgerUpdateDuringRecovery() async throws {
        let fixture = try await RotationFixture.make()
        defer { fixture.remove() }
        try fixture.prepare()
        let manifest = try NetworkBootstrap.loadManifest(from: fixture.bundleURL)
        let ledgerURL = fixture.bundleURL.appendingPathComponent(AuthorityKeyRotationInstaller.stagedTrustLedgerFilename)
        let credential = try CredentialFiles.loadCredential(from: fixture.bundleURL.appendingPathComponent(
            AuthorityKeyRotationInstaller.stagedAdministratorCredentialFilename))
        let projectionURL = fixture.rootURL.appendingPathComponent("fixture-profile-revocations.json")
        func inspect() throws -> InspectedAuthorityTrust {
            try AuthorityTrustStateCoordinator.inspectExistingLedger(
                at: ledgerURL, trustedAuthorityPublicKey: fixture.replacement.publicKeyRepresentation,
                networkID: manifest.profile.networkID, environment: manifest.environment,
                administratorCredential: credential, administratorNodeID: fixture.identity.nodeID,
                administratorPublicKey: fixture.identity.publicKeyRepresentation, now: fixture.now)
        }
        let coordinator = try await AuthorityTrustStateCoordinator.open(
            authority: fixture.replacement, networkID: manifest.profile.networkID,
            environment: manifest.environment, ledgerURL: ledgerURL, now: fixture.now)
        let initial = try inspect()
        let other = NodeIdentity()
        let otherCredential = try fixture.replacement.issue(
            nodeID: other.nodeID, nodePublicKey: other.publicKeyRepresentation,
            networkID: manifest.profile.networkID, environment: manifest.environment,
            validity: 7 * 86_400, serviceScopes: ["lan"], now: fixture.now)
        try await coordinator.approve(credential: otherCredential,
                                      certificatePublicKey: other.publicKeyRepresentation, now: fixture.now)
        try await coordinator.removeAndRevoke(nodeID: other.nodeID, reason: "fixture", now: fixture.now)

        // This is a fixture-only decision, not an atomic check-and-write primitive.
        func projectIfUnchanged(_ observed: InspectedAuthorityTrust) throws -> Bool {
            let current = try inspect()
            guard current.membership == observed.membership, current.revocations == observed.revocations else {
                return false
            }
            try CredentialFiles.saveRevocationSnapshot(observed.revocations, to: projectionURL)
            return true
        }
        #expect(try !projectIfUnchanged(initial))
        #expect(!FileManager.default.fileExists(atPath: projectionURL.path))
        let current = try inspect()
        #expect(try projectIfUnchanged(current))
        #expect(try CredentialFiles.loadRevocationSnapshot(from: projectionURL) == current.revocations)

        // A writer can still run after the comparison and before a projection write.
        let checked = try inspect()
        #expect(checked.revocations == current.revocations)
        try await coordinator.refreshRevocationSnapshot(now: fixture.now.addingTimeInterval(60))
        try CredentialFiles.saveRevocationSnapshot(checked.revocations, to: projectionURL)
        let latest = try inspect()
        #expect(try CredentialFiles.loadRevocationSnapshot(from: projectionURL) != latest.revocations)
        #expect(latest.revocations.claims.revocations == checked.revocations.claims.revocations)
    }

    @Test("Offline ledger inspection exposes stale and subsequently renewed successor revocations")
    func inspectChangedSuccessorTrustAndFreshness() async throws {
        let fixture = try await RotationFixture.make()
        defer { fixture.remove() }
        try fixture.prepare()
        let manifest = try NetworkBootstrap.loadManifest(from: fixture.bundleURL)
        let ledgerURL = fixture.bundleURL.appendingPathComponent(AuthorityKeyRotationInstaller.stagedTrustLedgerFilename)
        let administrator = try CredentialFiles.loadCredential(from: fixture.bundleURL.appendingPathComponent(
            AuthorityKeyRotationInstaller.stagedAdministratorCredentialFilename))
        func inspect(at now: Date) throws -> InspectedAuthorityTrust {
            try AuthorityTrustStateCoordinator.inspectExistingLedger(
                at: ledgerURL, trustedAuthorityPublicKey: fixture.replacement.publicKeyRepresentation,
                networkID: manifest.profile.networkID, environment: manifest.environment,
                administratorCredential: administrator, administratorNodeID: fixture.identity.nodeID,
                administratorPublicKey: fixture.identity.publicKeyRepresentation, now: now)
        }
        let staged = try inspect(at: fixture.now)
        #expect(staged.revocations.claims.revocations.isEmpty)
        let coordinator = try await AuthorityTrustStateCoordinator.open(
            authority: fixture.replacement, networkID: manifest.profile.networkID,
            environment: manifest.environment, ledgerURL: ledgerURL, now: fixture.now)
        let other = NodeIdentity()
        let otherCredential = try fixture.replacement.issue(
            nodeID: other.nodeID, nodePublicKey: other.publicKeyRepresentation,
            networkID: manifest.profile.networkID, environment: manifest.environment,
            validity: 7 * 86_400, serviceScopes: ["lan"], now: fixture.now)
        try await coordinator.approve(credential: otherCredential,
                                      certificatePublicKey: other.publicKeyRepresentation, now: fixture.now)
        try await coordinator.removeAndRevoke(nodeID: other.nodeID, reason: "fixture", now: fixture.now)
        let later = fixture.now.addingTimeInterval(90_000)
        let changed = try inspect(at: later)
        #expect(changed.membership != staged.membership)
        #expect(changed.revocations.claims.revocations.map(\.credentialID) == [otherCredential.claims.credentialID])
        #expect(throws: LANHandshakeError.staleRevocationSnapshot) {
            try LANHandshakeAuthenticator.validatedRevokedCredentialIDs(
                in: changed.revocations, trustedAuthorityPublicKey: fixture.replacement.publicKeyRepresentation, now: later)
        }
        try await coordinator.refreshRevocationSnapshot(now: later)
        let renewed = try inspect(at: later)
        #expect(renewed.membership == changed.membership)
        #expect(renewed.revocations.claims.revocations == changed.revocations.claims.revocations)
        #expect(renewed.revocations.claims.generatedAtMilliseconds > changed.revocations.claims.generatedAtMilliseconds)
        let revoked = try LANHandshakeAuthenticator.validatedRevokedCredentialIDs(
            in: renewed.revocations, trustedAuthorityPublicKey: fixture.replacement.publicKeyRepresentation, now: later)
        #expect(revoked.contains(otherCredential.claims.credentialID))
        #expect(staged.revocations.claims.revocations.isEmpty)
    }

    @Test("Staged trust inspection verifies exact artifacts without creating or modifying files")
    func inspectStagedTrust() async throws {
        let fixture = try await RotationFixture.make()
        defer { fixture.remove() }
        try fixture.prepare()
        let manifest = try NetworkBootstrap.loadManifest(from: fixture.bundleURL)
        let ledgerURL = fixture.bundleURL.appendingPathComponent(AuthorityKeyRotationInstaller.stagedTrustLedgerFilename)
        let credential = try CredentialFiles.loadCredential(from: fixture.bundleURL.appendingPathComponent(
            AuthorityKeyRotationInstaller.stagedAdministratorCredentialFilename))
        let original = try Data(contentsOf: ledgerURL)
        func inspect(_ url: URL, key: Data? = nil, network: NetworkID? = nil,
                     node: NodeID? = nil, publicKey: Data? = nil) throws -> InspectedAuthorityTrust {
            try AuthorityTrustStateCoordinator.inspectExistingLedger(
                at: url, trustedAuthorityPublicKey: key ?? fixture.replacement.publicKeyRepresentation,
                networkID: network ?? manifest.profile.networkID, environment: manifest.environment,
                administratorCredential: credential, administratorNodeID: node ?? fixture.identity.nodeID,
                administratorPublicKey: publicKey ?? fixture.identity.publicKeyRepresentation, now: fixture.now)
        }
        let result = try inspect(ledgerURL)
        #expect(result.membership.claims.records.count == 1)
        #expect(result.membership.claims.records.first?.credential == credential)
        #expect(result.revocations.claims.revocations.isEmpty)
        #expect(try Data(contentsOf: ledgerURL) == original)
        #expect(throws: (any Error).self) { try inspect(ledgerURL, key: fixture.retiring.publicKeyRepresentation) }
        #expect(throws: (any Error).self) { try inspect(ledgerURL, network: NetworkID()) }
        #expect(throws: AuthorityTrustStateError.administratorMismatch) { try inspect(ledgerURL, node: NodeID()) }
        #expect(throws: AuthorityTrustStateError.administratorMismatch) { try inspect(ledgerURL, publicKey: Data([1])) }
        let missing = fixture.rootURL.appendingPathComponent("missing-ledger")
        #expect(throws: (any Error).self) { try inspect(missing) }
        #expect(!FileManager.default.fileExists(atPath: missing.path))
        let invalid = fixture.rootURL.appendingPathComponent("invalid-ledger")
        try original.dropLast().write(to: invalid)
        #expect(throws: (any Error).self) { try inspect(invalid) }
        try (original + Data(" ".utf8)).write(to: invalid)
        #expect(throws: AuthorityTrustStateError.noncanonicalLedger) { try inspect(invalid) }
        try Data(repeating: 0, count: AuthorityTrustStateCoordinator.maximumLedgerBytes + 1).write(to: invalid)
        #expect(throws: AuthorityTrustStateError.ledgerTooLarge) { try inspect(invalid) }
    }

    @Test("Prepared reset requests private-key activation without changing live trust")
    func preparedResetWaitsForKeyActivation() async throws {
        let fixture = try await RotationFixture.make()
        defer { fixture.remove() }

        try fixture.prepare()

        #expect(
            try AuthorityKeyRotationInstaller.recover(bundleURL: fixture.bundleURL)
                == .activateStagedPrivateKey(replacementAuthorityID: fixture.replacement.authorityID)
        )
        #expect(try NetworkBootstrap.loadManifest(from: fixture.bundleURL).authorityID == fixture.retiring.authorityID)
        #expect(
            try CredentialFiles.loadCredential(
                from: fixture.bundleURL.appendingPathComponent(NetworkBootstrap.administratorCredentialFilename)
            ) == fixture.originalCredential
        )
    }

    @Test("Committed reset installs one replacement administrator and rejects the retired credential")
    func committedResetReplacesTrust() async throws {
        let fixture = try await RotationFixture.make()
        defer { fixture.remove() }
        let retiredInvitation = try fixture.retiring.issueNetworkInvitation(
            networkID: fixture.originalCredential.claims.networkID,
            environment: fixture.originalCredential.claims.environment,
            controlPlaneURL: URL(string: "https://authority.example")!,
            authorityCertificateDER: Data([1]),
            now: fixture.now
        )

        try fixture.prepare()
        try AuthorityKeyRotationInstaller.markKeyActivated(bundleURL: fixture.bundleURL)
        #expect(try AuthorityKeyRotationInstaller.recover(bundleURL: fixture.bundleURL) == .none)

        let manifest = try NetworkBootstrap.loadManifest(from: fixture.bundleURL)
        let publicKey = try Data(
            contentsOf: fixture.bundleURL.appendingPathComponent(NetworkBootstrap.authorityPublicKeyFilename)
        )
        let credential = try CredentialFiles.loadCredential(
            from: fixture.bundleURL.appendingPathComponent(NetworkBootstrap.administratorCredentialFilename)
        )
        #expect(manifest.authorityID == fixture.replacement.authorityID)
        #expect(publicKey == fixture.replacement.publicKeyRepresentation)
        #expect(credential.claims.nodeID == fixture.identity.nodeID)
        #expect(Set(credential.claims.serviceScopes) == ["lan", "admin"])
        try CredentialVerifier.verify(
            credential,
            trustedAuthorityPublicKey: publicKey,
            networkID: manifest.profile.networkID,
            environment: manifest.environment,
            now: fixture.now
        )
        #expect(throws: CredentialVerificationError.wrongIssuer) {
            try CredentialVerifier.verify(
                fixture.originalCredential,
                trustedAuthorityPublicKey: publicKey,
                networkID: manifest.profile.networkID,
                environment: manifest.environment,
                now: fixture.now
            )
        }

        let trust = try await AuthorityTrustStateCoordinator.open(
            authority: fixture.replacement,
            networkID: manifest.profile.networkID,
            environment: manifest.environment,
            ledgerURL: fixture.bundleURL.appendingPathComponent(NetworkBootstrap.trustLedgerFilename),
            now: fixture.now
        )
        let records = await trust.membershipSnapshot().claims.records
        #expect(records.count == 1)
        #expect(records.first?.credential == credential)

        let joiningIdentity = NodeIdentity()
        let retiredRequest = try NetworkJoinRequest.signed(
            invitation: retiredInvitation,
            identity: joiningIdentity
        )
        let invitationService = try NetworkInvitationService(
            authority: fixture.replacement,
            networkID: manifest.profile.networkID,
            environment: manifest.environment
        )
        await #expect(throws: NetworkInvitationError.wrongAuthority) {
            try await invitationService.join(retiredRequest, now: fixture.now)
        }
    }

    @Test("Bundle recovery leaves separate profile artifacts unchanged", arguments: [false, true])
    func bundleRecoveryDoesNotUpdateProfileArtifacts(configurationSaved: Bool) async throws {
        let fixture = try await RotationFixture.make()
        defer { fixture.remove() }
        let profile = try NetworkBootstrap.loadManifest(from: fixture.bundleURL).profile
        let profileRoot = fixture.rootURL.appendingPathComponent("Profile", isDirectory: true)
        try FileManager.default.createDirectory(at: profileRoot, withIntermediateDirectories: true)
        let lifecycleURL = profileRoot.appendingPathComponent("lifecycle.json")
        let configurationURL = profileRoot.appendingPathComponent("configuration.json")
        let membershipURL = profileRoot.appendingPathComponent("membership.json")
        let revocationsURL = profileRoot.appendingPathComponent("revocations.json")
        let lifecycle = try PersistentEnrollmentLifecycleStore.open(fileURL: lifecycleURL)
        let binding = NetworkBinding(
            networkID: profile.networkID, displayName: profile.displayName, environment: "production",
            authorityID: fixture.retiring.authorityID, authorityPublicKey: fixture.retiring.publicKeyRepresentation,
            activeCredentialID: fixture.originalCredential.claims.credentialID)
        let milliseconds = Int64(fixture.now.timeIntervalSince1970 * 1_000)
        let record = try EnrollmentLifecycleRecord(installationID: profile.id.rawValue, phase: .member,
            nodeID: fixture.identity.nodeID, network: binding,
            createdAtMilliseconds: milliseconds, updatedAtMilliseconds: milliseconds)
        try await lifecycle.save(record, condition: .create)
        let oldConfiguration = FixtureProfileConfiguration(authorityPublicKey: fixture.retiring.publicKeyRepresentation,
                                                            credential: fixture.originalCredential)
        try JSONEncoder().encode(oldConfiguration).write(to: configurationURL, options: .atomic)
        let membership = try ProfileMembershipAuthority(privateKeyRepresentation: fixture.retiring.privateKeyRepresentation)
            .sign(ProfileMembershipClaims(networkID: profile.networkID, networkDisplayName: profile.displayName,
                generation: 1, generatedAtMilliseconds: milliseconds,
                records: [.init(credential: fixture.originalCredential,
                                certificatePublicKey: fixture.identity.publicKeyRepresentation, sessionID: SessionID())]))
        let membershipBytes = try ProfileMembershipWireCodec.encode(membership)
        try membershipBytes.write(to: membershipURL, options: .atomic)
        let revocations = try fixture.retiring.issueRevocationSnapshot(revocations: [], now: fixture.now)
        try CredentialFiles.saveRevocationSnapshot(revocations, to: revocationsURL)
        let revocationBytes = try Data(contentsOf: revocationsURL)

        try fixture.prepare()
        try AuthorityKeyRotationInstaller.markKeyActivated(bundleURL: fixture.bundleURL)
        #expect(try AuthorityKeyRotationInstaller.recover(bundleURL: fixture.bundleURL) == .none)
        let replacementCredential = try CredentialFiles.loadCredential(
            from: fixture.bundleURL.appendingPathComponent(NetworkBootstrap.administratorCredentialFilename))
        if configurationSaved {
            let replacementConfiguration = FixtureProfileConfiguration(
                authorityPublicKey: fixture.replacement.publicKeyRepresentation, credential: replacementCredential)
            try JSONEncoder().encode(replacementConfiguration).write(to: configurationURL, options: .atomic)
        }

        // Simulate reopening each independent file after the chosen interruption.
        #expect(try AuthorityKeyRotationInstaller.recover(bundleURL: fixture.bundleURL) == .none)
        let restoredLifecycle = try PersistentEnrollmentLifecycleStore.open(fileURL: lifecycleURL)
        #expect(await restoredLifecycle.load() == record)
        let restoredConfiguration = try JSONDecoder().decode(FixtureProfileConfiguration.self, from: Data(contentsOf: configurationURL))
        #expect(restoredConfiguration.authorityPublicKey == (configurationSaved
            ? fixture.replacement.publicKeyRepresentation : fixture.retiring.publicKeyRepresentation))
        #expect(restoredConfiguration.credential == (configurationSaved ? replacementCredential : fixture.originalCredential))
        #expect(try NetworkBootstrap.loadManifest(from: fixture.bundleURL).authorityID == fixture.replacement.authorityID)
        #expect(try Data(contentsOf: membershipURL) == membershipBytes)
        #expect(try Data(contentsOf: revocationsURL) == revocationBytes)
        #expect(try RevocationVerifier.verify(
            CredentialFiles.loadRevocationSnapshot(from: revocationsURL),
            trustedAuthorityPublicKey: fixture.retiring.publicKeyRepresentation, now: fixture.now).isEmpty)
        #expect(throws: RevocationVerificationError.wrongIssuer) {
            try RevocationVerifier.verify(CredentialFiles.loadRevocationSnapshot(from: revocationsURL),
                trustedAuthorityPublicKey: fixture.replacement.publicKeyRepresentation, now: fixture.now)
        }
    }

    @Test("Read-only inspection distinguishes pending rotation and detects changed observations")
    func readOnlyRotationInspection() async throws {
        let fixture = try await RotationFixture.make()
        defer { fixture.remove() }
        let before = try AuthorityKeyRotationInstaller.inspect(bundleURL: fixture.bundleURL)
        #expect(before == .noPendingTransaction)
        let manifestURL = fixture.bundleURL.appendingPathComponent(NetworkBootstrap.manifestFilename)
        let originalManifest = try Data(contentsOf: manifestURL)
        try fixture.prepare()
        let transactionURL = fixture.bundleURL.appendingPathComponent("enrollment", isDirectory: true)
            .appendingPathComponent(AuthorityKeyRotationInstaller.transactionFilename)
        let prepared = try Data(contentsOf: transactionURL)
        #expect(try AuthorityKeyRotationInstaller.inspect(bundleURL: fixture.bundleURL) == .pending(.prepared))
        #expect(try Data(contentsOf: transactionURL) == prepared)
        #expect(try Data(contentsOf: manifestURL) == originalManifest)
        try AuthorityKeyRotationInstaller.markKeyActivated(bundleURL: fixture.bundleURL)
        let activated = try Data(contentsOf: transactionURL)
        #expect(try AuthorityKeyRotationInstaller.inspect(bundleURL: fixture.bundleURL) == .pending(.keyActivated))
        #expect(try Data(contentsOf: transactionURL) == activated)
        #expect(try Data(contentsOf: manifestURL) == originalManifest)
        #expect(try AuthorityKeyRotationInstaller.recover(bundleURL: fixture.bundleURL) == .none)
        let after = try AuthorityKeyRotationInstaller.inspect(bundleURL: fixture.bundleURL)
        #expect(after == before)
        #expect(try Data(contentsOf: manifestURL) != originalManifest)
        #expect(throws: (any Error).self) {
            try AuthorityKeyRotationInstaller.inspect(bundleURL: fixture.rootURL.appendingPathComponent("missing"))
        }
    }

    @Test("Prepared recovery fails closed when a staged authority artifact is missing")
    func missingStagedArtifactFailsClosed() async throws {
        let fixture = try await RotationFixture.make()
        defer { fixture.remove() }
        try fixture.prepare()
        try FileManager.default.removeItem(
            at: fixture.bundleURL.appendingPathComponent(
                AuthorityKeyRotationInstaller.stagedTrustLedgerFilename
            )
        )

        #expect(throws: EnrollmentAuditExportVerificationError.invalidRotationStatement) {
            try AuthorityKeyRotationInstaller.inspect(bundleURL: fixture.bundleURL)
        }
        #expect(throws: EnrollmentAuditExportVerificationError.invalidRotationStatement) {
            try AuthorityKeyRotationInstaller.recover(bundleURL: fixture.bundleURL)
        }
    }

    @Test("Commit archives retired enrollment work and restart recovery is idempotent")
    func archivesEnrollmentAndRecoversIdempotently() async throws {
        let fixture = try await RotationFixture.make()
        defer { fixture.remove() }
        let enrollmentURL = fixture.bundleURL.appendingPathComponent("enrollment", isDirectory: true)
        try FileManager.default.createDirectory(at: enrollmentURL, withIntermediateDirectories: true)
        let stateURL = enrollmentURL.appendingPathComponent("authority-state.json")
        let transactionsURL = enrollmentURL.appendingPathComponent("membership-transactions.json")
        try Data("pending".utf8).write(to: stateURL)
        try Data("transactions".utf8).write(to: transactionsURL)

        try fixture.prepare()
        try AuthorityKeyRotationInstaller.markKeyActivated(bundleURL: fixture.bundleURL)
        #expect(try AuthorityKeyRotationInstaller.recover(bundleURL: fixture.bundleURL) == .none)
        #expect(try AuthorityKeyRotationInstaller.recover(bundleURL: fixture.bundleURL) == .none)

        let suffix = fixture.retiring.authorityID.rawValue.uuidString.lowercased()
        #expect(!FileManager.default.fileExists(atPath: stateURL.path))
        #expect(!FileManager.default.fileExists(atPath: transactionsURL.path))
        #expect(FileManager.default.fileExists(
            atPath: enrollmentURL.appendingPathComponent("authority-state.json.retired-\(suffix)").path
        ))
        #expect(FileManager.default.fileExists(
            atPath: enrollmentURL.appendingPathComponent("membership-transactions.json.retired-\(suffix)").path
        ))
    }
}

private struct FixtureProfileConfiguration: Codable, Equatable {
    let authorityPublicKey: Data
    let credential: NodeCredential
}

private struct RotationFixture {
    let rootURL: URL
    let bundleURL: URL
    let now: Date
    let identity: NodeIdentity
    let retiring: CredentialAuthority
    let replacement: CredentialAuthority
    let originalCredential: NodeCredential
    let statement: AuthorityKeyRotationStatement

    static func make() async throws -> Self {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("beakrnet-rotation-tests-\(UUID())", isDirectory: true)
        let bundleURL = rootURL.appendingPathComponent("Network", isDirectory: true)
        let result = try await NetworkBootstrap.create(
            at: bundleURL,
            displayName: "Rotation Test",
            environment: "production",
            serviceScopes: ["lan", "admin"],
            credentialValidity: 365 * 24 * 60 * 60,
            now: now
        )
        let retiring = try CredentialAuthority(
            privateKeyRepresentation: result.authorityPrivateKeyRepresentation
        )
        let replacement = CredentialAuthority()
        let identity = try NodeIdentity(
            privateKeyRepresentation: Data(
                contentsOf: bundleURL.appendingPathComponent(NetworkBootstrap.nodePrivateKeyFilename)
            )
        )
        return try Self(
            rootURL: rootURL,
            bundleURL: bundleURL,
            now: now,
            identity: identity,
            retiring: retiring,
            replacement: replacement,
            originalCredential: result.credential,
            statement: AuthorityKeyRotationStatement.signed(
                networkID: result.manifest.profile.networkID,
                retiringAuthority: retiring,
                replacementAuthority: replacement,
                effectiveAt: now
            )
        )
    }

    func prepare() throws {
        try AuthorityKeyRotationInstaller.prepare(
            bundleURL: bundleURL,
            statement: statement,
            replacementAuthority: replacement,
            administratorIdentity: identity,
            now: now
        )
    }

    func remove() {
        try? FileManager.default.removeItem(at: rootURL)
    }
}
