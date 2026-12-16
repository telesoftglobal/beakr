import Foundation
import Darwin
import CryptoKit
import Testing
import BeakrNetCore
import BeakrNetSecurity
@testable import BeakrNetAuthority

@Suite("Authority trust-state transactions")
struct AuthorityTrustStateCoordinatorTests {
    private enum RenewalFixtureError: Error, Equatable { case injected, staleBaseline }

    private actor LeaseTestGate {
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

    private final class AdvancingFixtureClock: @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0
        let initial: Date
        init(initial: Date) { self.initial = initial }
        func now() -> Date {
            lock.lock()
            defer { lock.unlock() }
            calls += 1
            return calls == 1 ? initial : initial.addingTimeInterval(86_500)
        }
    }

    private final class MutableFixtureClock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Date
        init(_ value: Date) { self.value = value }
        func now() -> Date { lock.lock(); defer { lock.unlock() }; return value }
        func set(_ date: Date) { lock.lock(); defer { lock.unlock() }; value = date }
    }

    /// Test-only model of two independently retained values. This does not
    /// model Keychain durability, journal authentication, or concurrent writers.
    private struct CheckpointTransactionFixture {
        var checkpoint: AuthorityRenewalCheckpoint
        var pendingBytes: Data?
        var journal: Data?

        static func digest(_ bytes: Data?) -> Data? {
            bytes.map { Data(SHA256.hash(data: $0)) }
        }

        mutating func recoverOneStep() throws -> Bool {
            switch try checkpoint.recover(observedDigest: Self.digest(journal)) {
            case .ready:
                guard pendingBytes == nil else { throw AuthorityRenewalCheckpoint.Failure.invalidCheckpoint }
                return true
            case .writePending:
                guard let pendingBytes else {
                    throw AuthorityRenewalCheckpoint.Failure.mismatch
                }
                try checkpoint.verifyPendingArtifact(pendingBytes, maximumBytes: 4_194_304)
                journal = pendingBytes
                return false
            case .finalizePending:
                guard case .pending(_, let expected) = checkpoint,
                      let pendingBytes else {
                    throw AuthorityRenewalCheckpoint.Failure.mismatch
                }
                try checkpoint.verifyPendingArtifact(pendingBytes, maximumBytes: 4_194_304)
                checkpoint = .stable(digest: expected)
                self.pendingBytes = nil
                return true
            }
        }
    }

    // Models the canonical ledger shape used before renewal records existed.
    private struct LegacyLedger: Codable {
        let membership: ProfileMembershipSnapshot
        let revocations: CredentialRevocationSnapshot
    }

    private struct LoopbackRenewalHTTP: CertificateEnrollmentHTTPTransport {
        let handler: CredentialRenewalHTTPHandler
        func send(_ request: CertificateEnrollmentHTTPRequest) async throws -> CertificateEnrollmentHTTPResponse {
            await handler.handle(request)
        }
    }

    private struct NoopTrustRefresher: CredentialRenewalTrustRefreshing {
        func refresh() async throws {}
    }

    private struct LoopbackRevocationHTTP: CertificateEnrollmentHTTPTransport {
        let endpoint: RevocationSnapshotHTTPEndpoint
        let now: Date
        func send(_ request: CertificateEnrollmentHTTPRequest) async throws -> CertificateEnrollmentHTTPResponse {
            await endpoint.handle(request, now: now)
        }
    }

    private actor JournalRecoveryStorageFixture: AuthorityRenewalRecoveryStorage {
        private var state: AuthorityRenewalCheckpoint
        private var journal: Data?
        private var pending: Data?
        private var failAfterInstall: Bool
        private var failAfterFinalize: Bool
        private var failAfterStage: Bool
        private var failAfterBegin: Bool
        private let competingCheckpoint: AuthorityRenewalCheckpoint?
        private var stageGate: LeaseTestGate?
        private var beginGate: LeaseTestGate?
        private var installGate: LeaseTestGate?
        private var finalizeGate: LeaseTestGate?

        init(state: AuthorityRenewalCheckpoint, journal: Data?, pending: Data?,
             failAfterInstall: Bool, failAfterFinalize: Bool,
             competingCheckpoint: AuthorityRenewalCheckpoint? = nil,
             failAfterStage: Bool = false, failAfterBegin: Bool = false, stageGate: LeaseTestGate? = nil,
             beginGate: LeaseTestGate? = nil, installGate: LeaseTestGate? = nil,
             finalizeGate: LeaseTestGate? = nil) {
            self.state = state
            self.journal = journal
            self.pending = pending
            self.failAfterInstall = failAfterInstall
            self.failAfterFinalize = failAfterFinalize
            self.competingCheckpoint = competingCheckpoint
            self.failAfterStage = failAfterStage
            self.failAfterBegin = failAfterBegin
            self.stageGate = stageGate
            self.beginGate = beginGate
            self.installGate = installGate
            self.finalizeGate = finalizeGate
        }
        func checkpoint() -> AuthorityRenewalCheckpoint { state }
        func currentJournal() -> Data? { journal }
        func pendingArtifact() -> Data? { pending }
        func stageArtifact(_ bytes: Data) async throws {
            guard pending == nil || pending == bytes else { throw RenewalFixtureError.staleBaseline }
            pending = bytes
            if let gate = stageGate {
                stageGate = nil
                await gate.hold()
            }
            if failAfterStage { failAfterStage = false; throw RenewalFixtureError.injected }
        }
        func begin(expected: AuthorityRenewalCheckpoint, pending: AuthorityRenewalCheckpoint) async throws {
            guard state == expected else { throw RenewalFixtureError.staleBaseline }
            state = pending
            if let gate = beginGate {
                beginGate = nil
                await gate.hold()
            }
            if failAfterBegin { failAfterBegin = false; throw RenewalFixtureError.injected }
        }
        func installJournal(_ bytes: Data) async throws {
            journal = bytes
            if let gate = installGate {
                installGate = nil
                await gate.hold()
            }
            if failAfterInstall { failAfterInstall = false; throw RenewalFixtureError.injected }
        }
        func finalize(expected: AuthorityRenewalCheckpoint, digest: Data) async throws {
            if let competingCheckpoint { state = competingCheckpoint }
            guard state == expected else { throw RenewalFixtureError.staleBaseline }
            state = .stable(digest: digest)
            if let gate = finalizeGate {
                finalizeGate = nil
                await gate.hold()
            }
            if failAfterFinalize { failAfterFinalize = false; throw RenewalFixtureError.injected }
        }
    }

    private actor BlockingRecoveryStorageFixture: AuthorityRenewalRecoveryStorage {
        private var started = false
        private var startWaiter: CheckedContinuation<Void, Never>?
        private var checkpointWaiter: CheckedContinuation<AuthorityRenewalCheckpoint, Never>?

        func checkpoint() async -> AuthorityRenewalCheckpoint {
            await withCheckedContinuation { continuation in
                checkpointWaiter = continuation
                started = true
                startWaiter?.resume()
                startWaiter = nil
            }
        }
        func waitUntilStarted() async {
            if started { return }
            await withCheckedContinuation { startWaiter = $0 }
        }
        func release() {
            checkpointWaiter?.resume(returning: .stable(digest: nil))
            checkpointWaiter = nil
        }
        func currentJournal() -> Data? { nil }
        func pendingArtifact() -> Data? { nil }
        func stageArtifact(_ bytes: Data) throws { throw RenewalFixtureError.injected }
        func begin(expected: AuthorityRenewalCheckpoint, pending: AuthorityRenewalCheckpoint) throws { throw RenewalFixtureError.injected }
        func installJournal(_ bytes: Data) throws { throw RenewalFixtureError.injected }
        func finalize(expected: AuthorityRenewalCheckpoint, digest: Data) throws { throw RenewalFixtureError.injected }
    }

    private actor FixtureCheckpointStore {
        private var state: AuthorityRenewalCheckpoint
        init(_ state: AuthorityRenewalCheckpoint) { self.state = state }
        func read() -> AuthorityRenewalCheckpoint { state }
        func replace(expected: AuthorityRenewalCheckpoint, with replacement: AuthorityRenewalCheckpoint) throws {
            guard state == expected else { throw RenewalFixtureError.staleBaseline }
            state = replacement
        }
    }

    /// Temporary-file fixture only. It provides no process lock, protected
    /// checkpoint persistence, or power-loss durability guarantees.
    private actor FileRecoveryStorageFixture: AuthorityRenewalRecoveryStorage {
        let checkpointStore: FixtureCheckpointStore
        let journalURL: URL
        let artifactURL: URL
        let failBeforeInstall: Bool
        private var stageGate: LeaseTestGate?

        init(checkpointStore: FixtureCheckpointStore, journalURL: URL, artifactURL: URL,
             failBeforeInstall: Bool = false, stageGate: LeaseTestGate? = nil) {
            self.checkpointStore = checkpointStore
            self.journalURL = journalURL
            self.artifactURL = artifactURL
            self.failBeforeInstall = failBeforeInstall
            self.stageGate = stageGate
        }
        func checkpoint() async -> AuthorityRenewalCheckpoint { await checkpointStore.read() }
        func currentJournal() throws -> Data? {
            guard FileManager.default.fileExists(atPath: journalURL.path) else { return nil }
            return try Data(contentsOf: journalURL)
        }
        func pendingArtifact() throws -> Data? {
            guard FileManager.default.fileExists(atPath: artifactURL.path) else { return nil }
            return try Data(contentsOf: artifactURL)
        }
        func stageArtifact(_ bytes: Data) async throws {
            let state = AuthorityRenewalCheckpoint.pending(previous: nil, next: Data(SHA256.hash(data: bytes)))
            try AuthorityRenewalPendingArtifact.stage(bytes, at: artifactURL, checkpoint: state)
            if let gate = stageGate {
                stageGate = nil
                await gate.hold()
            }
        }
        func begin(expected: AuthorityRenewalCheckpoint, pending: AuthorityRenewalCheckpoint) async throws {
            try await checkpointStore.replace(expected: expected, with: pending)
        }
        func installJournal(_ bytes: Data) throws {
            if failBeforeInstall { throw RenewalFixtureError.injected }
            try bytes.write(to: journalURL, options: .atomic)
        }
        func finalize(expected: AuthorityRenewalCheckpoint, digest: Data) async throws {
            try await checkpointStore.replace(expected: expected, with: .stable(digest: digest))
        }
    }

    private struct FixtureRenewalTransport: CredentialRenewalTransport {
        let authority: AuthorityTrustStateCoordinator
        var offline = false
        func request(_ request: CredentialRenewalRequest, now: Date) async throws -> CredentialRenewalResponse {
            guard !offline else { throw RenewalFixtureError.injected }
            return try await authority.stageRenewal(request, validity: 300, now: now)
        }
        func confirm(_ request: CredentialRenewalRequest, confirmation: CredentialRenewalConfirmation,
                     now: Date) async throws -> CredentialRenewalPublishedTrust {
            guard !offline else { throw RenewalFixtureError.injected }
            _ = try await authority.activateRenewal(request, confirmation: confirmation, now: now)
            return try await authority.renewalPublishedTrust(request, confirmation: confirmation, now: now)
        }
    }

    private actor PausedAccessRenewalTransport: CredentialRenewalTransport {
        let authority: AuthorityTrustStateCoordinator
        let gate: LeaseTestGate
        private(set) var requests = 0
        private(set) var confirmations = 0
        private(set) var stagedResponse: CredentialRenewalResponse?
        private var shouldPause = true
        init(authority: AuthorityTrustStateCoordinator, gate: LeaseTestGate) {
            self.authority = authority
            self.gate = gate
        }
        func request(_ request: CredentialRenewalRequest, now: Date) async throws -> CredentialRenewalResponse {
            requests += 1
            if shouldPause {
                shouldPause = false
                await gate.hold()
            }
            let response = try await authority.stageRenewal(request, validity: 300, now: now)
            stagedResponse = response
            return response
        }
        func confirm(_ request: CredentialRenewalRequest, confirmation: CredentialRenewalConfirmation,
                     now: Date) async throws -> CredentialRenewalPublishedTrust {
            confirmations += 1
            _ = try await authority.activateRenewal(request, confirmation: confirmation, now: now)
            return try await authority.renewalPublishedTrust(request, confirmation: confirmation, now: now)
        }
    }

    private actor PausedConfirmationTransport: CredentialRenewalTransport {
        let authority: AuthorityTrustStateCoordinator
        let gate: LeaseTestGate
        init(authority: AuthorityTrustStateCoordinator, gate: LeaseTestGate) {
            self.authority = authority
            self.gate = gate
        }
        func request(_ request: CredentialRenewalRequest, now: Date) async throws -> CredentialRenewalResponse {
            try await authority.stageRenewal(request, validity: 300, now: now)
        }
        func confirm(_ request: CredentialRenewalRequest, confirmation: CredentialRenewalConfirmation,
                     now: Date) async throws -> CredentialRenewalPublishedTrust {
            _ = try await authority.activateRenewal(request, confirmation: confirmation, now: now)
            let published = try await authority.renewalPublishedTrust(request, confirmation: confirmation, now: now)
            await gate.hold()
            return published
        }
    }

    private actor FixtureRenewalInstaller: CredentialRenewalInstalling {
        private var trust: CredentialRenewalPublishedTrust
        private(set) var credential: NodeCredential
        private var failOnce = true
        private let failAfterCommit: Bool

        init(trust: CredentialRenewalPublishedTrust, credential: NodeCredential, failAfterCommit: Bool) {
            self.trust = trust
            self.credential = credential
            self.failAfterCommit = failAfterCommit
        }

        func currentTrust() -> CredentialRenewalPublishedTrust { trust }
        func install(_ credential: NodeCredential, trust proposed: CredentialRenewalPublishedTrust,
                     replacing baseline: CredentialRenewalPublishedTrust, request: CredentialRenewalRequest,
                     response: CredentialRenewalResponse, authorityPublicKey: Data,
                     now: @Sendable () -> Date) throws {
            if trust == proposed && self.credential == credential { return }
            guard trust == baseline else { throw RenewalFixtureError.staleBaseline }
            if failOnce && !failAfterCommit {
                failOnce = false
                throw RenewalFixtureError.injected
            }
            trust = proposed
            self.credential = credential
            if failOnce {
                failOnce = false
                throw RenewalFixtureError.injected
            }
        }
    }

    private actor FixtureStepStorage: CredentialRenewalStepStorage {
        private var state: CredentialRenewalStoredState
        private let competingState: CredentialRenewalStoredState?
        private var failures: [CredentialRenewalInstallationState.Step] = [.installMembership, .installRevocations, .installCredential]
        init(_ state: CredentialRenewalStoredState, competingState: CredentialRenewalStoredState? = nil,
             injectFailures: Bool = true) {
            self.state = state
            self.competingState = competingState
            if !injectFailures { failures = [] }
        }
        func read() -> CredentialRenewalStoredState { state }
        func supplyRevocations(_ snapshot: CredentialRevocationSnapshot) {
            state = .init(credential: state.credential,
                          trust: .init(membership: state.trust.membership, revocations: snapshot))
        }
        func apply(_ step: CredentialRenewalInstallationState.Step, expected: CredentialRenewalStoredState,
                   replacement: NodeCredential, target: CredentialRenewalPublishedTrust,
                   validateAtCommit: @Sendable (CredentialRenewalStoredState) throws -> Void) throws {
            if let competingState { state = competingState }
            try validateAtCommit(state)
            guard state == expected else { throw RenewalFixtureError.staleBaseline }
            switch step {
            case .installMembership:
                state = .init(credential: state.credential,
                    trust: .init(membership: target.membership, revocations: state.trust.revocations))
            case .installRevocations:
                state = .init(credential: state.credential,
                    trust: .init(membership: state.trust.membership, revocations: target.revocations))
            case .installCredential:
                state = .init(credential: replacement, trust: state.trust)
            case .complete:
                throw RenewalFixtureError.injected
            }
            if let index = failures.firstIndex(of: step) {
                failures.remove(at: index)
                throw RenewalFixtureError.injected
            }
        }
    }

    private actor BlockingStepReadStorage: CredentialRenewalStepStorage {
        let underlying: FixtureStepStorage
        let gate: LeaseTestGate

        init(_ state: CredentialRenewalStoredState, gate: LeaseTestGate) {
            underlying = FixtureStepStorage(state)
            self.gate = gate
        }
        func read() async -> CredentialRenewalStoredState {
            let state = await underlying.read()
            await gate.hold()
            return state
        }
        func apply(_ step: CredentialRenewalInstallationState.Step, expected: CredentialRenewalStoredState,
                   replacement: NodeCredential, target: CredentialRenewalPublishedTrust,
                   validateAtCommit: @Sendable (CredentialRenewalStoredState) throws -> Void) async throws {
            try await underlying.apply(step, expected: expected, replacement: replacement,
                                       target: target, validateAtCommit: validateAtCommit)
        }
    }

    private actor BlockingStepCommitStorage: CredentialRenewalStepStorage {
        let underlying: FixtureStepStorage
        let gate: LeaseTestGate

        init(_ state: CredentialRenewalStoredState, gate: LeaseTestGate) {
            underlying = FixtureStepStorage(state)
            self.gate = gate
        }
        func read() async -> CredentialRenewalStoredState { await underlying.read() }
        func apply(_ step: CredentialRenewalInstallationState.Step, expected: CredentialRenewalStoredState,
                   replacement: NodeCredential, target: CredentialRenewalPublishedTrust,
                   validateAtCommit: @Sendable (CredentialRenewalStoredState) throws -> Void) async throws {
            await gate.hold()
            try await underlying.apply(step, expected: expected, replacement: replacement,
                                       target: target, validateAtCommit: validateAtCommit)
        }
    }

    private actor BlockingStepAfterCommitStorage: CredentialRenewalStepStorage {
        let underlying: FixtureStepStorage
        let gate: LeaseTestGate

        init(_ state: CredentialRenewalStoredState, gate: LeaseTestGate) {
            underlying = FixtureStepStorage(state, injectFailures: false)
            self.gate = gate
        }
        func read() async -> CredentialRenewalStoredState { await underlying.read() }
        func apply(_ step: CredentialRenewalInstallationState.Step, expected: CredentialRenewalStoredState,
                   replacement: NodeCredential, target: CredentialRenewalPublishedTrust,
                   validateAtCommit: @Sendable (CredentialRenewalStoredState) throws -> Void) async throws {
            try await underlying.apply(step, expected: expected, replacement: replacement,
                                       target: target, validateAtCommit: validateAtCommit)
            await gate.hold()
        }
    }

    /// Temporary trust files plus a simulated credential store; test-only.
    private actor FileStepStorageFixture: CredentialRenewalStepStorage {
        let membershipURL: URL
        let revocationsURL: URL
        private var credential: NodeCredential
        private var failures: [CredentialRenewalInstallationState.Step] = [.installMembership, .installRevocations, .installCredential]
        private var firstWriteGate: LeaseTestGate?

        init(root: URL, credential: NodeCredential, trust: CredentialRenewalPublishedTrust,
             firstWriteGate: LeaseTestGate? = nil) throws {
            membershipURL = root.appendingPathComponent("device-membership.json")
            revocationsURL = root.appendingPathComponent("device-revocations.json")
            self.credential = credential
            self.firstWriteGate = firstWriteGate
            try ProfileMembershipWireCodec.encode(trust.membership).write(to: membershipURL, options: .atomic)
            try CredentialFiles.saveRevocationSnapshot(trust.revocations, to: revocationsURL)
        }
        func read() throws -> CredentialRenewalStoredState {
            let membership = try ProfileMembershipWireCodec.decode(Data(contentsOf: membershipURL))
            let revocations = try CredentialFiles.loadRevocationSnapshot(from: revocationsURL)
            return .init(credential: credential, trust: .init(membership: membership, revocations: revocations))
        }
        func apply(_ step: CredentialRenewalInstallationState.Step, expected: CredentialRenewalStoredState,
                   replacement: NodeCredential, target: CredentialRenewalPublishedTrust,
                   validateAtCommit: @Sendable (CredentialRenewalStoredState) throws -> Void) async throws {
            let current = try read()
            try validateAtCommit(current)
            guard current == expected else { throw RenewalFixtureError.staleBaseline }
            switch step {
            case .installMembership:
                try ProfileMembershipWireCodec.encode(target.membership).write(to: membershipURL, options: .atomic)
            case .installRevocations:
                try CredentialFiles.saveRevocationSnapshot(target.revocations, to: revocationsURL)
            case .installCredential:
                credential = replacement
            case .complete:
                throw RenewalFixtureError.injected
            }
            if let gate = firstWriteGate {
                firstWriteGate = nil
                await gate.hold()
            }
            if let index = failures.firstIndex(of: step) {
                failures.remove(at: index)
                throw RenewalFixtureError.injected
            }
        }
    }

    private struct FixtureTrustRefresher: CredentialRenewalTrustRefreshing {
        let refreshController: RevocationRefreshController
        let revocationStore: FileRevocationSnapshotStore
        let storage: FixtureStepStorage
        let authorityPublicKey: Data
        let now: Date
        func refresh() async throws {
            let before = await storage.read()
            _ = try await refreshController.restorePersistedSnapshot()
            guard case .activated = await refreshController.refreshNow(trigger: .startup),
                  let snapshot = try revocationStore.loadSnapshot() else { throw RenewalFixtureError.injected }
            _ = try LANHandshakeAuthenticator.validatedRevokedCredentialIDs(in: snapshot,
                trustedAuthorityPublicKey: authorityPublicKey, now: now)
            try CredentialRenewalRevocationRefreshVerifier.verify(previous: before.trust.revocations, candidate: snapshot,
                authorityPublicKey: authorityPublicKey, now: now)
            await storage.supplyRevocations(snapshot)
        }
    }

    @Test("Concurrent access renewal recovery stays exclusive and cancellation preserves the request")
    func cancelledConcurrentAccessRecovery() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let authority = CredentialAuthority()
        let network = NetworkID()
        let identity = NodeIdentity()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try await AuthorityTrustStateCoordinator.open(authority: authority, networkID: network,
            environment: "test", ledgerURL: root.appendingPathComponent("authority.json"), now: now)
        let original = try authority.issue(nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: network, environment: "test", validity: 120, serviceScopes: ["lan"], now: now)
        try await server.approve(credential: original, certificatePublicKey: identity.publicKeyRepresentation, now: now)
        let baseline = CredentialRenewalPublishedTrust(membership: await server.membershipSnapshot(),
                                                        revocations: await server.revocationSnapshot())
        let store = try PendingCredentialRenewalStore.open(fileURL: root.appendingPathComponent("pending.json"),
                                                            networkID: network, nodeID: identity.nodeID)
        let request = try CredentialRenewalRequest.signed(credential: original, identity: identity, requestID: UUID())
        try await store.stage(request)
        let gate = LeaseTestGate()
        let transport = PausedAccessRenewalTransport(authority: server, gate: gate)
        let installer = FixtureRenewalInstaller(trust: baseline, credential: original, failAfterCommit: false)
        let recovery = CredentialRenewalRecoveryCoordinator(store: store, identity: identity,
            authorityPublicKey: authority.publicKeyRepresentation, transport: transport, installer: installer)
        let profileID = NetworkProfileID()
        let first = Task {
            try await CredentialTrustMutationLease.withAsyncLease(lockRoot: root, profileID: profileID) {
                try await recovery.resume(now: { now })
            }
        }
        await gate.waitUntilEntered()
        await #expect(throws: AuthorityLedgerLease.Failure.alreadyOwned) {
            try await CredentialRenewalExclusiveRecovery.resume(lockRoot: root, profileID: profileID,
                pendingURL: root.appendingPathComponent("pending.json"), networkID: network, identity: identity,
                authorityPublicKey: authority.publicKeyRepresentation,
                transport: FixtureRenewalTransport(authority: server), installer: installer, now: { now })
        }
        await #expect(throws: CredentialRenewalRecoveryCoordinator.Error.busy) {
            try await recovery.resume(now: { now })
        }
        first.cancel()
        await #expect(throws: CredentialRenewalRecoveryCoordinator.Error.busy) {
            try await recovery.resume(now: { now })
        }
        await gate.release()
        await #expect(throws: CancellationError.self) { try await first.value }
        #expect(await transport.requests == 1)
        #expect(await transport.confirmations == 0)
        #expect(await store.pending() == request)
        #expect(await installer.credential == original)
        #expect(await server.membershipSnapshot() == baseline.membership)
        // Recreate the stores and coordinator before retrying the staged decision.
        let staged = try #require(await transport.stagedResponse)
        let restoredAuthority = try await AuthorityTrustStateCoordinator.open(authority: authority, networkID: network,
            environment: "test", ledgerURL: root.appendingPathComponent("authority.json"), now: now)
        let restoredResponse = try await restoredAuthority.stageRenewal(request, validity: 300, now: now)
        #expect(restoredResponse == staged)
        await #expect(throws: RenewalFixtureError.injected) {
            try await CredentialRenewalExclusiveRecovery.resume(lockRoot: root, profileID: profileID,
                pendingURL: root.appendingPathComponent("pending.json"), networkID: network, identity: identity,
                authorityPublicKey: authority.publicKeyRepresentation,
                transport: FixtureRenewalTransport(authority: restoredAuthority), installer: installer, now: { now })
        }
        let restoredStore = try PendingCredentialRenewalStore.open(fileURL: root.appendingPathComponent("pending.json"),
                                                                    networkID: network, nodeID: identity.nodeID)
        #expect(await restoredStore.pending() == request)
        try await CredentialRenewalExclusiveRecovery.resume(lockRoot: root, profileID: profileID,
            pendingURL: root.appendingPathComponent("pending.json"), networkID: network, identity: identity,
            authorityPublicKey: authority.publicKeyRepresentation,
            transport: FixtureRenewalTransport(authority: restoredAuthority), installer: installer, now: { now })
        let completedStore = try PendingCredentialRenewalStore.open(fileURL: root.appendingPathComponent("pending.json"),
                                                                     networkID: network, nodeID: identity.nodeID)
        #expect(await completedStore.pending() == nil)
        #expect(await installer.credential != original)
        #expect(await transport.requests == 1)
        #expect(await transport.confirmations == 0)
    }

    @Test("Access recovery resumes after cancellation following authority activation")
    func cancelledAfterAuthorityActivation() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let authority = CredentialAuthority()
        let network = NetworkID()
        let identity = NodeIdentity()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledgerURL = root.appendingPathComponent("authority.json")
        let pendingURL = root.appendingPathComponent("pending.json")
        let server = try await AuthorityTrustStateCoordinator.open(authority: authority, networkID: network,
            environment: "test", ledgerURL: ledgerURL, now: now)
        let original = try authority.issue(nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: network, environment: "test", validity: 120, serviceScopes: ["lan"], now: now)
        try await server.approve(credential: original, certificatePublicKey: identity.publicKeyRepresentation, now: now)
        let baseline = CredentialRenewalPublishedTrust(membership: await server.membershipSnapshot(),
                                                        revocations: await server.revocationSnapshot())
        let store = try PendingCredentialRenewalStore.open(fileURL: pendingURL, networkID: network, nodeID: identity.nodeID)
        let request = try CredentialRenewalRequest.signed(credential: original, identity: identity, requestID: UUID())
        try await store.stage(request)
        let installer = FixtureRenewalInstaller(trust: baseline, credential: original, failAfterCommit: false)
        let gate = LeaseTestGate()
        let recovery = CredentialRenewalRecoveryCoordinator(store: store, identity: identity,
            authorityPublicKey: authority.publicKeyRepresentation,
            transport: PausedConfirmationTransport(authority: server, gate: gate), installer: installer)
        let first = Task { try await recovery.resume(now: { now }) }
        await gate.waitUntilEntered()
        let activatedMembership = await server.membershipSnapshot()
        #expect(activatedMembership != baseline.membership)
        first.cancel()
        await gate.release()
        await #expect(throws: CancellationError.self) { try await first.value }
        #expect(await store.pending() == request)
        #expect(await installer.credential == original)

        let restoredAuthority = try await AuthorityTrustStateCoordinator.open(authority: authority, networkID: network,
            environment: "test", ledgerURL: ledgerURL, now: now)
        let restoredStore = try PendingCredentialRenewalStore.open(fileURL: pendingURL,
                                                                    networkID: network, nodeID: identity.nodeID)
        let retry = CredentialRenewalRecoveryCoordinator(store: restoredStore, identity: identity,
            authorityPublicKey: authority.publicKeyRepresentation,
            transport: FixtureRenewalTransport(authority: restoredAuthority), installer: installer)
        await #expect(throws: RenewalFixtureError.injected) { try await retry.resume(now: { now }) }
        #expect(await restoredStore.pending() == request)
        try await retry.resume(now: { now })
        #expect(await restoredStore.pending() == nil)
        #expect(await installer.credential != original)
        #expect(await restoredAuthority.membershipSnapshot() == activatedMembership)
    }

    @Test("Renewal resumes after failed or ambiguously committed installation")
    func renewalRecoveryCoordinator() async throws {
        for failAfterCommit in [false, true] {
            let now = Date(timeIntervalSince1970: 2_000_000_000)
            let authority = CredentialAuthority()
            let network = NetworkID()
            let identity = NodeIdentity()
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let server = try await AuthorityTrustStateCoordinator.open(authority: authority, networkID: network,
                environment: "test", ledgerURL: root.appendingPathComponent("authority.json"), now: now)
            let original = try authority.issue(nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
                networkID: network, environment: "test", validity: 120, serviceScopes: ["lan"], now: now)
            try await server.approve(credential: original, certificatePublicKey: identity.publicKeyRepresentation, now: now)
            let baseline = CredentialRenewalPublishedTrust(membership: await server.membershipSnapshot(),
                                                            revocations: await server.revocationSnapshot())
            let installer = FixtureRenewalInstaller(trust: baseline, credential: original, failAfterCommit: failAfterCommit)
            let path = root.appendingPathComponent("pending.json")
            let store = try PendingCredentialRenewalStore.open(fileURL: path, networkID: network, nodeID: identity.nodeID)
            let request = try CredentialRenewalRequest.signed(credential: original, identity: identity, requestID: UUID())
            try await store.stage(request)
            try await store.stageBaseline(baseline, trustedAuthorityPublicKey: authority.publicKeyRepresentation, now: now)
            #expect(try await store.verifiedBaseline(trustedAuthorityPublicKey: authority.publicKeyRepresentation, now: now) == baseline)
            let offline = CredentialRenewalRecoveryCoordinator(store: store, identity: identity,
                authorityPublicKey: authority.publicKeyRepresentation,
                transport: FixtureRenewalTransport(authority: server, offline: true), installer: installer)
            await #expect(throws: RenewalFixtureError.injected) { try await offline.resume(now: { now }) }
            #expect(await store.pending() == request)
            #expect(await installer.credential == original)
            #expect(await server.membershipSnapshot() == baseline.membership)
            let handler = CredentialRenewalHTTPHandler(authority: server, validity: 300, clock: { now })
            let malformed = await handler.handle(.init(method: "POST", path: CredentialRenewalWire.requestPath,
                headers: ["Content-Type": "application/json"], body: Data("{} ".utf8)))
            #expect(malformed.statusCode == 400)
            let oversized = await handler.handle(.init(method: "POST", path: CredentialRenewalWire.requestPath,
                headers: ["Content-Type": "application/json"],
                body: Data(repeating: 0, count: CredentialRenewalWire.maximumMessageBytes + 1)))
            #expect(oversized.statusCode == 413)
            let transport = CredentialRenewalHTTPClient(transport: LoopbackRenewalHTTP(handler: handler))
            let first = CredentialRenewalRecoveryCoordinator(store: store, identity: identity,
                authorityPublicKey: authority.publicKeyRepresentation, transport: transport, installer: installer)
            await #expect(throws: RenewalFixtureError.injected) { try await first.resume(now: { now }) }
            #expect(await store.pending() == request)
            if !failAfterCommit { #expect(await installer.credential == original) }
            let reopened = try PendingCredentialRenewalStore.open(fileURL: path, networkID: network, nodeID: identity.nodeID)
            #expect(try await reopened.verifiedBaseline(trustedAuthorityPublicKey: authority.publicKeyRepresentation, now: now) == baseline)
            let retry = CredentialRenewalRecoveryCoordinator(store: reopened, identity: identity,
                authorityPublicKey: authority.publicKeyRepresentation, transport: transport, installer: installer)
            try await retry.resume(now: { now })
            #expect(await reopened.pending() == nil)
            let installed = await installer.credential
            #expect(installed != original)
            #expect(await installer.currentTrust().membership.claims.records.first?.credential == installed)
        }
    }

    @Test("Authority ledger lease excludes another cooperating owner")
    func authorityLedgerLease() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("authority.lock")
        func holdLease() throws {
            let owner = try AuthorityLedgerLease(lockURL: path)
            _ = withExtendedLifetime(owner) {
                #expect(throws: AuthorityLedgerLease.Failure.alreadyOwned) {
                    _ = try AuthorityLedgerLease(lockURL: path)
                }
            }
        }
        try holdLease()
        #expect(FileManager.default.fileExists(atPath: path.path))
        let next = try AuthorityLedgerLease(lockURL: path)
        withExtendedLifetime(next) {}
        let link = root.appendingPathComponent("link.lock")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: path)
        #expect(throws: (any Error).self) { try AuthorityLedgerLease(lockURL: link) }
        let hardLink = root.appendingPathComponent("hard-link.lock")
        try FileManager.default.linkItem(at: path, to: hardLink)
        #expect(throws: AuthorityLedgerLease.Failure.invalidLockFile) {
            try AuthorityLedgerLease(lockURL: hardLink)
        }
        let fifo = root.appendingPathComponent("fifo.lock")
        let created = fifo.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return mkfifo(path, mode_t(0o600))
        }
        try #require(created == 0)
        #expect(throws: AuthorityLedgerLease.Failure.invalidLockFile) {
            try AuthorityLedgerLease(lockURL: fifo)
        }
    }

    @Test("Device trust mutation lease excludes competing profile writers")
    func deviceTrustMutationLease() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = NetworkProfileID()
        let otherProfile = NetworkProfileID()
        let trust = root.appendingPathComponent("disposable-trust.json")
        let before = Data("before".utf8)
        let after = Data("after".utf8)
        try before.write(to: trust)
        try CredentialTrustMutationLease.withLease(lockRoot: root, profileID: profile) {
            #expect(throws: AuthorityLedgerLease.Failure.alreadyOwned) {
                try CredentialTrustMutationLease.withLease(lockRoot: root, profileID: profile) {
                    try Data("competing".utf8).write(to: trust, options: .atomic)
                }
            }
            #expect(try Data(contentsOf: trust) == before)
            try CredentialTrustMutationLease.withLease(lockRoot: root, profileID: otherProfile) {}
            try after.write(to: trust, options: .atomic)
            #expect(throws: AuthorityLedgerLease.Failure.alreadyOwned) {
                try CredentialTrustMutationLease.withLease(lockRoot: root, profileID: profile) {}
            }
        }
        #expect(try Data(contentsOf: trust) == after)
        #expect(throws: RenewalFixtureError.injected) {
            try CredentialTrustMutationLease.withLease(lockRoot: root, profileID: profile) {
                throw RenewalFixtureError.injected
            }
        }
        try CredentialTrustMutationLease.withLease(lockRoot: root, profileID: profile) {}
    }

    @Test("Cancelled asynchronous trust mutation retains ownership until drained")
    func cancelledAsyncTrustMutationLease() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = NetworkProfileID()
        let gate = LeaseTestGate()
        let owner = Task {
            try await CredentialTrustMutationLease.withAsyncLease(lockRoot: root, profileID: profile) {
                await gate.hold()
                try Task.checkCancellation()
            }
        }
        await gate.waitUntilEntered()
        owner.cancel()
        #expect(throws: AuthorityLedgerLease.Failure.alreadyOwned) {
            try CredentialTrustMutationLease.withLease(lockRoot: root, profileID: profile) {}
        }
        await gate.release()
        await #expect(throws: CancellationError.self) { try await owner.value }
        try CredentialTrustMutationLease.withLease(lockRoot: root, profileID: profile) {}
    }

    #if os(macOS)
    @Test("Device trust lease excludes a separate writer across profile replacement")
    func deviceTrustLeaseAcrossProcessesAndProfileReplacement() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let lockRoot = root.appendingPathComponent("locks")
        let profileRoot = root.appendingPathComponent("profile")
        let movedProfile = root.appendingPathComponent("old-profile")
        try FileManager.default.createDirectory(at: lockRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: profileRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = NetworkProfileID()
        let lockPath = CredentialTrustMutationLease.lockURL(lockRoot: lockRoot, profileID: profile)
        let trustPath = profileRoot.appendingPathComponent("trust.json")
        try Data("old".utf8).write(to: trustPath)

        func attemptFromChild() throws -> Int32 {
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
            // The child writes only after independently obtaining the same lock.
            child.arguments = ["-e", "open(my $f, '+<', $ARGV[0]) or exit 3; flock($f, 6) or exit 2; open(my $o, '>', $ARGV[1]) or exit 4; print $o 'child'; close($o) or exit 5; exit 0;", lockPath.path, trustPath.path]
            try child.run()
            child.waitUntilExit()
            return child.terminationStatus
        }

        try CredentialTrustMutationLease.withLease(lockRoot: lockRoot, profileID: profile) {
            #expect(try attemptFromChild() == 2)
            try FileManager.default.moveItem(at: profileRoot, to: movedProfile)
            try FileManager.default.createDirectory(at: profileRoot, withIntermediateDirectories: true)
            try Data("replacement".utf8).write(to: trustPath)
            #expect(try attemptFromChild() == 2)
            #expect(try Data(contentsOf: trustPath) == Data("replacement".utf8))
            #expect(try Data(contentsOf: movedProfile.appendingPathComponent("trust.json")) == Data("old".utf8))
        }
        #expect(try attemptFromChild() == 0)
        #expect(try Data(contentsOf: trustPath) == Data("child".utf8))
    }

    @Test("Authority ledger lease excludes a cooperating separate process")
    func authorityLedgerLeaseAcrossProcesses() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("authority.lock")
        func attemptFromChild() throws -> Int32 {
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
            // The child independently opens the same permanent inode and tries
            // the same nonblocking advisory lock, without a shell or polling.
            child.arguments = ["-e", "open(my $f, '+<', $ARGV[0]) or exit 3; flock($f, 6) or exit 2; exit 0;", path.path]
            try child.run()
            child.waitUntilExit()
            return child.terminationStatus
        }
        func holdLease() throws {
            let owner = try AuthorityLedgerLease(lockURL: path)
            let status = try attemptFromChild()
            withExtendedLifetime(owner) { #expect(status == 2) }
        }
        try holdLease()
        #expect(try attemptFromChild() == 0)
    }
    #endif

    @Test("Replacing the authority lock file bypasses the prototype lease")
    func replacedAuthorityLockFileCharacterization() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("authority.lock")
        let displaced = root.appendingPathComponent("displaced.lock")
        let original = try AuthorityLedgerLease(lockURL: path)
        try FileManager.default.moveItem(at: path, to: displaced)
        // This demonstrates why a stable, protected lock directory is required:
        // the new pathname names a different inode, despite the original lock.
        let replacement = try AuthorityLedgerLease(lockURL: path)
        withExtendedLifetime((original, replacement)) {
            #expect(throws: AuthorityLedgerLease.Failure.alreadyOwned) {
                _ = try AuthorityLedgerLease(lockURL: path)
            }
            #expect(throws: AuthorityLedgerLease.Failure.alreadyOwned) {
                _ = try AuthorityLedgerLease(lockURL: displaced)
            }
        }
    }

    #if os(macOS)
    @Test("Exclusive authority coordinator excludes a separate cooperating writer")
    func exclusiveCoordinatorExcludesSeparateProcess() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = root.appendingPathComponent("trust.json")
        let profile = NetworkProfileID()
        let lock = AuthorityLedgerLease.lockURL(authoritiesRoot: root, profileID: profile)
        let authority = CredentialAuthority()
        let network = NetworkID()
        weak var observedCoordinator: AuthorityTrustStateCoordinator?

        func attemptChild() throws -> Int32 {
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
            child.arguments = ["-e", "my $path = $ARGV[0] . '/.authority-' . lc($ARGV[1]) . '.owner.lock'; open(my $f, '+<', $path) or exit 3; flock($f, 6) or exit 2; exit 0;", root.path, profile.rawValue.uuidString]
            try child.run()
            child.waitUntilExit()
            return child.terminationStatus
        }

        func useCoordinator() async throws {
            let owner = try await AuthorityTrustStateCoordinator.openExclusively(
                authority: authority, networkID: network, environment: "test",
                ledgerURL: ledger, lockURL: lock, now: now
            )
            observedCoordinator = owner
            #expect(try attemptChild() == 2)
            try await owner.renameNetwork(to: "Updated", now: now)
            #expect(try attemptChild() == 2)
            #expect(await owner.membershipSnapshot().claims.networkDisplayName == "Updated")
        }
        try await useCoordinator()
        for _ in 0..<200 {
            if observedCoordinator == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(observedCoordinator == nil)
        #expect(try attemptChild() == 0)
        let reopened = try await AuthorityTrustStateCoordinator.openExclusively(
            authority: authority, networkID: network, environment: "test",
            ledgerURL: ledger, lockURL: lock, now: now
        )
        #expect(await reopened.membershipSnapshot().claims.networkDisplayName == "Updated")
    }
    #endif

    @Test("Exclusive coordinator retains its lease until released")
    func exclusiveCoordinatorLease() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let authority = CredentialAuthority()
        let network = NetworkID()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("trust.json")
        let lockURL = AuthorityLedgerLease.lockURL(for: path)
        let alias = root.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        defer { try? FileManager.default.removeItem(at: alias) }
        weak var observedCoordinator: AuthorityTrustStateCoordinator?
        func holdCoordinator() async throws {
            let owner = try await AuthorityTrustStateCoordinator.openExclusively(authority: authority,
                networkID: network, environment: "test", ledgerURL: path, lockURL: lockURL, now: now)
            observedCoordinator = owner
            // Rotation promotes a new ledger inode at this path. The separate
            // lock inode must remain held across an atomic file replacement.
            let ledgerBytes = try Data(contentsOf: path)
            try ledgerBytes.write(to: path, options: .atomic)
            await #expect(throws: AuthorityLedgerLease.Failure.alreadyOwned) {
                try await AuthorityTrustStateCoordinator.openExclusively(authority: authority,
                    networkID: network, environment: "test", ledgerURL: alias.appendingPathComponent("trust.json"),
                    lockURL: AuthorityLedgerLease.lockURL(for: alias.appendingPathComponent("trust.json")), now: now)
            }
            #expect(await owner.membershipSnapshot().claims.records.isEmpty)
        }
        try await holdCoordinator()
        for _ in 0..<200 {
            if observedCoordinator == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(observedCoordinator == nil)
        // A failed open must release its lease so the correct authority can
        // subsequently open the same untouched ledger.
        await #expect(throws: RevocationVerificationError.wrongIssuer) {
            try await AuthorityTrustStateCoordinator.openExclusively(authority: CredentialAuthority(),
                networkID: network, environment: "test", ledgerURL: path, lockURL: lockURL, now: now)
        }
        let next = try await AuthorityTrustStateCoordinator.openExclusively(authority: authority,
            networkID: network, environment: "test", ledgerURL: path, lockURL: lockURL, now: now)
        #expect(await next.membershipSnapshot().claims.records.isEmpty)
    }

    @Test("Moving an authority bundle can bypass a lock stored inside it")
    func movingBundleChangesLeaseInode() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let bundle = root.appendingPathComponent("bundle")
        let moved = root.appendingPathComponent("moved")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = bundle.appendingPathComponent("trust.json")
        let first = try AuthorityLedgerLease(lockURL: AuthorityLedgerLease.lockURL(for: ledger))
        try FileManager.default.moveItem(at: bundle, to: moved)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        // Both leases can coexist because the replacement directory contains a
        // different lock inode. This is a characterization, not safe handoff.
        let second = try AuthorityLedgerLease(lockURL: AuthorityLedgerLease.lockURL(for: ledger))
        withExtendedLifetime((first, second)) {}
    }

    @Test("A stable external lease continues to exclude owners across bundle replacement")
    func externalLeaseSurvivesBundleMove() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let profile = NetworkProfileID()
        let location = AuthorityOwnershipLocation(authoritiesRoot: root, profileID: profile)
        let bundle = location.bundleURL
        let moved = root.appendingPathComponent("moved")
        let lock = location.lockURL
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = try AuthorityLedgerLease(lockURL: lock)
        let otherLock = AuthorityLedgerLease.lockURL(authoritiesRoot: root, profileID: NetworkProfileID())
        let other = try AuthorityLedgerLease(lockURL: otherLock)
        try FileManager.default.moveItem(at: bundle, to: moved)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        _ = withExtendedLifetime((owner, other)) {
            #expect(throws: AuthorityLedgerLease.Failure.alreadyOwned) {
                _ = try AuthorityLedgerLease(lockURL: AuthorityLedgerLease.lockURL(authoritiesRoot: root, profileID: profile))
            }
        }
    }

    @Test("Authority location resolves an existing root alias to the same owner")
    func authorityLocationResolvesRootAlias() throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = parent.appendingPathComponent("authorities", isDirectory: true)
        let alias = parent.appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)

        let profile = NetworkProfileID()
        let direct = AuthorityOwnershipLocation(authoritiesRoot: root, profileID: profile)
        let throughAlias = AuthorityOwnershipLocation(authoritiesRoot: alias, profileID: profile)
        #expect(direct.bundleURL == throughAlias.bundleURL)
        #expect(direct.lockURL == throughAlias.lockURL)
        let owner = try AuthorityLedgerLease(lockURL: direct.lockURL)
        _ = withExtendedLifetime(owner) {
            #expect(throws: AuthorityLedgerLease.Failure.alreadyOwned) {
                _ = try AuthorityLedgerLease(lockURL: throughAlias.lockURL)
            }
        }
    }

    @Test("Authority location excludes a second coordinator until release")
    func authorityLocationExcludesSecondCoordinator() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let location = AuthorityOwnershipLocation(authoritiesRoot: root, profileID: NetworkProfileID())
        try FileManager.default.createDirectory(at: location.bundleURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let authority = CredentialAuthority()
        let network = NetworkID()
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        weak var observedCoordinator: AuthorityTrustStateCoordinator?

        func useOwner() async throws {
            let owner = try await AuthorityTrustStateCoordinator.openExclusively(
                authority: authority, networkID: network, environment: "test", location: location, now: now
            )
            observedCoordinator = owner
            await #expect(throws: AuthorityLedgerLease.Failure.alreadyOwned) {
                _ = try await AuthorityTrustStateCoordinator.openExclusively(
                    authority: authority, networkID: network, environment: "test", location: location, now: now
                )
            }
            try await owner.renameNetwork(to: "Owned", now: now)
        }
        try await useOwner()
        for _ in 0..<200 {
            if observedCoordinator == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(observedCoordinator == nil)
        let reopened = try await AuthorityTrustStateCoordinator.openExclusively(
            authority: authority, networkID: network, environment: "test", location: location, now: now
        )
        #expect(await reopened.membershipSnapshot().claims.networkDisplayName == "Owned")
    }

    @Test("Experimental authority identity rejects altered or unexpected claims")
    func experimentalAuthorityIdentityValidation() throws {
        let authority = CredentialAuthority()
        let network = NetworkID()
        let identity = try ExperimentalAuthorityIdentity.issue(authority: authority, networkID: network, environment: "test")
        let encoded = try JSONEncoder().encode(identity)
        let decoded = try JSONDecoder().decode(ExperimentalAuthorityIdentity.self, from: encoded)
        try decoded.verify(expectedKey: authority.publicKeyRepresentation, networkID: network, environment: "test")
        #expect(throws: (any Error).self) {
            try decoded.verify(expectedKey: authority.publicKeyRepresentation, networkID: NetworkID(), environment: "test")
        }
        #expect(throws: (any Error).self) {
            try decoded.verify(expectedKey: authority.publicKeyRepresentation, networkID: network, environment: "other")
        }
        #expect(throws: (any Error).self) {
            try decoded.verify(expectedKey: CredentialAuthority().publicKeyRepresentation, networkID: network, environment: "test")
        }
        let changed = ExperimentalAuthorityIdentity(
            claims: .init(version: 1, networkID: network, environment: "other", publicKey: authority.publicKeyRepresentation),
            signature: identity.signature
        )
        #expect(throws: (any Error).self) {
            try changed.verify(expectedKey: authority.publicKeyRepresentation, networkID: network, environment: "other")
        }
        let otherNetwork = NetworkID()
        let changedNetwork = ExperimentalAuthorityIdentity(
            claims: .init(version: 1, networkID: otherNetwork, environment: "test", publicKey: authority.publicKeyRepresentation),
            signature: identity.signature
        )
        #expect(throws: (any Error).self) {
            try changedNetwork.verify(expectedKey: authority.publicKeyRepresentation, networkID: otherNetwork, environment: "test")
        }
        let otherKey = CredentialAuthority().publicKeyRepresentation
        let changedKey = ExperimentalAuthorityIdentity(
            claims: .init(version: 1, networkID: network, environment: "test", publicKey: otherKey),
            signature: identity.signature
        )
        #expect(throws: (any Error).self) {
            try changedKey.verify(expectedKey: otherKey, networkID: network, environment: "test")
        }
        let unsupported = ExperimentalAuthorityIdentity(
            claims: .init(version: 2, networkID: network, environment: "test", publicKey: authority.publicKeyRepresentation),
            signature: identity.signature
        )
        #expect(throws: (any Error).self) {
            try unsupported.verify(expectedKey: authority.publicKeyRepresentation, networkID: network, environment: "test")
        }
    }

    @Test("File-backed identity staging survives modeled interruptions")
    func fileBackedIdentityUpdateModel() throws {
        typealias Failure = ExperimentalIdentityFiles.Failure
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let oldAuthority = CredentialAuthority()
        let newAuthority = CredentialAuthority()
        let network = NetworkID()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let old = try encoder.encode(ExperimentalAuthorityIdentity.issue(authority: oldAuthority, networkID: network, environment: "test"))
        let new = try encoder.encode(ExperimentalAuthorityIdentity.issue(authority: newAuthority, networkID: network, environment: "test"))
        let oldDigest = Data(SHA256.hash(data: old))
        let newDigest = Data(SHA256.hash(data: new))
        let transition = try ExperimentalIdentityTransition.issue(authority: oldAuthority, claims: .init(
            version: 1, operationID: UUID(), networkID: network, environment: "test",
            oldDigest: oldDigest, newDigest: newDigest, oldGeneration: 0, newGeneration: 1
        ))
        let currentURL = root.appendingPathComponent("identity.json")
        let stagedURL = root.appendingPathComponent("identity.pending")
        let transitionURL = root.appendingPathComponent("transition.json")

        // Baseline state is simulated independently in memory. Atomic writes here
        // do not prove power-loss durability or atomic baseline persistence.
        func restart(pending: Bool, finalized: Bool) throws -> Data {
            let baseline: ExperimentalIdentityFiles.Baseline = finalized ? .finalized(newDigest) :
                (pending ? .pending(old: oldDigest, new: newDigest) : .current(oldDigest))
            return try ExperimentalIdentityFiles.recover(directory: root, baseline: baseline,
                oldKey: oldAuthority.publicKeyRepresentation, newKey: newAuthority.publicKeyRepresentation,
                networkID: network, environment: "test", generation: 0)
        }

        try old.write(to: currentURL, options: .atomic)
        #expect(try restart(pending: false, finalized: false) == old)
        try ExperimentalIdentityFiles.stage(identity: new, transition: transition, directory: root)
        #expect(try restart(pending: false, finalized: false) == old)
        #expect(try restart(pending: true, finalized: false) == new)
        #expect(try restart(pending: true, finalized: false) == new)
        #expect(try restart(pending: false, finalized: true) == new)
        try old.write(to: currentURL, options: .atomic)
        #expect(throws: Failure.self) { try restart(pending: false, finalized: true) }
        try FileManager.default.removeItem(at: transitionURL)
        #expect(throws: (any Error).self) { try restart(pending: true, finalized: false) }
        #expect(try Data(contentsOf: currentURL) == old)
        try encoder.encode(transition).write(to: transitionURL, options: .atomic)
        try FileManager.default.removeItem(at: stagedURL)
        #expect(throws: (any Error).self) { try restart(pending: true, finalized: false) }
        #expect(try Data(contentsOf: currentURL) == old)
        try Data("corrupt".utf8).write(to: stagedURL, options: .atomic)
        #expect(throws: Failure.self) { try restart(pending: true, finalized: false) }
        #expect(try Data(contentsOf: currentURL) == old)
        try new.write(to: stagedURL, options: .atomic)
        try Data("corrupt".utf8).write(to: transitionURL, options: .atomic)
        #expect(throws: (any Error).self) { try restart(pending: true, finalized: false) }
        #expect(try Data(contentsOf: currentURL) == old)
        // Even an authorized digest must not make malformed promoted bytes a valid identity.
        let malformed = Data("not-an-identity".utf8)
        let malformedDigest = Data(SHA256.hash(data: malformed))
        let malformedTransition = try ExperimentalIdentityTransition.issue(authority: oldAuthority, claims: .init(
            version: 1, operationID: UUID(), networkID: network, environment: "test",
            oldDigest: oldDigest, newDigest: malformedDigest, oldGeneration: 0, newGeneration: 1))
        try malformed.write(to: currentURL, options: .atomic)
        try encoder.encode(malformedTransition).write(to: transitionURL, options: .atomic)
        #expect(throws: (any Error).self) {
            try ExperimentalIdentityFiles.recover(directory: root,
                baseline: .pending(old: oldDigest, new: malformedDigest),
                oldKey: oldAuthority.publicKeyRepresentation, newKey: newAuthority.publicKeyRepresentation,
                networkID: network, environment: "test", generation: 0)
        }
        #expect(try Data(contentsOf: currentURL) == malformed)
        for baseline in [ExperimentalIdentityFiles.Baseline.current(malformedDigest), .finalized(malformedDigest)] {
            #expect(throws: (any Error).self) {
                try ExperimentalIdentityFiles.recover(directory: root, baseline: baseline,
                    oldKey: oldAuthority.publicKeyRepresentation, newKey: newAuthority.publicKeyRepresentation,
                    networkID: network, environment: "test", generation: 0)
            }
        }
        #expect(try Data(contentsOf: currentURL) == malformed)
        try old.write(to: currentURL, options: .atomic)
        let wrongSigner = CredentialAuthority()
        let wrongTransition = try ExperimentalIdentityTransition.issue(authority: wrongSigner, claims: .init(
            version: 1, operationID: UUID(), networkID: network, environment: "test",
            oldDigest: oldDigest, newDigest: newDigest, oldGeneration: 0, newGeneration: 1))
        try ExperimentalIdentityFiles.stage(identity: new, transition: wrongTransition, directory: root)
        #expect(throws: (any Error).self) {
            try ExperimentalIdentityFiles.recover(directory: root, baseline: .pending(old: oldDigest, new: newDigest),
                oldKey: wrongSigner.publicKeyRepresentation, newKey: newAuthority.publicKeyRepresentation,
                networkID: network, environment: "test", generation: 0)
        }
        #expect(try Data(contentsOf: currentURL) == old)

        #if os(macOS)
        // A separate process stages fixture bytes and signals after both writes.
        // The parent then terminates it; the baseline is still simulated here.
        let sourceIdentity = root.appendingPathComponent("source-identity")
        let sourceTransition = root.appendingPathComponent("source-transition")
        let readyURL = root.appendingPathComponent("child-ready")
        try new.write(to: sourceIdentity)
        try encoder.encode(transition).write(to: sourceTransition)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        child.arguments = ["-MFile::Copy=copy", "-e", "copy($ARGV[0],$ARGV[2]) or exit 2; copy($ARGV[1],$ARGV[3]) or exit 3; open(my $f,'>',$ARGV[4]) or exit 4; print $f 'ready'; close($f) or exit 5; sleep 30;", sourceIdentity.path, sourceTransition.path, stagedURL.path, transitionURL.path, readyURL.path]
        try child.run()
        defer { if child.isRunning { child.terminate(); child.waitUntilExit() } }
        let deadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: readyURL.path), child.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        guard FileManager.default.fileExists(atPath: readyURL.path), child.isRunning else { throw Failure.invalidRecord }
        child.terminate()
        child.waitUntilExit()
        #expect(try restart(pending: true, finalized: false) == new)

        try old.write(to: currentURL, options: .atomic)
        try FileManager.default.removeItem(at: transitionURL)
        try FileManager.default.removeItem(at: readyURL)
        let interrupted = Process()
        interrupted.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        interrupted.arguments = ["-MFile::Copy=copy", "-e", "copy($ARGV[0],$ARGV[1]) or exit 2; open(my $f,'>',$ARGV[2]) or exit 3; print $f 'ready'; close($f) or exit 4; sleep 30;", sourceIdentity.path, stagedURL.path, readyURL.path]
        try interrupted.run()
        defer { if interrupted.isRunning { interrupted.terminate(); interrupted.waitUntilExit() } }
        let earlyDeadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: readyURL.path), interrupted.isRunning, Date() < earlyDeadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        guard FileManager.default.fileExists(atPath: readyURL.path), interrupted.isRunning else { throw Failure.invalidRecord }
        interrupted.terminate()
        interrupted.waitUntilExit()
        #expect(throws: (any Error).self) { try restart(pending: true, finalized: false) }
        #expect(try Data(contentsOf: currentURL) == old)

        if let helperPath = ProcessInfo.processInfo.environment["BEAKR_IDENTITY_FIXTURE_HELPER"] {
            let input = ExperimentalIdentityProcessFixture.Input(
                directory: root, identity: new, transition: try encoder.encode(transition),
                oldDigest: oldDigest, newDigest: newDigest, oldKey: oldAuthority.publicKeyRepresentation,
                newKey: newAuthority.publicKeyRepresentation, networkID: network, environment: "test", generation: 0)
            let inputURL = root.appendingPathComponent("helper-input.json")
            try encoder.encode(input).write(to: inputURL)
            func launch(_ mode: String) throws -> Process {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: helperPath)
                process.arguments = [mode, inputURL.path, readyURL.path]
                try process.run()
                return process
            }
            for mode in ["stage-partial", "stage"] {
                try old.write(to: currentURL, options: .atomic)
                try? FileManager.default.removeItem(at: stagedURL)
                try? FileManager.default.removeItem(at: transitionURL)
                try? FileManager.default.removeItem(at: readyURL)
                let writer = try launch(mode)
                defer { if writer.isRunning { writer.terminate(); writer.waitUntilExit() } }
                let limit = Date().addingTimeInterval(5)
                while !FileManager.default.fileExists(atPath: readyURL.path), writer.isRunning, Date() < limit {
                    Thread.sleep(forTimeInterval: 0.01)
                }
                guard FileManager.default.fileExists(atPath: readyURL.path), writer.isRunning else { throw Failure.invalidRecord }
                writer.terminate()
                writer.waitUntilExit()
                let reader = try launch("recover")
                reader.waitUntilExit()
                #expect(reader.terminationStatus == (mode == "stage" ? 0 : 1))
                #expect(try Data(contentsOf: currentURL) == (mode == "stage" ? new : old))
                if mode == "stage" {
                    let retry = try launch("recover")
                    retry.waitUntilExit()
                    #expect(retry.terminationStatus == 0)
                    #expect(try Data(contentsOf: currentURL) == new)
                }
            }

            let witnessRoot = root.appendingPathComponent("witness", isDirectory: true)
            try FileManager.default.createDirectory(at: witnessRoot, withIntermediateDirectories: true)
            let rivalTransition = try ExperimentalIdentityTransition.issue(authority: oldAuthority, claims: .init(
                version: 1, operationID: UUID(), networkID: network, environment: "test", oldDigest: oldDigest,
                newDigest: Data(SHA256.hash(data: Data("rival".utf8))), oldGeneration: 0, newGeneration: 1))
            func witnessInput(_ candidate: ExperimentalIdentityTransition) throws -> ExperimentalIdentityProcessFixture.Input {
                .init(directory: witnessRoot, identity: new, transition: try encoder.encode(candidate),
                      oldDigest: oldDigest, newDigest: candidate.claims.newDigest,
                      oldKey: oldAuthority.publicKeyRepresentation, newKey: newAuthority.publicKeyRepresentation,
                      networkID: network, environment: "test", generation: 0)
            }
            let firstURL = root.appendingPathComponent("witness-first.json")
            let rivalURL = root.appendingPathComponent("witness-rival.json")
            try encoder.encode(witnessInput(transition)).write(to: firstURL)
            try encoder.encode(witnessInput(rivalTransition)).write(to: rivalURL)
            func witnessProcess(_ mode: String, input: URL) throws -> Process {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: helperPath)
                process.arguments = [mode, input.path, readyURL.path]
                try process.run()
                return process
            }
            let initializer = try witnessProcess("witness-init", input: firstURL)
            initializer.waitUntilExit()
            #expect(initializer.terminationStatus == 0)
            let witnessStateURL = witnessRoot.appendingPathComponent("witness.json")
            let initialState = try Data(contentsOf: witnessStateURL)
            let duplicateInitializer = try witnessProcess("witness-init", input: rivalURL)
            duplicateInitializer.waitUntilExit()
            #expect(duplicateInitializer.terminationStatus == 1)
            #expect(try Data(contentsOf: witnessStateURL) == initialState)
            let attacker = CredentialAuthority()
            let forged = try ExperimentalIdentityTransition.issue(authority: attacker, claims: .init(
                version: 1, operationID: UUID(), networkID: network, environment: "test", oldDigest: oldDigest,
                newDigest: newDigest, oldGeneration: 0, newGeneration: 1))
            let forgedInput = ExperimentalIdentityProcessFixture.Input(
                directory: witnessRoot, identity: new, transition: try encoder.encode(forged),
                oldDigest: oldDigest, newDigest: newDigest, oldKey: attacker.publicKeyRepresentation,
                newKey: newAuthority.publicKeyRepresentation, networkID: network, environment: "test", generation: 0)
            let forgedURL = root.appendingPathComponent("witness-forged.json")
            try encoder.encode(forgedInput).write(to: forgedURL)
            let forgedClient = try witnessProcess("witness-admit", input: forgedURL)
            forgedClient.waitUntilExit()
            #expect(forgedClient.terminationStatus == 1)
            #expect(try Data(contentsOf: witnessStateURL) == initialState)
            try? FileManager.default.removeItem(at: readyURL)
            let stopped = try witnessProcess("witness-before", input: firstURL)
            defer { if stopped.isRunning { stopped.terminate(); stopped.waitUntilExit() } }
            let witnessDeadline = Date().addingTimeInterval(5)
            while !FileManager.default.fileExists(atPath: readyURL.path), stopped.isRunning, Date() < witnessDeadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
            guard FileManager.default.fileExists(atPath: readyURL.path), stopped.isRunning else { throw Failure.invalidRecord }
            stopped.terminate()
            stopped.waitUntilExit()
            let client1 = try witnessProcess("witness-admit", input: firstURL)
            let client2 = try witnessProcess("witness-admit", input: rivalURL)
            client1.waitUntilExit()
            client2.waitUntilExit()
            guard (client1.terminationStatus == 0) != (client2.terminationStatus == 0) else { throw Failure.invalidRecord }
            let winningURL = client1.terminationStatus == 0 ? firstURL : rivalURL
            let losingURL = client1.terminationStatus == 0 ? rivalURL : firstURL
            let winnerRetry = try witnessProcess("witness-admit", input: winningURL)
            winnerRetry.waitUntilExit()
            #expect(winnerRetry.terminationStatus == 0)
            let loserRetry = try witnessProcess("witness-admit", input: losingURL)
            loserRetry.waitUntilExit()
            #expect(loserRetry.terminationStatus == 1)

            let afterRoot = root.appendingPathComponent("witness-after", isDirectory: true)
            try FileManager.default.createDirectory(at: afterRoot, withIntermediateDirectories: true)
            let afterInput = ExperimentalIdentityProcessFixture.Input(
                directory: afterRoot, identity: new, transition: try encoder.encode(transition),
                oldDigest: oldDigest, newDigest: newDigest, oldKey: oldAuthority.publicKeyRepresentation,
                newKey: newAuthority.publicKeyRepresentation, networkID: network, environment: "test", generation: 0)
            let afterURL = root.appendingPathComponent("witness-after-input.json")
            try encoder.encode(afterInput).write(to: afterURL)
            let afterInitializer = try witnessProcess("witness-init", input: afterURL)
            afterInitializer.waitUntilExit()
            #expect(afterInitializer.terminationStatus == 0)
            try? FileManager.default.removeItem(at: readyURL)
            let stoppedAfter = try witnessProcess("witness-after", input: afterURL)
            defer { if stoppedAfter.isRunning { stoppedAfter.terminate(); stoppedAfter.waitUntilExit() } }
            let afterDeadline = Date().addingTimeInterval(5)
            while !FileManager.default.fileExists(atPath: readyURL.path), stoppedAfter.isRunning, Date() < afterDeadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
            guard FileManager.default.fileExists(atPath: readyURL.path), stoppedAfter.isRunning else { throw Failure.invalidRecord }
            stoppedAfter.terminate()
            stoppedAfter.waitUntilExit()
            let afterRetry = try witnessProcess("witness-admit", input: afterURL)
            afterRetry.waitUntilExit()
            #expect(afterRetry.terminationStatus == 0)
            let afterRivalInput = ExperimentalIdentityProcessFixture.Input(
                directory: afterRoot, identity: new, transition: try encoder.encode(rivalTransition),
                oldDigest: oldDigest, newDigest: rivalTransition.claims.newDigest,
                oldKey: oldAuthority.publicKeyRepresentation, newKey: newAuthority.publicKeyRepresentation,
                networkID: network, environment: "test", generation: 0)
            let afterRivalURL = root.appendingPathComponent("witness-after-rival.json")
            try encoder.encode(afterRivalInput).write(to: afterRivalURL)
            let afterConflict = try witnessProcess("witness-admit", input: afterRivalURL)
            afterConflict.waitUntilExit()
            #expect(afterConflict.terminationStatus == 1)
            let pendingStateURL = afterRoot.appendingPathComponent("witness.json")
            let pendingBytes = try Data(contentsOf: pendingStateURL)
            let invalidFinalize = try witnessProcess("witness-finalize", input: afterRivalURL)
            invalidFinalize.waitUntilExit()
            #expect(invalidFinalize.terminationStatus == 1)
            #expect(try Data(contentsOf: pendingStateURL) == pendingBytes)
            let finalizer = try witnessProcess("witness-finalize", input: afterURL)
            finalizer.waitUntilExit()
            #expect(finalizer.terminationStatus == 0)
            let finalizationRetry = try witnessProcess("witness-finalize", input: afterURL)
            finalizationRetry.waitUntilExit()
            #expect(finalizationRetry.terminationStatus == 0)
            let oldTransitionRetry = try witnessProcess("witness-admit", input: afterURL)
            oldTransitionRetry.waitUntilExit()
            #expect(oldTransitionRetry.terminationStatus == 1)
            let nextTransition = try ExperimentalIdentityTransition.issue(authority: newAuthority, claims: .init(
                version: 1, operationID: UUID(), networkID: network, environment: "test", oldDigest: newDigest,
                newDigest: Data(SHA256.hash(data: Data("next".utf8))), oldGeneration: 1, newGeneration: 2))
            let nextInput = ExperimentalIdentityProcessFixture.Input(
                directory: afterRoot, identity: new, transition: try encoder.encode(nextTransition),
                oldDigest: newDigest, newDigest: nextTransition.claims.newDigest,
                oldKey: newAuthority.publicKeyRepresentation, newKey: newAuthority.publicKeyRepresentation,
                networkID: network, environment: "test", generation: 1)
            let nextURL = root.appendingPathComponent("witness-next.json")
            try encoder.encode(nextInput).write(to: nextURL)
            let nextClient = try witnessProcess("witness-admit", input: nextURL)
            nextClient.waitUntilExit()
            #expect(nextClient.terminationStatus == 0)

            let transactionRoot = root.appendingPathComponent("transaction", isDirectory: true)
            try FileManager.default.createDirectory(at: transactionRoot, withIntermediateDirectories: true)
            let transactionWitnessID = UUID()
            func transactionInput(_ challenge: UUID, _ candidate: ExperimentalIdentityTransition,
                                  signer: CredentialAuthority? = nil, now: Int64 = 0, expires: Int64 = 1_000,
                                  directory: URL? = nil, epoch: UUID? = nil) throws -> URL {
                let transitionEncoder = JSONEncoder()
                transitionEncoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                let request = try ExperimentalWitnessRequest.issue(authority: signer ?? oldAuthority, claims: .init(
                    version: 1, witnessID: transactionWitnessID, networkID: network, environment: "test",
                    challenge: challenge, operationID: candidate.claims.operationID,
                    transitionDigest: Data(SHA256.hash(data: try transitionEncoder.encode(candidate)))))
                let input = ExperimentalIdentityProcessFixture.Input(
                    directory: directory ?? transactionRoot, identity: try encoder.encode(request),
                    transition: try encoder.encode(candidate), oldDigest: oldDigest, newDigest: candidate.claims.newDigest,
                    oldKey: oldAuthority.publicKeyRepresentation, newKey: newAuthority.publicKeyRepresentation,
                    networkID: network, environment: "test", generation: 0,
                    nowMilliseconds: now, expiresAtMilliseconds: expires, instanceEpoch: epoch)
                let url = root.appendingPathComponent("transaction-\(UUID().uuidString).json")
                try encoder.encode(input).write(to: url)
                return url
            }
            func runTransaction(_ mode: String, _ input: URL) throws -> Int32 {
                let process = try witnessProcess(mode, input: input)
                process.waitUntilExit()
                return process.terminationStatus
            }
            func terminateAt(_ mode: String, _ input: URL) throws {
                try? FileManager.default.removeItem(at: readyURL)
                let process = try witnessProcess(mode, input: input)
                defer { if process.isRunning { process.terminate(); process.waitUntilExit() } }
                let deadline = Date().addingTimeInterval(5)
                while !FileManager.default.fileExists(atPath: readyURL.path), process.isRunning, Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.01)
                }
                guard FileManager.default.fileExists(atPath: readyURL.path), process.isRunning else { throw Failure.invalidRecord }
                process.terminate()
                process.waitUntilExit()
            }
            let beforeInput = try transactionInput(UUID(), transition)
            #expect(try runTransaction("transaction-init", beforeInput) == 0)
            #expect(try runTransaction("transaction-issue", beforeInput) == 0)
            try terminateAt("transaction-before", beforeInput)
            #expect(try runTransaction("transaction-admit", beforeInput) == 0)
            #expect(try runTransaction("transaction-admit", beforeInput) == 1)
            let committedInput = try transactionInput(UUID(), transition)
            #expect(try runTransaction("transaction-issue", committedInput) == 0)
            try terminateAt("transaction-after", committedInput)
            #expect(try runTransaction("transaction-admit", committedInput) == 1)
            let retryInput = try transactionInput(UUID(), transition)
            #expect(try runTransaction("transaction-issue", retryInput) == 0)
            #expect(try runTransaction("transaction-admit", retryInput) == 0)
            let conflictChallenge = UUID()
            let conflictInput = try transactionInput(conflictChallenge, rivalTransition)
            let conflictRetry = try transactionInput(conflictChallenge, transition)
            #expect(try runTransaction("transaction-issue", conflictInput) == 0)
            #expect(try runTransaction("transaction-admit", conflictInput) == 1)
            #expect(try runTransaction("transaction-admit", conflictRetry) == 0)
            let forgedChallenge = UUID()
            let forgedRequest = try transactionInput(forgedChallenge, transition, signer: CredentialAuthority())
            let validRequest = try transactionInput(forgedChallenge, transition)
            #expect(try runTransaction("transaction-issue", validRequest) == 0)
            #expect(try runTransaction("transaction-admit", forgedRequest) == 1)
            #expect(try runTransaction("transaction-admit", validRequest) == 0)
            let forgedTransition = try ExperimentalIdentityTransition.issue(authority: CredentialAuthority(), claims: transition.claims)
            let transitionChallenge = UUID()
            let forgedTransitionInput = try transactionInput(transitionChallenge, forgedTransition)
            let validTransitionInput = try transactionInput(transitionChallenge, transition)
            #expect(try runTransaction("transaction-issue", validTransitionInput) == 0)
            #expect(try runTransaction("transaction-admit", forgedTransitionInput) == 1)
            #expect(try runTransaction("transaction-admit", validTransitionInput) == 0)
            let raceInput = try transactionInput(UUID(), transition)
            #expect(try runTransaction("transaction-issue", raceInput) == 0)
            let racer1 = try witnessProcess("transaction-admit", input: raceInput)
            let racer2 = try witnessProcess("transaction-admit", input: raceInput)
            racer1.waitUntilExit()
            racer2.waitUntilExit()
            #expect((racer1.terminationStatus == 0) != (racer2.terminationStatus == 0))

            let unobservedChallenge = UUID()
            let unobservedIssue = try transactionInput(unobservedChallenge, transition, now: 0, expires: 1_000)
            let unobservedEarlier = try transactionInput(unobservedChallenge, transition, now: 999, expires: 1_000)
            let unobservedAtExpiry = try transactionInput(unobservedChallenge, transition, now: 1_000, expires: 1_000)
            #expect(try runTransaction("transaction-issue", unobservedIssue) == 0)
            let expiryChallenge = UUID()
            let issueExpiry = try transactionInput(expiryChallenge, transition, now: 0, expires: 1_000)
            let atExpiry = try transactionInput(expiryChallenge, transition, now: 1_000, expires: 1_000)
            let beforeExpiry = try transactionInput(expiryChallenge, transition, now: 999, expires: 1_000)
            #expect(try runTransaction("transaction-issue", issueExpiry) == 0)
            #expect(try runTransaction("transaction-admit", atExpiry) == 1)
            // Once expiry has been observed, a fresh process cannot revive it
            // merely by supplying an earlier synthetic time.
            #expect(try runTransaction("transaction-admit", beforeExpiry) == 1)
            #expect(try runTransaction("transaction-admit", issueExpiry) == 1)
            // A committed later observation blocks clock rollback even for a
            // different challenge whose expiry has not yet been observed.
            #expect(try runTransaction("transaction-admit", unobservedEarlier) == 1)
            #expect(try runTransaction("transaction-admit", unobservedAtExpiry) == 1)
            let usableChallenge = UUID()
            let usableIssue = try transactionInput(usableChallenge, transition, now: 1_000, expires: 2_000)
            let usableBeforeExpiry = try transactionInput(usableChallenge, transition, now: 1_999, expires: 2_000)
            #expect(try runTransaction("transaction-issue", usableIssue) == 0)
            #expect(try runTransaction("transaction-admit", usableBeforeExpiry) == 0)
            #expect(try runTransaction("transaction-admit", usableIssue) == 1)

            // The enrollment writer holds the transaction while an admission
            // starts. The admission must verify against the committed new key.
            let contextRoot = root.appendingPathComponent("transaction-context", isDirectory: true)
            try FileManager.default.createDirectory(at: contextRoot, withIntermediateDirectories: true)
            let contextChallenge = UUID()
            func contextInput(_ signer: CredentialAuthority) throws -> URL {
                let candidate = try ExperimentalIdentityTransition.issue(authority: signer, claims: .init(
                    version: 1, operationID: UUID(), networkID: network, environment: "test", oldDigest: oldDigest,
                    newDigest: newDigest, oldGeneration: 0, newGeneration: 1))
                let requestEncoder = JSONEncoder()
                requestEncoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                let request = try ExperimentalWitnessRequest.issue(authority: signer, claims: .init(
                    version: 1, witnessID: transactionWitnessID, networkID: network, environment: "test",
                    challenge: contextChallenge, operationID: candidate.claims.operationID,
                    transitionDigest: Data(SHA256.hash(data: try requestEncoder.encode(candidate)))))
                let input = ExperimentalIdentityProcessFixture.Input(
                    directory: contextRoot, identity: try encoder.encode(request), transition: try encoder.encode(candidate),
                    oldDigest: oldDigest, newDigest: newDigest, oldKey: signer.publicKeyRepresentation,
                    newKey: newAuthority.publicKeyRepresentation, networkID: network, environment: "test", generation: 0)
                let url = root.appendingPathComponent("context-\(UUID().uuidString).json")
                try encoder.encode(input).write(to: url)
                return url
            }
            let staleContext = try contextInput(oldAuthority)
            let newContext = try contextInput(newAuthority)
            #expect(try runTransaction("transaction-init", staleContext) == 0)
            #expect(try runTransaction("transaction-issue", staleContext) == 0)
            try? FileManager.default.removeItem(at: readyURL)
            let enrollmentWriter = try witnessProcess("transaction-replace-enrollment", input: newContext)
            defer { if enrollmentWriter.isRunning { enrollmentWriter.terminate(); enrollmentWriter.waitUntilExit() } }
            let contextDeadline = Date().addingTimeInterval(5)
            while !FileManager.default.fileExists(atPath: readyURL.path), enrollmentWriter.isRunning, Date() < contextDeadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
            guard FileManager.default.fileExists(atPath: readyURL.path), enrollmentWriter.isRunning else { throw Failure.invalidRecord }
            let staleClient = try witnessProcess("transaction-admit", input: staleContext)
            enrollmentWriter.waitUntilExit()
            staleClient.waitUntilExit()
            #expect(enrollmentWriter.terminationStatus == 0)
            #expect(staleClient.terminationStatus == 1)
            #expect(try runTransaction("transaction-admit", newContext) == 0)

            let epochRoot = root.appendingPathComponent("transaction-epoch", isDirectory: true)
            try FileManager.default.createDirectory(at: epochRoot, withIntermediateDirectories: true)
            let firstEpoch = UUID()
            let secondEpoch = UUID()
            let firstChallenge = UUID()
            let firstEpochInput = try transactionInput(firstChallenge, transition, directory: epochRoot, epoch: firstEpoch)
            #expect(try runTransaction("transaction-init", firstEpochInput) == 0)
            #expect(try runTransaction("transaction-issue", firstEpochInput) == 0)
            #expect(try runTransaction("transaction-admit", firstEpochInput) == 0)
            let abandonedChallenge = UUID()
            let oldEpochInput = try transactionInput(abandonedChallenge, transition, directory: epochRoot, epoch: firstEpoch)
            let sameChallengeNewEpoch = try transactionInput(abandonedChallenge, transition, directory: epochRoot, epoch: secondEpoch)
            #expect(try runTransaction("transaction-issue", oldEpochInput) == 0)
            #expect(try runTransaction("transaction-restart", sameChallengeNewEpoch) == 0)
            #expect(try runTransaction("transaction-restart", sameChallengeNewEpoch) == 1)
            #expect(try runTransaction("transaction-restart", oldEpochInput) == 1)
            #expect(try runTransaction("transaction-admit", oldEpochInput) == 1)
            #expect(try runTransaction("transaction-admit", sameChallengeNewEpoch) == 1)
            let freshEpochInput = try transactionInput(UUID(), transition, directory: epochRoot, epoch: secondEpoch)
            #expect(try runTransaction("transaction-issue", freshEpochInput) == 0)
            #expect(try runTransaction("transaction-admit", freshEpochInput) == 0)
            #expect(try runTransaction("transaction-admit", freshEpochInput) == 1)
        }
        #endif
    }

    @Test("Pending identity update resumes only with the expected replacement")
    func pendingIdentityUpdateRecoveryModel() throws {
        enum Failure: Error { case missingReplacement, unexpectedReplacement }
        enum Baseline { case current(Data), pending(old: Data, new: Data, transition: ExperimentalIdentityTransition), finalized(Data) }
        let oldAuthority = CredentialAuthority()
        let newAuthority = CredentialAuthority()
        let network = NetworkID()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let old = try encoder.encode(ExperimentalAuthorityIdentity.issue(authority: oldAuthority, networkID: network, environment: "test"))
        let new = try encoder.encode(ExperimentalAuthorityIdentity.issue(authority: newAuthority, networkID: network, environment: "test"))
        let oldDigest = Data(SHA256.hash(data: old))
        let newDigest = Data(SHA256.hash(data: new))

        let claims = ExperimentalIdentityTransition.Claims(
            version: 1, operationID: UUID(), networkID: network, environment: "test",
            oldDigest: oldDigest, newDigest: newDigest, oldGeneration: 0, newGeneration: 1
        )
        let transition = try ExperimentalIdentityTransition.issue(authority: oldAuthority, claims: claims)
        try transition.verify(expectedKey: oldAuthority.publicKeyRepresentation, networkID: network,
                              environment: "test", oldDigest: oldDigest, oldGeneration: 0)
        let invalidClaims: [ExperimentalIdentityTransition.Claims] = [
            .init(version: 2, operationID: UUID(), networkID: network, environment: "test",
                  oldDigest: oldDigest, newDigest: newDigest, oldGeneration: 0, newGeneration: 1),
            .init(version: 1, operationID: UUID(), networkID: network, environment: "test",
                  oldDigest: oldDigest, newDigest: newDigest, oldGeneration: 0, newGeneration: 2),
            .init(version: 1, operationID: UUID(), networkID: network, environment: "test",
                  oldDigest: oldDigest, newDigest: Data([0]), oldGeneration: 0, newGeneration: 1),
            .init(version: 1, operationID: UUID(), networkID: network, environment: "test",
                  oldDigest: oldDigest, newDigest: oldDigest, oldGeneration: 0, newGeneration: 1)
        ]
        for invalid in invalidClaims {
            let signed = try ExperimentalIdentityTransition.issue(authority: oldAuthority, claims: invalid)
            #expect(throws: (any Error).self) {
                try signed.verify(expectedKey: oldAuthority.publicKeyRepresentation, networkID: network,
                                  environment: "test", oldDigest: oldDigest, oldGeneration: 0)
            }
        }
        let altered = ExperimentalIdentityTransition(
            claims: .init(version: 1, operationID: claims.operationID, networkID: network, environment: "test",
                          oldDigest: oldDigest, newDigest: Data(repeating: 0, count: 32), oldGeneration: 0, newGeneration: 1),
            signature: transition.signature
        )
        #expect(throws: (any Error).self) {
            try altered.verify(expectedKey: oldAuthority.publicKeyRepresentation, networkID: network,
                               environment: "test", oldDigest: oldDigest, oldGeneration: 0)
        }
        #expect(throws: (any Error).self) {
            try transition.verify(expectedKey: oldAuthority.publicKeyRepresentation, networkID: network,
                                  environment: "test", oldDigest: oldDigest, oldGeneration: 1)
        }
        #expect(throws: (any Error).self) {
            try transition.verify(expectedKey: newAuthority.publicKeyRepresentation, networkID: network,
                                  environment: "test", oldDigest: oldDigest, oldGeneration: 0)
        }
        #expect(throws: (any Error).self) {
            try transition.verify(expectedKey: oldAuthority.publicKeyRepresentation, networkID: NetworkID(),
                                  environment: "test", oldDigest: oldDigest, oldGeneration: 0)
        }
        #expect(throws: (any Error).self) {
            try transition.verify(expectedKey: oldAuthority.publicKeyRepresentation, networkID: network,
                                  environment: "other", oldDigest: oldDigest, oldGeneration: 0)
        }
        #expect(throws: (any Error).self) {
            try transition.verify(expectedKey: oldAuthority.publicKeyRepresentation, networkID: network,
                                  environment: "test", oldDigest: oldDigest, oldGeneration: .max)
        }
        let changedOperation = ExperimentalIdentityTransition(
            claims: .init(version: 1, operationID: UUID(), networkID: network, environment: "test",
                          oldDigest: oldDigest, newDigest: newDigest, oldGeneration: 0, newGeneration: 1),
            signature: transition.signature
        )
        #expect(throws: (any Error).self) {
            try changedOperation.verify(expectedKey: oldAuthority.publicKeyRepresentation, networkID: network,
                                        environment: "test", oldDigest: oldDigest, oldGeneration: 0)
        }

        // This model assumes the pending baseline was independently authorized
        // and atomically stored; it does not implement either guarantee.
        func recover(_ baseline: Baseline, current: Data, staged: Data?) throws -> Data {
            switch baseline {
            case .current(let expected), .finalized(let expected):
                guard Data(SHA256.hash(data: current)) == expected else { throw Failure.unexpectedReplacement }
                return current
            case .pending(let expectedOld, let expectedNew, let pendingTransition):
                try pendingTransition.verify(expectedKey: oldAuthority.publicKeyRepresentation, networkID: network,
                                             environment: "test", oldDigest: expectedOld, oldGeneration: 0)
                guard pendingTransition.claims.newDigest == expectedNew else { throw Failure.unexpectedReplacement }
                let currentDigest = Data(SHA256.hash(data: current))
                if currentDigest == expectedNew { return current }
                guard currentDigest == expectedOld else { throw Failure.unexpectedReplacement }
                guard let staged else { throw Failure.missingReplacement }
                guard Data(SHA256.hash(data: staged)) == expectedNew else { throw Failure.unexpectedReplacement }
                return staged
            }
        }

        #expect(try recover(.current(oldDigest), current: old, staged: new) == old)
        #expect(try recover(.pending(old: oldDigest, new: newDigest, transition: transition), current: old, staged: new) == new)
        #expect(try recover(.pending(old: oldDigest, new: newDigest, transition: transition), current: new, staged: nil) == new)
        #expect(try recover(.finalized(newDigest), current: new, staged: nil) == new)
        #expect(throws: Failure.self) { try recover(.pending(old: oldDigest, new: newDigest, transition: transition), current: old, staged: nil) }
        #expect(throws: Failure.self) { try recover(.pending(old: oldDigest, new: newDigest, transition: transition), current: old, staged: old) }
        #expect(throws: (any Error).self) { try recover(.pending(old: oldDigest, new: newDigest, transition: altered), current: old, staged: new) }
        #expect(throws: Failure.self) { try recover(.finalized(newDigest), current: old, staged: nil) }
        let replacement = try JSONDecoder().decode(ExperimentalAuthorityIdentity.self, from: new)
        try replacement.verify(expectedKey: newAuthority.publicKeyRepresentation, networkID: network, environment: "test")
    }

    @Test("Witness challenge model rejects a forged request and challenge replay")
    func witnessChallengeModel() async throws {
        let authority = CredentialAuthority()
        let network = NetworkID()
        let witnessID = UUID()
        let transition = try ExperimentalIdentityTransition.issue(authority: authority, claims: .init(
            version: 1, operationID: UUID(), networkID: network, environment: "test",
            oldDigest: Data(SHA256.hash(data: Data("old".utf8))),
            newDigest: Data(SHA256.hash(data: Data("new".utf8))), oldGeneration: 0, newGeneration: 1))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let digest = Data(SHA256.hash(data: try encoder.encode(transition)))
        let gate = ExperimentalWitnessChallengeGate(expectedKey: authority.publicKeyRepresentation,
            witnessID: witnessID, networkID: network, environment: "test",
            baselineDigest: transition.claims.oldDigest, baselineGeneration: 0)
        let challenge = await gate.issue()
        let claims = ExperimentalWitnessRequest.Claims(version: 1, witnessID: witnessID, networkID: network,
            environment: "test", challenge: challenge, operationID: transition.claims.operationID, transitionDigest: digest)
        let request = try ExperimentalWitnessRequest.issue(authority: authority, claims: claims)
        let forged = try ExperimentalWitnessRequest.issue(authority: CredentialAuthority(), claims: claims)
        await #expect(throws: (any Error).self) {
            try await gate.verifyAndAdmit(forged, transition: transition)
        }
        let wrongWitness = try ExperimentalWitnessRequest.issue(authority: authority, claims: .init(
            version: 1, witnessID: UUID(), networkID: network, environment: "test", challenge: challenge,
            operationID: transition.claims.operationID, transitionDigest: digest))
        await #expect(throws: (any Error).self) {
            try await gate.verifyAndAdmit(wrongWitness, transition: transition)
        }
        let badTransition = try ExperimentalIdentityTransition.issue(authority: CredentialAuthority(), claims: transition.claims)
        let badDigest = Data(SHA256.hash(data: try encoder.encode(badTransition)))
        let signedBadRequest = try ExperimentalWitnessRequest.issue(authority: authority, claims: .init(
            version: 1, witnessID: witnessID, networkID: network, environment: "test", challenge: challenge,
            operationID: badTransition.claims.operationID, transitionDigest: badDigest))
        await #expect(throws: (any Error).self) {
            try await gate.verifyAndAdmit(signedBadRequest, transition: badTransition)
        }
        try await gate.verifyAndAdmit(request, transition: transition)
        await #expect(throws: ExperimentalWitnessChallengeGate.Failure.self) {
            try await gate.verifyAndAdmit(request, transition: transition)
        }
        let fresh = await gate.issue()
        let conflicting = try ExperimentalIdentityTransition.issue(authority: authority, claims: .init(
            version: 1, operationID: UUID(), networkID: network, environment: "test",
            oldDigest: transition.claims.oldDigest, newDigest: Data(SHA256.hash(data: Data("other".utf8))),
            oldGeneration: 0, newGeneration: 1))
        let conflictingRequest = try ExperimentalWitnessRequest.issue(authority: authority, claims: .init(
            version: 1, witnessID: witnessID, networkID: network, environment: "test", challenge: fresh,
            operationID: conflicting.claims.operationID,
            transitionDigest: Data(SHA256.hash(data: try encoder.encode(conflicting)))))
        await #expect(throws: ExperimentalWitnessChallengeGate.Failure.self) {
            try await gate.verifyAndAdmit(conflictingRequest, transition: conflicting)
        }
        let retry = try ExperimentalWitnessRequest.issue(authority: authority, claims: .init(
            version: 1, witnessID: witnessID, networkID: network, environment: "test", challenge: fresh,
            operationID: transition.claims.operationID, transitionDigest: digest))
        try await gate.verifyAndAdmit(retry, transition: transition)
    }

    @Test("Authenticated witness admission serializes competing requests")
    func witnessChallengeConcurrency() async throws {
        let authority = CredentialAuthority()
        let network = NetworkID()
        let witnessID = UUID()
        let oldDigest = Data(SHA256.hash(data: Data("old".utf8)))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        func transition(_ value: String) throws -> ExperimentalIdentityTransition {
            try ExperimentalIdentityTransition.issue(authority: authority, claims: .init(
                version: 1, operationID: UUID(), networkID: network, environment: "test", oldDigest: oldDigest,
                newDigest: Data(SHA256.hash(data: Data(value.utf8))), oldGeneration: 0, newGeneration: 1))
        }
        func request(_ transition: ExperimentalIdentityTransition, challenge: UUID) throws -> ExperimentalWitnessRequest {
            try ExperimentalWitnessRequest.issue(authority: authority, claims: .init(
                version: 1, witnessID: witnessID, networkID: network, environment: "test", challenge: challenge,
                operationID: transition.claims.operationID,
                transitionDigest: Data(SHA256.hash(data: try encoder.encode(transition)))))
        }
        let first = try transition("first")
        let second = try transition("second")
        let sharedGate = ExperimentalWitnessChallengeGate(expectedKey: authority.publicKeyRepresentation,
            witnessID: witnessID, networkID: network, environment: "test", baselineDigest: oldDigest, baselineGeneration: 0)
        let shared = await sharedGate.issue()
        let sameRequest = try request(first, challenge: shared)
        async let sameA: Void? = try? sharedGate.verifyAndAdmit(sameRequest, transition: first)
        async let sameB: Void? = try? sharedGate.verifyAndAdmit(sameRequest, transition: first)
        let sameResults = await (sameA, sameB)
        #expect((sameResults.0 == nil) != (sameResults.1 == nil))

        let competingGate = ExperimentalWitnessChallengeGate(expectedKey: authority.publicKeyRepresentation,
            witnessID: witnessID, networkID: network, environment: "test", baselineDigest: oldDigest, baselineGeneration: 0)
        let firstRequest = try await request(first, challenge: competingGate.issue())
        let secondRequest = try await request(second, challenge: competingGate.issue())
        async let firstResult: Void? = try? competingGate.verifyAndAdmit(firstRequest, transition: first)
        async let secondResult: Void? = try? competingGate.verifyAndAdmit(secondRequest, transition: second)
        let competingResults = await (firstResult, secondResult)
        #expect((competingResults.0 == nil) != (competingResults.1 == nil))
    }

    @Test("A modeled witness admits only one competing successor")
    func witnessCompetingSuccessorsModel() async throws {
        let authority = CredentialAuthority()
        let network = NetworkID()
        let oldDigest = Data(SHA256.hash(data: Data("old".utf8)))
        func transition(_ value: String) throws -> ExperimentalIdentityTransition {
            try ExperimentalIdentityTransition.issue(authority: authority, claims: .init(
                version: 1, operationID: UUID(), networkID: network, environment: "test", oldDigest: oldDigest,
                newDigest: Data(SHA256.hash(data: Data(value.utf8))), oldGeneration: 0, newGeneration: 1))
        }
        let first = try transition("first")
        let second = try transition("second")
        let witness = ExperimentalIdentityWitness(expectedKey: authority.publicKeyRepresentation,
            networkID: network, environment: "test", oldDigest: oldDigest, generation: 0)
        async let firstResult: UUID? = try? witness.admit(first)
        async let secondResult: UUID? = try? witness.admit(second)
        let results = await (firstResult, secondResult)
        #expect((results.0 == nil) != (results.1 == nil))
        let winner = results.0 == nil ? second : first
        let loser = results.0 == nil ? first : second
        #expect(try await witness.admit(winner) == winner.claims.operationID)
        await #expect(throws: ExperimentalIdentityWitness.Failure.self) { try await witness.admit(loser) }
        let changedRetry = try ExperimentalIdentityTransition.issue(authority: authority, claims: .init(
            version: 1, operationID: winner.claims.operationID, networkID: network, environment: "test",
            oldDigest: oldDigest, newDigest: loser.claims.newDigest, oldGeneration: 0, newGeneration: 1))
        await #expect(throws: ExperimentalIdentityWitness.Failure.self) { try await witness.admit(changedRetry) }
    }

    @Test("Modeled witness finalization advances the authority baseline")
    func witnessFinalizationModel() async throws {
        let old = CredentialAuthority()
        let replacement = CredentialAuthority()
        let network = NetworkID()
        let oldDigest = Data(SHA256.hash(data: Data("old".utf8)))
        let identity = try JSONEncoder().encode(ExperimentalAuthorityIdentity.issue(
            authority: replacement, networkID: network, environment: "test"))
        let newDigest = Data(SHA256.hash(data: identity))
        let operation = UUID()
        let transition = try ExperimentalIdentityTransition.issue(authority: old, claims: .init(
            version: 1, operationID: operation, networkID: network, environment: "test",
            oldDigest: oldDigest, newDigest: newDigest, oldGeneration: 0, newGeneration: 1))
        let witness = ExperimentalIdentityWitness(expectedKey: old.publicKeyRepresentation,
            networkID: network, environment: "test", oldDigest: oldDigest, generation: 0)
        _ = try await witness.admit(transition)
        await #expect(throws: ExperimentalIdentityWitness.Failure.self) {
            try await witness.finalize(operationID: UUID(), identity: identity, newKey: replacement.publicKeyRepresentation)
        }
        try await witness.finalize(operationID: operation, identity: identity, newKey: replacement.publicKeyRepresentation)
        try await witness.finalize(operationID: operation, identity: identity, newKey: replacement.publicKeyRepresentation)
        await #expect(throws: (any Error).self) { _ = try await witness.admit(transition) }
        let next = try ExperimentalIdentityTransition.issue(authority: replacement, claims: .init(
            version: 1, operationID: UUID(), networkID: network, environment: "test", oldDigest: newDigest,
            newDigest: Data(SHA256.hash(data: Data("next".utf8))), oldGeneration: 1, newGeneration: 2))
        #expect(try await witness.admit(next) == next.claims.operationID)
    }

    @Test("Baseline enrollment requires an explicit new authority and independent witness")
    func baselineEnrollmentLifecycleModel() throws {
        enum Failure: Error { case missingBaseline, mismatch, notNew }
        struct Baseline: Equatable { let digest: Data; let generation: UInt64 }
        let authority = CredentialAuthority()
        let network = NetworkID()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let first = try encoder.encode(ExperimentalAuthorityIdentity.issue(authority: authority, networkID: network, environment: "test"))
        let replacement = try encoder.encode(ExperimentalAuthorityIdentity.issue(authority: CredentialAuthority(), networkID: network, environment: "test"))
        let initial = Baseline(digest: Data(SHA256.hash(data: first)), generation: 0)
        let latest = Baseline(digest: Data(SHA256.hash(data: replacement)), generation: 1)

        // The witness is supplied by the fixture; this does not implement a
        // durable, authenticated, independently administered witness.
        func admit(record: Data, local: Baseline?, witness: Baseline?, explicitlyNew: Bool) throws -> Baseline {
            guard let local else {
                guard explicitlyNew, witness == nil else { throw Failure.missingBaseline }
                return Baseline(digest: Data(SHA256.hash(data: record)), generation: 0)
            }
            guard !explicitlyNew else { throw Failure.notNew }
            guard let witness else { throw Failure.missingBaseline }
            guard local == witness, Data(SHA256.hash(data: record)) == local.digest else { throw Failure.mismatch }
            return local
        }

        #expect(try admit(record: first, local: nil, witness: nil, explicitlyNew: true) == initial)
        #expect(throws: Failure.self) { try admit(record: first, local: nil, witness: nil, explicitlyNew: false) }
        #expect(throws: Failure.self) { try admit(record: first, local: nil, witness: latest, explicitlyNew: true) }
        #expect(throws: Failure.self) { try admit(record: first, local: initial, witness: initial, explicitlyNew: true) }
        #expect(try admit(record: replacement, local: latest, witness: latest, explicitlyNew: false) == latest)
        #expect(throws: Failure.self) { try admit(record: first, local: initial, witness: latest, explicitlyNew: false) }
        // If all independent evidence rolls back together, freshness is unknowable.
        #expect(try admit(record: first, local: initial, witness: initial, explicitlyNew: false) == initial)
    }

    @Test("Identity baseline gates disposable ledger restart")
    func identityBaselineGatesRestart() async throws {
        enum FixtureError: Error { case missingBaseline, changedRecord }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let location = AuthorityOwnershipLocation(authoritiesRoot: root, profileID: NetworkProfileID())
        try FileManager.default.createDirectory(at: location.bundleURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let authority = CredentialAuthority()
        let network = NetworkID()
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let recordURL = location.bundleURL.appendingPathComponent("identity.json")
        let ledgerURL = location.bundleURL.appendingPathComponent(NetworkBootstrap.trustLedgerFilename)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let earlier = try encoder.encode(ExperimentalAuthorityIdentity.issue(authority: authority, networkID: network, environment: "test"))
        let current = try encoder.encode(ExperimentalAuthorityIdentity.issue(authority: authority, networkID: network, environment: "test"))
        let baseline = Data(SHA256.hash(data: current))
        try current.write(to: recordURL)

        func open(baseline: Data?) async throws {
            guard let baseline else { throw FixtureError.missingBaseline }
            let bytes = try Data(contentsOf: recordURL)
            guard Data(SHA256.hash(data: bytes)) == baseline else { throw FixtureError.changedRecord }
            let identity = try JSONDecoder().decode(ExperimentalAuthorityIdentity.self, from: bytes)
            try identity.verify(expectedKey: authority.publicKeyRepresentation, networkID: network, environment: "test")
            _ = try await AuthorityTrustStateCoordinator.open(
                authority: authority, networkID: network, environment: "test", ledgerURL: ledgerURL, now: now
            )
        }

        try await open(baseline: baseline)
        let ledger = try Data(contentsOf: ledgerURL)
        try await open(baseline: baseline)
        await #expect(throws: FixtureError.self) { try await open(baseline: nil) }
        try FileManager.default.removeItem(at: recordURL)
        await #expect(throws: (any Error).self) { try await open(baseline: baseline) }
        try Data("tampered".utf8).write(to: recordURL)
        await #expect(throws: FixtureError.self) { try await open(baseline: baseline) }
        #expect(earlier != current)
        try earlier.write(to: recordURL)
        await #expect(throws: FixtureError.self) { try await open(baseline: baseline) }
        #expect(try Data(contentsOf: ledgerURL) == ledger)
        // A baseline rolled back with the record cannot establish freshness.
        try await open(baseline: Data(SHA256.hash(data: earlier)))
        #expect(try Data(contentsOf: ledgerURL) == ledger)
    }

    @Test("Empty authority ledger binds network but not environment")
    func emptyAuthorityLocationEnvironmentCharacterization() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let location = AuthorityOwnershipLocation(authoritiesRoot: root, profileID: NetworkProfileID())
        try FileManager.default.createDirectory(at: location.bundleURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let authority = CredentialAuthority()
        let network = NetworkID()
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let ledgerURL = location.bundleURL.appendingPathComponent(NetworkBootstrap.trustLedgerFilename)

        func initialize() async throws {
            _ = try await AuthorityTrustStateCoordinator.open(
                authority: authority, networkID: network, environment: "test", ledgerURL: ledgerURL, now: now
            )
        }
        try await initialize()
        let original = try Data(contentsOf: ledgerURL)
        await #expect(throws: ProfileMembershipVerificationError.wrongNetwork) {
            _ = try await AuthorityTrustStateCoordinator.open(
                authority: authority, networkID: NetworkID(), environment: "test", ledgerURL: ledgerURL, now: now
            )
        }
        #expect(try Data(contentsOf: ledgerURL) == original)
        _ = try await AuthorityTrustStateCoordinator.open(
            authority: authority, networkID: network, environment: "different", ledgerURL: ledgerURL, now: now
        )
        #expect(try Data(contentsOf: ledgerURL) == original)
    }

    @Test("Replacing the authorities root permits another lease")
    func authorityLocationRootReplacementCharacterization() throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = parent.appendingPathComponent("authorities", isDirectory: true)
        let displaced = parent.appendingPathComponent("displaced", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }

        let location = AuthorityOwnershipLocation(authoritiesRoot: root, profileID: NetworkProfileID())
        let original = try AuthorityLedgerLease(lockURL: location.lockURL)
        try FileManager.default.moveItem(at: root, to: displaced)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let replacement = try AuthorityLedgerLease(lockURL: location.lockURL)
        _ = withExtendedLifetime((original, replacement)) {
            #expect(throws: AuthorityLedgerLease.Failure.alreadyOwned) {
                _ = try AuthorityLedgerLease(lockURL: location.lockURL)
            }
        }
    }

    @Test("Independent authority coordinators do not share ledger ownership")
    func independentCoordinatorOwnershipCharacterization() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let authority = CredentialAuthority()
        let network = NetworkID()
        let identity = NodeIdentity()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("trust.json")
        let first = try await AuthorityTrustStateCoordinator.open(authority: authority, networkID: network,
            environment: "test", ledgerURL: path, now: now)
        let second = try await AuthorityTrustStateCoordinator.open(authority: authority, networkID: network,
            environment: "test", ledgerURL: path, now: now)
        let member = try authority.issue(nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: network, environment: "test", validity: 120, serviceScopes: ["lan"], now: now)
        try await first.approve(credential: member, certificatePublicKey: identity.publicKeyRepresentation, now: now)
        #expect(await first.membershipSnapshot().claims.records.count == 1)
        // Characterize the existing risk using a disposable ledger: the second
        // coordinator writes its stale in-memory state without detecting the first.
        try await second.renameNetwork(to: "Stale Fixture", now: now)
        let reopened = try await AuthorityTrustStateCoordinator.open(authority: authority, networkID: network,
            environment: "test", ledgerURL: path, now: now)
        #expect(await reopened.membershipSnapshot().claims.records.isEmpty)
        #expect(await first.membershipSnapshot().claims.records.count == 1)
    }

    @Test("Journal recovery rejects overlapping attempts")
    func recoveryCoordinatorExcludesOverlap() async throws {
        let storage = BlockingRecoveryStorageFixture()
        let coordinator = AuthorityRenewalJournalRecoveryCoordinator(storage: storage, networkID: NetworkID(),
            environment: "test", authorityPublicKey: CredentialAuthority().publicKeyRepresentation)
        let first = Task { try await coordinator.resume() }
        await storage.waitUntilStarted()
        await #expect(throws: AuthorityRenewalJournalRecoveryCoordinator.Failure.busy) {
            try await coordinator.resume()
        }
        await storage.release()
        #expect(try await first.value)
    }

    @Test("Cancelled journal recovery stops after a suspended read")
    func recoveryCoordinatorCancellationStopsTransition() async throws {
        for begin in [false, true] {
            let storage = BlockingRecoveryStorageFixture()
            let coordinator = AuthorityRenewalJournalRecoveryCoordinator(storage: storage, networkID: NetworkID(),
                environment: "test", authorityPublicKey: CredentialAuthority().publicKeyRepresentation)
            let attempt = Task {
                if begin {
                    try await coordinator.begin(proposed: Data())
                } else {
                    _ = try await coordinator.resume()
                }
            }
            await storage.waitUntilStarted()
            attempt.cancel()
            await storage.release()
            await #expect(throws: CancellationError.self) { try await attempt.value }
        }
    }

    @Test("Checkpoint recovery distinguishes interrupted updates from rollback")
    func checkpointRecoveryDecisions() throws {
        let old = Data(repeating: 1, count: 32)
        let next = Data(repeating: 2, count: 32)
        let unrelated = Data(repeating: 3, count: 32)
        #expect(try AuthorityRenewalCheckpoint.stable(digest: nil).recover(observedDigest: nil) == .ready)
        #expect(try AuthorityRenewalCheckpoint.stable(digest: old).recover(observedDigest: old) == .ready)
        #expect(try AuthorityRenewalCheckpoint.pending(previous: nil, next: next).recover(observedDigest: nil) == .writePending)
        #expect(try AuthorityRenewalCheckpoint.pending(previous: old, next: next).recover(observedDigest: old) == .writePending)
        #expect(try AuthorityRenewalCheckpoint.pending(previous: old, next: next).recover(observedDigest: next) == .finalizePending)
        #expect(throws: AuthorityRenewalCheckpoint.Failure.mismatch) {
            try AuthorityRenewalCheckpoint.stable(digest: next).recover(observedDigest: old)
        }
        #expect(throws: AuthorityRenewalCheckpoint.Failure.mismatch) {
            try AuthorityRenewalCheckpoint.pending(previous: old, next: next).recover(observedDigest: unrelated)
        }
        #expect(throws: AuthorityRenewalCheckpoint.Failure.invalidCheckpoint) {
            try AuthorityRenewalCheckpoint.pending(previous: old, next: old).recover(observedDigest: old)
        }
        #expect(throws: AuthorityRenewalCheckpoint.Failure.invalidCheckpoint) {
            try AuthorityRenewalCheckpoint.stable(digest: Data([1])).recover(observedDigest: Data([1]))
        }
    }

    @Test("Checkpoint transaction resumes at each interruption boundary")
    func checkpointTransactionRecovery() throws {
        let original = Data("old signed fixture".utf8)
        let replacement = Data("new signed fixture".utf8)
        let oldDigest = try #require(CheckpointTransactionFixture.digest(original))
        let newDigest = try #require(CheckpointTransactionFixture.digest(replacement))
        let pending = AuthorityRenewalCheckpoint.pending(previous: oldDigest, next: newDigest)
        for alreadyWritten in [false, true] {
            var fixture = CheckpointTransactionFixture(checkpoint: pending, pendingBytes: replacement,
                journal: alreadyWritten ? replacement : original)
            if !alreadyWritten {
                #expect(try !fixture.recoverOneStep())
                #expect(fixture.journal == replacement)
            }
            #expect(try fixture.recoverOneStep())
            #expect(fixture.checkpoint == .stable(digest: newDigest))
            #expect(fixture.pendingBytes == nil)
            #expect(try fixture.recoverOneStep())
            fixture.journal = original
            #expect(throws: AuthorityRenewalCheckpoint.Failure.mismatch) { try fixture.recoverOneStep() }
        }
        var corrupted = CheckpointTransactionFixture(checkpoint: pending,
            pendingBytes: Data("wrong".utf8), journal: original)
        #expect(throws: AuthorityRenewalCheckpoint.Failure.mismatch) { try corrupted.recoverOneStep() }
        #expect(corrupted.journal == original)
        #expect(corrupted.checkpoint == pending)
        #expect(throws: AuthorityRenewalCheckpoint.Failure.pendingTooLarge) {
            try pending.verifyPendingArtifact(replacement, maximumBytes: replacement.count - 1)
        }
        #expect(throws: AuthorityRenewalCheckpoint.Failure.invalidCheckpoint) {
            try AuthorityRenewalCheckpoint.stable(digest: newDigest)
                .verifyPendingArtifact(replacement, maximumBytes: replacement.count)
        }
    }

    @Test("Pending journal artifact preserves existing files and checks its digest")
    func pendingArtifactStorage() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("pending.json")
        let bytes = Data("fixture journal".utf8)
        let digest = Data(SHA256.hash(data: bytes))
        let checkpoint = AuthorityRenewalCheckpoint.pending(previous: nil, next: digest)
        try AuthorityRenewalPendingArtifact.stage(bytes, at: path, checkpoint: checkpoint)
        #expect(try AuthorityRenewalPendingArtifact.load(from: path, checkpoint: checkpoint) == bytes)
        try AuthorityRenewalPendingArtifact.stage(bytes, at: path, checkpoint: checkpoint)
        #expect(try Data(contentsOf: path) == bytes)
        let link = root.appendingPathComponent("pending-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: path)
        #expect(throws: (any Error).self) {
            try AuthorityRenewalPendingArtifact.load(from: link, checkpoint: checkpoint)
        }
        #expect(throws: (any Error).self) {
            try AuthorityRenewalPendingArtifact.stage(bytes, at: link, checkpoint: checkpoint)
        }
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == path.path)
        #expect(try Data(contentsOf: path) == bytes)
        let fifo = root.appendingPathComponent("pending-fifo")
        let created = fifo.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return mkfifo(path, mode_t(0o600))
        }
        try #require(created == 0)
        #expect(throws: AuthorityRenewalPendingArtifact.Failure.invalidFile) {
            try AuthorityRenewalPendingArtifact.load(from: fifo, checkpoint: checkpoint)
        }
        #expect(throws: (any Error).self) {
            try AuthorityRenewalPendingArtifact.stage(bytes, at: fifo, checkpoint: checkpoint)
        }
        let corrupt = Data("partial fixture".utf8)
        try corrupt.write(to: path, options: .atomic)
        #expect(throws: AuthorityRenewalCheckpoint.Failure.mismatch) {
            try AuthorityRenewalPendingArtifact.load(from: path, checkpoint: checkpoint)
        }
        #expect(throws: (any Error).self) {
            try AuthorityRenewalPendingArtifact.stage(bytes, at: path, checkpoint: checkpoint)
        }
        #expect(try Data(contentsOf: path) == corrupt)
        let tooBig = Data(repeating: 0, count: AuthorityRenewalPendingArtifact.maximumBytes + 1)
        try tooBig.write(to: path, options: .atomic)
        #expect(throws: AuthorityRenewalPendingArtifact.Failure.tooLarge) {
            try AuthorityRenewalPendingArtifact.load(from: path, checkpoint: checkpoint)
        }
        #expect(try Data(contentsOf: path) == tooBig)
    }

    @Test("Separate renewal journal retains and verifies signed decisions")
    func renewalJournal() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let authority = CredentialAuthority()
        let network = NetworkID()
        let identity = NodeIdentity()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("renewal.json")
        let credential = try authority.issue(nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: network, environment: "test", validity: 120, serviceScopes: ["lan"], now: now)
        let request = try CredentialRenewalRequest.signed(credential: credential, identity: identity, requestID: UUID())
        let replacement = try authority.issue(nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: network, environment: "test", validity: 300, serviceScopes: ["lan"], now: now)
        let response = try CredentialRenewalResponse.signed(request: request, replacement: replacement, authority: authority)
        let record = AuthorityRenewalJournal.Record(request: request, response: response, validity: 300)
        let journal = try AuthorityRenewalJournal.open(url: path, networkID: network, environment: "test",
                                                        authority: authority)
        #expect(!FileManager.default.fileExists(atPath: path.path))
        try await journal.append(record)
        let bytes = try Data(contentsOf: path)
        try await journal.append(record)
        #expect(try Data(contentsOf: path) == bytes)
        let artifactPath = root.appendingPathComponent("pending-signed-journal.json")
        let artifactCheckpoint = AuthorityRenewalCheckpoint.pending(previous: nil,
            next: Data(SHA256.hash(data: bytes)))
        try AuthorityRenewalPendingArtifact.stage(bytes, at: artifactPath, checkpoint: artifactCheckpoint)
        let stagedBytes = try AuthorityRenewalPendingArtifact.load(from: artifactPath, checkpoint: artifactCheckpoint)
        #expect(stagedBytes == bytes)
        #expect(try AuthorityRenewalJournal.verifyArtifact(stagedBytes, networkID: network, environment: "test",
            authorityPublicKey: authority.publicKeyRepresentation, expectedDigest: Data(SHA256.hash(data: stagedBytes))) == [record])
        let stagedJournal = try AuthorityRenewalJournal.open(url: artifactPath, networkID: network,
            environment: "test", authority: authority, expectedDigest: Data(SHA256.hash(data: stagedBytes)))
        #expect(await stagedJournal.allRecords() == [record])
        let tampered = Data(String(decoding: bytes, as: UTF8.self)
            .replacingOccurrences(of: "\"validity\":300", with: "\"validity\":200").utf8)
        #expect(tampered != bytes)
        let tamperedPath = root.appendingPathComponent("pending-tampered-journal.json")
        let tamperedDigest = Data(SHA256.hash(data: tampered))
        let tamperedCheckpoint = AuthorityRenewalCheckpoint.pending(previous: nil, next: tamperedDigest)
        try AuthorityRenewalPendingArtifact.stage(tampered, at: tamperedPath, checkpoint: tamperedCheckpoint)
        #expect(try AuthorityRenewalPendingArtifact.load(from: tamperedPath, checkpoint: tamperedCheckpoint) == tampered)
        #expect(throws: AuthorityRenewalJournal.Failure.invalidJournal) {
            try AuthorityRenewalJournal.verifyArtifact(tampered, networkID: network, environment: "test",
                authorityPublicKey: authority.publicKeyRepresentation, expectedDigest: tamperedDigest)
        }
        #expect(throws: AuthorityRenewalJournal.Failure.invalidJournal) {
            try AuthorityRenewalJournal.open(url: tamperedPath, networkID: network, environment: "test",
                                              authority: authority, expectedDigest: tamperedDigest)
        }
        #expect(try Data(contentsOf: tamperedPath) == tampered)
        let reopened = try AuthorityRenewalJournal.open(url: path, networkID: network, environment: "test",
                                                         authority: authority)
        #expect(await reopened.allRecords() == [record])
        let otherIdentity = NodeIdentity()
        let otherCredential = try authority.issue(nodeID: otherIdentity.nodeID,
            nodePublicKey: otherIdentity.publicKeyRepresentation, networkID: network, environment: "test",
            validity: 120, serviceScopes: ["lan"], now: now)
        let otherRequest = try CredentialRenewalRequest.signed(credential: otherCredential,
            identity: otherIdentity, requestID: UUID())
        let otherReplacement = try authority.issue(nodeID: otherIdentity.nodeID,
            nodePublicKey: otherIdentity.publicKeyRepresentation, networkID: network, environment: "test",
            validity: 300, serviceScopes: ["lan"], now: now)
        let forged = try CredentialRenewalResponse.signed(request: otherRequest,
            replacement: otherReplacement, authority: CredentialAuthority())
        await #expect(throws: CredentialRenewalResponse.Error.invalidSignature) {
            try await reopened.append(.init(request: otherRequest, response: forged, validity: 300))
        }
        #expect(try Data(contentsOf: path) == bytes)
        let otherResponse = try CredentialRenewalResponse.signed(request: otherRequest,
            replacement: otherReplacement, authority: authority)
        let backup = root.appendingPathExtension("fixture-backup")
        defer { try? FileManager.default.removeItem(at: backup) }
        try FileManager.default.moveItem(at: root, to: backup)
        try Data([1]).write(to: root)
        await #expect(throws: (any Error).self) {
            try await reopened.append(.init(request: otherRequest, response: otherResponse, validity: 300))
        }
        #expect(await reopened.allRecords() == [record])
        try FileManager.default.removeItem(at: root)
        try FileManager.default.moveItem(at: backup, to: root)
        #expect(try Data(contentsOf: path) == bytes)
        await #expect(throws: AuthorityRenewalJournal.Failure.conflict) {
            try await reopened.append(.init(request: request, response: response, validity: 200))
        }
        try await reopened.append(.init(request: otherRequest, response: otherResponse, validity: 300))
        let current = try Data(contentsOf: path)
        let checkpoint = Data(SHA256.hash(data: current))
        let previousDigest = Data(SHA256.hash(data: bytes))
        let pendingState = AuthorityRenewalCheckpoint.pending(previous: previousDigest, next: checkpoint)
        let stageGate = LeaseTestGate()
        let cancelledStorage = JournalRecoveryStorageFixture(state: .stable(digest: previousDigest), journal: bytes,
            pending: nil, failAfterInstall: false, failAfterFinalize: false, stageGate: stageGate)
        let cancelledCoordinator = AuthorityRenewalJournalRecoveryCoordinator(storage: cancelledStorage,
            networkID: network, environment: "test", authorityPublicKey: authority.publicKeyRepresentation)
        let cancelledBegin = Task { try await cancelledCoordinator.begin(proposed: current) }
        await stageGate.waitUntilEntered()
        cancelledBegin.cancel()
        await stageGate.release()
        await #expect(throws: CancellationError.self) { try await cancelledBegin.value }
        #expect(await cancelledStorage.checkpoint() == .stable(digest: previousDigest))
        #expect(await cancelledStorage.pendingArtifact() == current)
        #expect(await cancelledStorage.currentJournal() == bytes)
        try await cancelledCoordinator.begin(proposed: current)
        #expect(await cancelledStorage.checkpoint() == pendingState)
        #expect(try await !cancelledCoordinator.resume())
        #expect(try await !cancelledCoordinator.resume())
        #expect(try await cancelledCoordinator.resume())
        #expect(await cancelledStorage.currentJournal() == current)
        let beginGate = LeaseTestGate()
        let committedStorage = JournalRecoveryStorageFixture(state: .stable(digest: previousDigest), journal: bytes,
            pending: nil, failAfterInstall: false, failAfterFinalize: false, beginGate: beginGate)
        let committedCoordinator = AuthorityRenewalJournalRecoveryCoordinator(storage: committedStorage,
            networkID: network, environment: "test", authorityPublicKey: authority.publicKeyRepresentation)
        let committedBegin = Task { try await committedCoordinator.begin(proposed: current) }
        await beginGate.waitUntilEntered()
        committedBegin.cancel()
        await beginGate.release()
        await #expect(throws: CancellationError.self) { try await committedBegin.value }
        #expect(await committedStorage.checkpoint() == pendingState)
        #expect(await committedStorage.currentJournal() == bytes)
        #expect(await committedStorage.pendingArtifact() == current)
        #expect(try await !committedCoordinator.resume())
        #expect(try await !committedCoordinator.resume())
        #expect(try await committedCoordinator.resume())
        #expect(await committedStorage.currentJournal() == current)
        for duringFinalization in [false, true] {
            let transitionGate = LeaseTestGate()
            let transitionStorage = JournalRecoveryStorageFixture(state: pendingState,
                journal: duringFinalization ? current : bytes, pending: current,
                failAfterInstall: false, failAfterFinalize: false,
                installGate: duringFinalization ? nil : transitionGate,
                finalizeGate: duringFinalization ? transitionGate : nil)
            let transitionCoordinator = AuthorityRenewalJournalRecoveryCoordinator(storage: transitionStorage,
                networkID: network, environment: "test", authorityPublicKey: authority.publicKeyRepresentation)
            let interrupted = Task { try await transitionCoordinator.resume() }
            await transitionGate.waitUntilEntered()
            interrupted.cancel()
            await transitionGate.release()
            await #expect(throws: CancellationError.self) { try await interrupted.value }
            #expect(await transitionStorage.currentJournal() == current)
            if !duringFinalization {
                #expect(await transitionStorage.checkpoint() == pendingState)
                #expect(try await !transitionCoordinator.resume())
            }
            #expect(await transitionStorage.checkpoint() == .stable(digest: checkpoint))
            #expect(try await transitionCoordinator.resume())
        }
        let fixtureJournalURL = root.appendingPathComponent("transaction-journal.json")
        let fixtureArtifactURL = root.appendingPathComponent("transaction-artifact.json")
        try bytes.write(to: fixtureJournalURL, options: .atomic)
        let fixtureCheckpoint = FixtureCheckpointStore(.stable(digest: previousDigest))
        let fileStageGate = LeaseTestGate()
        let interruptedFileStorage = FileRecoveryStorageFixture(checkpointStore: fixtureCheckpoint,
            journalURL: fixtureJournalURL, artifactURL: fixtureArtifactURL, stageGate: fileStageGate)
        let interruptedFileCoordinator = AuthorityRenewalJournalRecoveryCoordinator(storage: interruptedFileStorage,
            networkID: network, environment: "test", authorityPublicKey: authority.publicKeyRepresentation)
        let interruptedFileBegin = Task { try await interruptedFileCoordinator.begin(proposed: current) }
        await fileStageGate.waitUntilEntered()
        interruptedFileBegin.cancel()
        await fileStageGate.release()
        await #expect(throws: CancellationError.self) { try await interruptedFileBegin.value }
        #expect(await fixtureCheckpoint.read() == .stable(digest: previousDigest))
        #expect(try Data(contentsOf: fixtureJournalURL) == bytes)
        #expect(try Data(contentsOf: fixtureArtifactURL) == current)
        func fileCoordinator(failBeforeInstall: Bool = false) -> AuthorityRenewalJournalRecoveryCoordinator {
            let adapter = FileRecoveryStorageFixture(checkpointStore: fixtureCheckpoint,
                journalURL: fixtureJournalURL, artifactURL: fixtureArtifactURL, failBeforeInstall: failBeforeInstall)
            return AuthorityRenewalJournalRecoveryCoordinator(storage: adapter, networkID: network,
                environment: "test", authorityPublicKey: authority.publicKeyRepresentation)
        }
        try await fileCoordinator().begin(proposed: current)
        #expect(await fixtureCheckpoint.read() == pendingState)
        #expect(try Data(contentsOf: fixtureJournalURL) == bytes)
        #expect(try Data(contentsOf: fixtureArtifactURL) == current)
        await #expect(throws: RenewalFixtureError.injected) { try await fileCoordinator(failBeforeInstall: true).resume() }
        #expect(await fixtureCheckpoint.read() == pendingState)
        #expect(try Data(contentsOf: fixtureJournalURL) == bytes)
        #expect(try Data(contentsOf: fixtureArtifactURL) == current)
        #expect(try await !fileCoordinator().resume())
        #expect(try Data(contentsOf: fixtureJournalURL) == current)
        #expect(try await !fileCoordinator().resume())
        #expect(await fixtureCheckpoint.read() == .stable(digest: checkpoint))
        #expect(try await fileCoordinator().resume())
        #expect(try Data(contentsOf: fixtureArtifactURL) == current)
        let beginningStorage = JournalRecoveryStorageFixture(state: .stable(digest: previousDigest), journal: bytes,
            pending: nil, failAfterInstall: false, failAfterFinalize: false, failAfterStage: true, failAfterBegin: true)
        let beginning = AuthorityRenewalJournalRecoveryCoordinator(storage: beginningStorage, networkID: network,
            environment: "test", authorityPublicKey: authority.publicKeyRepresentation)
        await #expect(throws: RenewalFixtureError.injected) { try await beginning.begin(proposed: current) }
        #expect(await beginningStorage.checkpoint() == .stable(digest: previousDigest))
        #expect(await beginningStorage.pendingArtifact() == current)
        #expect(await beginningStorage.currentJournal() == bytes)
        // A staged orphan has not advanced the checkpoint and must not be
        // installed by recovery. It remains available for the same retry.
        #expect(try await beginning.resume())
        #expect(await beginningStorage.currentJournal() == bytes)
        #expect(await beginningStorage.pendingArtifact() == current)
        await #expect(throws: RenewalFixtureError.injected) { try await beginning.begin(proposed: current) }
        #expect(await beginningStorage.checkpoint() == pendingState)
        #expect(try await !beginning.resume())
        #expect(try await !beginning.resume())
        #expect(try await beginning.resume())
        #expect(await beginningStorage.currentJournal() == current)
        let conflictingBytes = Data("unrelated retained artifact".utf8)
        let conflictingStorage = JournalRecoveryStorageFixture(state: .stable(digest: previousDigest), journal: bytes,
            pending: conflictingBytes, failAfterInstall: false, failAfterFinalize: false)
        let conflictingRecovery = AuthorityRenewalJournalRecoveryCoordinator(storage: conflictingStorage, networkID: network,
            environment: "test", authorityPublicKey: authority.publicKeyRepresentation)
        await #expect(throws: RenewalFixtureError.staleBaseline) { try await conflictingRecovery.begin(proposed: current) }
        #expect(await conflictingStorage.pendingArtifact() == conflictingBytes)
        #expect(await conflictingStorage.checkpoint() == .stable(digest: previousDigest))
        #expect(await conflictingStorage.currentJournal() == bytes)
        #expect(try await conflictingRecovery.resume())
        #expect(await conflictingStorage.pendingArtifact() == conflictingBytes)
        #expect(await conflictingStorage.currentJournal() == bytes)
        #expect(try AuthorityRenewalJournalRecovery.prepare(checkpoint: .stable(digest: previousDigest),
            current: bytes, proposed: current, networkID: network, environment: "test",
            authorityPublicKey: authority.publicKeyRepresentation) == pendingState)
        #expect(throws: AuthorityRenewalJournalRecovery.Failure.notAppendOnly) {
            try AuthorityRenewalJournalRecovery.prepare(checkpoint: .stable(digest: checkpoint),
                current: current, proposed: bytes, networkID: network, environment: "test",
                authorityPublicKey: authority.publicKeyRepresentation)
        }
        #expect(throws: AuthorityRenewalCheckpoint.Failure.mismatch) {
            try AuthorityRenewalJournalRecovery.prepare(checkpoint: .stable(digest: checkpoint),
                current: bytes, proposed: current, networkID: network, environment: "test",
                authorityPublicKey: authority.publicKeyRepresentation)
        }
        #expect(throws: AuthorityRenewalJournal.Failure.invalidJournal) {
            try AuthorityRenewalJournalRecovery.prepare(checkpoint: .stable(digest: previousDigest),
                current: bytes, proposed: tampered, networkID: network, environment: "test",
                authorityPublicKey: authority.publicKeyRepresentation)
        }
        let storage = JournalRecoveryStorageFixture(state: pendingState, journal: bytes, pending: current,
                                                     failAfterInstall: true, failAfterFinalize: true)
        func recoveryCoordinator() -> AuthorityRenewalJournalRecoveryCoordinator {
            AuthorityRenewalJournalRecoveryCoordinator(storage: storage, networkID: network,
                environment: "test", authorityPublicKey: authority.publicKeyRepresentation)
        }
        await #expect(throws: RenewalFixtureError.injected) { try await recoveryCoordinator().resume() }
        #expect(await storage.currentJournal() == current)
        #expect(await storage.checkpoint() == pendingState)
        await #expect(throws: RenewalFixtureError.injected) { try await recoveryCoordinator().resume() }
        #expect(await storage.checkpoint() == .stable(digest: checkpoint))
        #expect(try await recoveryCoordinator().resume())
        let changedCheckpoint = AuthorityRenewalCheckpoint.stable(digest: previousDigest)
        let competingStorage = JournalRecoveryStorageFixture(state: pendingState, journal: current, pending: current,
            failAfterInstall: false, failAfterFinalize: false, competingCheckpoint: changedCheckpoint)
        let competingRecovery = AuthorityRenewalJournalRecoveryCoordinator(storage: competingStorage, networkID: network,
            environment: "test", authorityPublicKey: authority.publicKeyRepresentation)
        await #expect(throws: RenewalFixtureError.staleBaseline) { try await competingRecovery.resume() }
        #expect(await competingStorage.checkpoint() == changedCheckpoint)
        #expect(await competingStorage.currentJournal() == current)
        #expect(try AuthorityRenewalJournalRecovery.decide(checkpoint: pendingState, current: bytes, pending: current,
            networkID: network, environment: "test", authorityPublicKey: authority.publicKeyRepresentation) == .install(current))
        #expect(try AuthorityRenewalJournalRecovery.decide(checkpoint: pendingState, current: current, pending: current,
            networkID: network, environment: "test", authorityPublicKey: authority.publicKeyRepresentation) == .finalize)
        #expect(throws: AuthorityRenewalJournalRecovery.Failure.missingPendingArtifact) {
            try AuthorityRenewalJournalRecovery.decide(checkpoint: pendingState, current: bytes, pending: nil,
                networkID: network, environment: "test", authorityPublicKey: authority.publicKeyRepresentation)
        }
        #expect(throws: AuthorityRenewalCheckpoint.Failure.mismatch) {
            try AuthorityRenewalJournalRecovery.decide(checkpoint: pendingState, current: bytes, pending: tampered,
                networkID: network, environment: "test", authorityPublicKey: authority.publicKeyRepresentation)
        }
        let badPendingState = AuthorityRenewalCheckpoint.pending(previous: previousDigest, next: tamperedDigest)
        #expect(throws: AuthorityRenewalJournal.Failure.invalidJournal) {
            try AuthorityRenewalJournalRecovery.decide(checkpoint: badPendingState, current: bytes, pending: tampered,
                networkID: network, environment: "test", authorityPublicKey: authority.publicKeyRepresentation)
        }
        #expect(throws: AuthorityRenewalJournal.Failure.invalidJournal) {
            try AuthorityRenewalJournalRecovery.decide(checkpoint: .pending(previous: nil, next: checkpoint),
                current: nil, pending: current, networkID: network, environment: "test",
                authorityPublicKey: CredentialAuthority().publicKeyRepresentation)
        }
        #expect(throws: AuthorityRenewalCheckpoint.Failure.mismatch) {
            try AuthorityRenewalJournalRecovery.decide(checkpoint: .stable(digest: checkpoint), current: bytes, pending: nil,
                networkID: network, environment: "test", authorityPublicKey: authority.publicKeyRepresentation)
        }
        let checked = try AuthorityRenewalJournal.open(url: path, networkID: network, environment: "test",
                                                        authority: authority, expectedDigest: checkpoint)
        #expect(await checked.allRecords().count == 2)
        try bytes.write(to: path, options: .atomic)
        #expect(throws: AuthorityRenewalJournal.Failure.checkpointMismatch) {
            try AuthorityRenewalJournal.open(url: path, networkID: network, environment: "test",
                                              authority: authority, expectedDigest: checkpoint)
        }
        #expect(try Data(contentsOf: path) == bytes)
        let missing = root.appendingPathComponent("missing.json")
        #expect(throws: AuthorityRenewalJournal.Failure.checkpointMismatch) {
            try AuthorityRenewalJournal.open(url: missing, networkID: network, environment: "test",
                                              authority: authority, expectedDigest: checkpoint)
        }
        #expect(throws: AuthorityRenewalJournal.Failure.invalidJournal) {
            try AuthorityRenewalJournal.open(url: path, networkID: NetworkID(), environment: "test",
                                              authority: authority)
        }
        let altered = Data(String(decoding: bytes, as: UTF8.self)
            .replacingOccurrences(of: "\"validity\":300", with: "\"validity\":200").utf8)
        #expect(altered != bytes)
        try altered.write(to: path, options: .atomic)
        #expect(throws: AuthorityRenewalJournal.Failure.invalidJournal) {
            try AuthorityRenewalJournal.open(url: path, networkID: network, environment: "test", authority: authority)
        }
        #expect(try Data(contentsOf: path) == altered)
        let corrupt = bytes + Data(" ".utf8)
        try corrupt.write(to: path, options: .atomic)
        #expect(throws: AuthorityRenewalJournal.Failure.invalidJournal) {
            try AuthorityRenewalJournal.open(url: path, networkID: network, environment: "test",
                                              authority: authority)
        }
        #expect(try Data(contentsOf: path) == corrupt)
    }

    @Test("Renewal ledger extensions are incompatible with legacy canonical readers")
    func legacyLedgerCompatibility() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let authority = CredentialAuthority()
        let network = NetworkID()
        let identity = NodeIdentity()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("trust.json")
        let server = try await AuthorityTrustStateCoordinator.open(authority: authority, networkID: network,
            environment: "test", ledgerURL: path, now: now)
        let original = try authority.issue(nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: network, environment: "test", validity: 120, serviceScopes: ["lan"], now: now)
        try await server.approve(credential: original, certificatePublicKey: identity.publicKeyRepresentation, now: now)
        let before = try Data(contentsOf: path)
        let legacyBefore = try JSONDecoder().decode(LegacyLedger.self, from: before)
        #expect(try ProfileMembershipAuthority.canonicalEncoder().encode(legacyBefore) == before)
        let request = try CredentialRenewalRequest.signed(credential: original, identity: identity, requestID: UUID())
        _ = try await server.stageRenewal(request, validity: 300, now: now)
        let after = try Data(contentsOf: path)
        let legacyAfter = try JSONDecoder().decode(LegacyLedger.self, from: after)
        // A legacy reader decodes unknown keys but rejects the re-encoded bytes.
        #expect(try ProfileMembershipAuthority.canonicalEncoder().encode(legacyAfter) != after)
        #expect(legacyAfter.membership == legacyBefore.membership)
        #expect(legacyAfter.revocations == legacyBefore.revocations)
    }

    @Test("Sequential renewals retain their decisions and reject competing requests")
    func sequentialRenewals() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let authority = CredentialAuthority()
        let network = NetworkID()
        let identity = NodeIdentity()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("trust.json")
        let server = try await AuthorityTrustStateCoordinator.open(authority: authority, networkID: network,
            environment: "test", ledgerURL: path, now: now)
        let original = try authority.issue(nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: network, environment: "test", validity: 120, serviceScopes: ["lan"], now: now)
        try await server.approve(credential: original, certificatePublicKey: identity.publicKeyRepresentation, now: now)
        let first = try CredentialRenewalRequest.signed(credential: original, identity: identity, requestID: UUID())
        let firstResponse = try await server.stageRenewal(first, validity: 300, now: now)
        let firstConfirmation = try CredentialRenewalConfirmation.signed(response: firstResponse, identity: identity)
        _ = try await server.activateRenewal(first, confirmation: firstConfirmation, now: now)
        let second = try CredentialRenewalRequest.signed(credential: firstResponse.replacement, identity: identity, requestID: UUID())
        let secondResponse = try await server.stageRenewal(second, validity: 300, now: now.addingTimeInterval(1))
        let competing = try CredentialRenewalRequest.signed(credential: firstResponse.replacement, identity: identity, requestID: UUID())
        await #expect(throws: AuthorityTrustStateError.renewalConflict) {
            try await server.stageRenewal(competing, validity: 300, now: now.addingTimeInterval(1))
        }
        let reopened = try await AuthorityTrustStateCoordinator.open(authority: authority, networkID: network,
            environment: "test", ledgerURL: path, now: now.addingTimeInterval(1))
        #expect(try await reopened.stageRenewal(first, validity: 300, now: now.addingTimeInterval(1)) == firstResponse)
        #expect(try await reopened.stageRenewal(second, validity: 300, now: now.addingTimeInterval(1)) == secondResponse)
        let confirmation = try CredentialRenewalConfirmation.signed(response: secondResponse, identity: identity)
        _ = try await reopened.activateRenewal(second, confirmation: confirmation, now: now.addingTimeInterval(1))
        #expect(await reopened.membershipSnapshot().claims.records.first?.credential == secondResponse.replacement)
        await #expect(throws: (any Error).self) {
            try await reopened.stageRenewal(first, validity: 300, now: now.addingTimeInterval(1))
        }
    }

    @Test("Recovery retains the original baseline after a partial trust installation")
    func renewalRecoveryAfterPartialTrust() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let authority = CredentialAuthority()
        let network = NetworkID()
        let identity = NodeIdentity()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try await AuthorityTrustStateCoordinator.open(authority: authority, networkID: network,
            environment: "test", ledgerURL: root.appendingPathComponent("authority.json"), now: now)
        let original = try authority.issue(nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: network, environment: "test", validity: 120, serviceScopes: ["lan"], now: now)
        try await server.approve(credential: original, certificatePublicKey: identity.publicKeyRepresentation, now: now)
        let baseline = CredentialRenewalPublishedTrust(membership: await server.membershipSnapshot(),
                                                        revocations: await server.revocationSnapshot())
        let stepStorage = FixtureStepStorage(.init(credential: original, trust: baseline))
        let installer = CredentialRenewalStepInstaller(storage: stepStorage)
        let path = root.appendingPathComponent("pending.json")
        let store = try PendingCredentialRenewalStore.open(fileURL: path, networkID: network, nodeID: identity.nodeID)
        let request = try CredentialRenewalRequest.signed(credential: original, identity: identity, requestID: UUID())
        try await store.stage(request)
        try await store.stageBaseline(baseline, trustedAuthorityPublicKey: authority.publicKeyRepresentation, now: now)
        await #expect(throws: CredentialVerificationError.expired) {
            try await store.verifiedBaseline(trustedAuthorityPublicKey: authority.publicKeyRepresentation,
                                             now: now.addingTimeInterval(121))
        }
        let authorityClock = MutableFixtureClock(now)
        let transport = CredentialRenewalHTTPClient(transport: LoopbackRenewalHTTP(handler:
            CredentialRenewalHTTPHandler(authority: server, validity: 300, clock: { authorityClock.now() })))
        let first = CredentialRenewalRecoveryCoordinator(store: store, identity: identity,
            authorityPublicKey: authority.publicKeyRepresentation, transport: transport, installer: installer)
        await #expect(throws: RenewalFixtureError.injected) { try await first.resume(now: { now }) }
        #expect(await stepStorage.read().trust.membership != baseline.membership)
        #expect(await stepStorage.read().credential == original)
        let reopened = try PendingCredentialRenewalStore.open(fileURL: path, networkID: network, nodeID: identity.nodeID)
        #expect(try await reopened.verifiedBaseline(trustedAuthorityPublicKey: authority.publicKeyRepresentation, now: now) == baseline)
        let retry = CredentialRenewalRecoveryCoordinator(store: reopened, identity: identity,
            authorityPublicKey: authority.publicKeyRepresentation, transport: transport, installer: installer)
        let afterExpiry = now.addingTimeInterval(121)
        authorityClock.set(afterExpiry)
        await #expect(throws: RenewalFixtureError.injected) { try await retry.resume(now: { afterExpiry }) }
        await #expect(throws: RenewalFixtureError.injected) { try await retry.resume(now: { afterExpiry }) }
        try await retry.resume(now: { afterExpiry })
        #expect(await reopened.pending() == nil)
        #expect(await stepStorage.read().credential != original)
    }

    @Test("Recovery resumes after each temporary trust file installation step")
    func renewalRecoveryWithTemporaryTrustFiles() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let authority = CredentialAuthority()
        let network = NetworkID()
        let identity = NodeIdentity()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try await AuthorityTrustStateCoordinator.open(authority: authority, networkID: network,
            environment: "test", ledgerURL: root.appendingPathComponent("authority.json"), now: now)
        let original = try authority.issue(nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: network, environment: "test", validity: 120, serviceScopes: ["lan"], now: now)
        try await server.approve(credential: original, certificatePublicKey: identity.publicKeyRepresentation, now: now)
        let baseline = CredentialRenewalPublishedTrust(membership: await server.membershipSnapshot(),
                                                        revocations: await server.revocationSnapshot())
        let storage = try FileStepStorageFixture(root: root, credential: original, trust: baseline)
        let path = root.appendingPathComponent("pending.json")
        let store = try PendingCredentialRenewalStore.open(fileURL: path, networkID: network, nodeID: identity.nodeID)
        let request = try CredentialRenewalRequest.signed(credential: original, identity: identity, requestID: UUID())
        try await store.stage(request)
        try await store.stageBaseline(baseline, trustedAuthorityPublicKey: authority.publicKeyRepresentation, now: now)
        let transport = CredentialRenewalHTTPClient(transport: LoopbackRenewalHTTP(handler:
            CredentialRenewalHTTPHandler(authority: server, validity: 300, clock: { now })))

        for step in 0..<3 {
            let reopened = try PendingCredentialRenewalStore.open(fileURL: path, networkID: network, nodeID: identity.nodeID)
            #expect(try await reopened.verifiedBaseline(trustedAuthorityPublicKey: authority.publicKeyRepresentation, now: now) == baseline)
            let recovery = CredentialRenewalRecoveryCoordinator(store: reopened, identity: identity,
                authorityPublicKey: authority.publicKeyRepresentation, transport: transport,
                installer: CredentialRenewalStepInstaller(storage: storage))
            await #expect(throws: RenewalFixtureError.injected) { try await recovery.resume(now: { now }) }
            let current = try await storage.read()
            #expect(current.trust.membership != baseline.membership)
            if step < 2 { #expect(current.credential == original) }
            else { #expect(current.credential != original) }
            #expect(await reopened.pending() == request)
        }
        let reopened = try PendingCredentialRenewalStore.open(fileURL: path, networkID: network, nodeID: identity.nodeID)
        let recovery = CredentialRenewalRecoveryCoordinator(store: reopened, identity: identity,
            authorityPublicKey: authority.publicKeyRepresentation, transport: transport,
            installer: CredentialRenewalStepInstaller(storage: storage))
        try await recovery.resume(now: { now })
        let installed = try await storage.read()
        #expect(installed.credential != original)
        let publishedMembership = await server.membershipSnapshot()
        let publishedRevocations = await server.revocationSnapshot()
        #expect(installed.trust.membership == publishedMembership)
        #expect(installed.trust.revocations == publishedRevocations)
        #expect(await reopened.pending() == nil)
    }

    @Test("Recovery retains the trust lease through an interrupted file installation")
    func leasedRenewalRecoveryWithTemporaryTrustFiles() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let authority = CredentialAuthority()
        let network = NetworkID()
        let identity = NodeIdentity()
        let profile = NetworkProfileID()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try await AuthorityTrustStateCoordinator.open(authority: authority, networkID: network,
            environment: "test", ledgerURL: root.appendingPathComponent("authority.json"), now: now)
        let original = try authority.issue(nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: network, environment: "test", validity: 120, serviceScopes: ["lan"], now: now)
        try await server.approve(credential: original, certificatePublicKey: identity.publicKeyRepresentation, now: now)
        let baseline = CredentialRenewalPublishedTrust(membership: await server.membershipSnapshot(),
                                                        revocations: await server.revocationSnapshot())
        let gate = LeaseTestGate()
        let storage = try FileStepStorageFixture(root: root, credential: original, trust: baseline, firstWriteGate: gate)
        let store = try PendingCredentialRenewalStore.open(fileURL: root.appendingPathComponent("pending.json"),
                                                            networkID: network, nodeID: identity.nodeID)
        let request = try CredentialRenewalRequest.signed(credential: original, identity: identity, requestID: UUID())
        try await store.stage(request)
        try await store.stageBaseline(baseline, trustedAuthorityPublicKey: authority.publicKeyRepresentation, now: now)
        let transport = CredentialRenewalHTTPClient(transport: LoopbackRenewalHTTP(handler:
            CredentialRenewalHTTPHandler(authority: server, validity: 300, clock: { now })))
        let recovery = CredentialRenewalRecoveryCoordinator(store: store, identity: identity,
            authorityPublicKey: authority.publicKeyRepresentation, transport: transport,
            installer: CredentialRenewalStepInstaller(storage: storage))
        let first = Task {
            try await CredentialTrustMutationLease.withAsyncLease(lockRoot: root, profileID: profile) {
                try await recovery.resume(now: { now })
            }
        }
        await gate.waitUntilEntered()
        let partial = try await storage.read()
        #expect(partial.trust.membership != baseline.membership)
        #expect(partial.credential == original)
        #expect(throws: AuthorityLedgerLease.Failure.alreadyOwned) {
            try CredentialTrustMutationLease.withLease(lockRoot: root, profileID: profile) {
                try Data("competing".utf8).write(to: storage.membershipURL, options: .atomic)
            }
        }
        #expect(try await storage.read() == partial)
        await gate.release()
        await #expect(throws: RenewalFixtureError.injected) { try await first.value }
        #expect(await store.pending() == request)
        let pendingURL = root.appendingPathComponent("pending.json")
        let readPending: @Sendable () async throws -> Bool = {
            let fresh = try PendingCredentialRenewalStore.open(fileURL: pendingURL, networkID: network, nodeID: identity.nodeID)
            return await fresh.pending() != nil
        }
        await #expect(throws: CredentialTrustOrdinaryAccess.Failure.recoveryRequired) {
            try await CredentialTrustOrdinaryAccess.perform(lockRoot: root, profileID: profile,
                                                            hasPendingRenewal: readPending) {
                try Data("forbidden".utf8).write(to: storage.membershipURL, options: .atomic)
            }
        }
        #expect(try await storage.read() == partial)
        for _ in 0..<2 {
            await #expect(throws: RenewalFixtureError.injected) {
                try await CredentialTrustMutationLease.withAsyncLease(lockRoot: root, profileID: profile) {
                    try await recovery.resume(now: { now })
                }
            }
        }
        try await CredentialTrustMutationLease.withAsyncLease(lockRoot: root, profileID: profile) {
            try await recovery.resume(now: { now })
        }
        let installed = try await storage.read()
        let publishedMembership = await server.membershipSnapshot()
        #expect(installed.trust.membership == publishedMembership)
        #expect(installed.credential != original)
        #expect(await store.pending() == nil)
        let ordinary = try await CredentialTrustOrdinaryAccess.perform(lockRoot: root, profileID: profile,
            hasPendingRenewal: readPending) { try await storage.read() }
        #expect(ordinary == installed)
        try Data("invalid".utf8).write(to: pendingURL, options: .atomic)
        await #expect(throws: PendingCredentialRenewalStore.Error.invalidSnapshot) {
            try await CredentialTrustOrdinaryAccess.perform(lockRoot: root, profileID: profile,
                hasPendingRenewal: readPending) { throw RenewalFixtureError.injected }
        }
    }

    @Test("Ordinary trust admission retains its lease while a cancelled pending-state read drains")
    func ordinaryTrustAdmissionCancellationDrainsPendingRead() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = NetworkProfileID()
        let gate = LeaseTestGate()
        let marker = root.appendingPathComponent("ordinary-write")
        let task = Task {
            try await CredentialTrustOrdinaryAccess.perform(lockRoot: root, profileID: profile) {
                await gate.hold()
                return false
            } operation: {
                try Data("unexpected".utf8).write(to: marker)
            }
        }
        await gate.waitUntilEntered()
        task.cancel()
        #expect(throws: AuthorityLedgerLease.Failure.alreadyOwned) {
            try CredentialTrustMutationLease.withLease(lockRoot: root, profileID: profile) {}
        }
        await gate.release()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        try CredentialTrustMutationLease.withLease(lockRoot: root, profileID: profile) {}
    }

    @Test("Long-offline partial recovery requires refreshed current revocations")
    func partialRenewalAfterLongOffline() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let later = now.addingTimeInterval(86_500)
        let authority = CredentialAuthority()
        let network = NetworkID()
        let identity = NodeIdentity()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try await AuthorityTrustStateCoordinator.open(authority: authority, networkID: network,
            environment: "test", ledgerURL: root.appendingPathComponent("authority.json"), now: now)
        let original = try authority.issue(nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: network, environment: "test", validity: 120, serviceScopes: ["lan"], now: now)
        try await server.approve(credential: original, certificatePublicKey: identity.publicKeyRepresentation, now: now)
        let baseline = CredentialRenewalPublishedTrust(membership: await server.membershipSnapshot(),
                                                        revocations: await server.revocationSnapshot())
        let storage = FixtureStepStorage(.init(credential: original, trust: baseline))
        let path = root.appendingPathComponent("pending.json")
        let store = try PendingCredentialRenewalStore.open(fileURL: path, networkID: network, nodeID: identity.nodeID)
        let request = try CredentialRenewalRequest.signed(credential: original, identity: identity, requestID: UUID())
        try await store.stage(request)
        let clock = MutableFixtureClock(now)
        let transport = CredentialRenewalHTTPClient(transport: LoopbackRenewalHTTP(handler:
            CredentialRenewalHTTPHandler(authority: server, validity: 200_000, clock: { clock.now() })))
        let recovery = CredentialRenewalRecoveryCoordinator(store: store, identity: identity,
            authorityPublicKey: authority.publicKeyRepresentation, transport: transport,
            installer: CredentialRenewalStepInstaller(storage: storage))
        await #expect(throws: RenewalFixtureError.injected) { try await recovery.resume(now: { now }) }
        let partial = await storage.read()
        clock.set(later)
        try await server.refreshRevocationSnapshot(now: later)
        await #expect(throws: LANHandshakeError.staleRevocationSnapshot) { try await recovery.resume(now: { later }) }
        #expect(await storage.read() == partial)
        #expect(await store.pending() == request)
        let unchangedRefresh = CredentialRenewalRecoveryCoordinator(store: store, identity: identity,
            authorityPublicKey: authority.publicKeyRepresentation, transport: transport,
            installer: CredentialRenewalStepInstaller(storage: storage), trustRefresher: NoopTrustRefresher())
        await #expect(throws: LANHandshakeError.staleRevocationSnapshot) {
            try await unchangedRefresh.resume(now: { later })
        }
        #expect(await storage.read() == partial)
        #expect(await store.pending() == request)
        // The injected refresher uses the HTTP client and endpoint through a
        // disposable loopback; production network and app storage are untouched.
        let revocationStore = FileRevocationSnapshotStore(fileURL: root.appendingPathComponent("fixture-revocations.json"))
        try revocationStore.saveSnapshot(baseline.revocations)
        let distributor = RevocationSnapshotDistributor(trustedAuthorityPublicKey: authority.publicKeyRepresentation,
                                                         now: { later })
        let endpoint = await server.revocationEndpoint
        let requester = RevocationSnapshotNetworkClient(transport: LoopbackRevocationHTTP(endpoint: endpoint, now: later))
        let checkedStore = CredentialRenewalMonotonicRevocationStore(underlying: revocationStore,
            authorityPublicKey: authority.publicKeyRepresentation, now: { later })
        let refresh = RevocationRefreshController(distributor: distributor, requester: requester,
            store: checkedStore, policy: try RevocationRefreshPolicy(), now: { later })
        let refresher = FixtureTrustRefresher(refreshController: refresh, revocationStore: revocationStore,
            storage: storage, authorityPublicKey: authority.publicKeyRepresentation, now: later)
        let resumed = CredentialRenewalRecoveryCoordinator(store: store, identity: identity,
            authorityPublicKey: authority.publicKeyRepresentation, transport: transport,
            installer: CredentialRenewalStepInstaller(storage: storage), trustRefresher: refresher)
        await #expect(throws: RenewalFixtureError.injected) { try await resumed.resume(now: { later }) }
        try await resumed.resume(now: { later })
        #expect(await store.pending() == nil)
        #expect(await storage.read().credential != original)
    }

    @Test("Renewal revocation refresh rejects dropped or rolled-back records")
    func renewalRevocationRefreshMonotonicity() throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let authority = CredentialAuthority()
        let revoked = CredentialRevocation(credentialID: UUID(),
            revokedAtMilliseconds: Int64(now.timeIntervalSince1970 * 1_000), reason: "fixture")
        let previous = try authority.issueRevocationSnapshot(revocations: [revoked], now: now)
        let later = now.addingTimeInterval(1)
        let valid = try authority.issueRevocationSnapshot(revocations: [revoked], now: later)
        let dropped = try authority.issueRevocationSnapshot(revocations: [], now: later)
        try CredentialRenewalRevocationRefreshVerifier.verify(previous: previous, candidate: valid,
            authorityPublicKey: authority.publicKeyRepresentation, now: later)
        #expect(throws: CredentialRenewalRevocationRefreshVerifier.Failure.rollback) {
            try CredentialRenewalRevocationRefreshVerifier.verify(previous: previous, candidate: dropped,
                authorityPublicKey: authority.publicKeyRepresentation, now: later)
        }
        #expect(throws: CredentialRenewalRevocationRefreshVerifier.Failure.rollback) {
            try CredentialRenewalRevocationRefreshVerifier.verify(previous: valid, candidate: previous,
                authorityPublicKey: authority.publicKeyRepresentation, now: later)
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let rawStore = FileRevocationSnapshotStore(fileURL: root.appendingPathComponent("revocations.json"))
        let checkedStore = CredentialRenewalMonotonicRevocationStore(underlying: rawStore,
            authorityPublicKey: authority.publicKeyRepresentation, now: { later })
        #expect(throws: CredentialRenewalMonotonicRevocationStore.Failure.missingBaseline) {
            try checkedStore.saveSnapshot(valid)
        }
        try rawStore.saveSnapshot(previous)
        #expect(throws: CredentialRenewalRevocationRefreshVerifier.Failure.rollback) {
            try checkedStore.saveSnapshot(dropped)
        }
        #expect(try rawStore.loadSnapshot() == previous)
        try checkedStore.saveSnapshot(valid)
        #expect(try rawStore.loadSnapshot() == valid)
    }

    @Test("Historical baseline can be verified after its revocation snapshot ages")
    func historicalBaselineAfterOffline() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let authority = CredentialAuthority()
        let network = NetworkID()
        let identity = NodeIdentity()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try await AuthorityTrustStateCoordinator.open(authority: authority, networkID: network,
            environment: "test", ledgerURL: root.appendingPathComponent("authority.json"), now: now)
        let original = try authority.issue(nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: network, environment: "test", validity: 120, serviceScopes: ["lan"], now: now)
        try await server.approve(credential: original, certificatePublicKey: identity.publicKeyRepresentation, now: now)
        let baseline = CredentialRenewalPublishedTrust(membership: await server.membershipSnapshot(),
                                                        revocations: await server.revocationSnapshot())
        let request = try CredentialRenewalRequest.signed(credential: original, identity: identity, requestID: UUID())
        let response = try await server.stageRenewal(request, validity: 200_000, now: now)
        let confirmation = try CredentialRenewalConfirmation.signed(response: response, identity: identity)
        let store = try PendingCredentialRenewalStore.open(fileURL: root.appendingPathComponent("pending.json"),
                                                            networkID: network, nodeID: identity.nodeID)
        try await store.stage(request)
        try await store.stageBaseline(baseline, trustedAuthorityPublicKey: authority.publicKeyRepresentation, now: now)
        try await store.stageResponse(response, trustedAuthorityPublicKey: authority.publicKeyRepresentation,
                                      revokedCredentialIDs: [], now: now)
        try await store.stageConfirmation(confirmation)
        let later = now.addingTimeInterval(86_500)
        #expect(try await store.verifiedBaseline(trustedAuthorityPublicKey: authority.publicKeyRepresentation, now: later) == baseline)
        #expect(throws: LANHandshakeError.staleRevocationSnapshot) {
            try LANHandshakeAuthenticator.validatedRevokedCredentialIDs(in: baseline.revocations,
                trustedAuthorityPublicKey: authority.publicKeyRepresentation, now: later)
        }
    }

    @Test("Revocation blocks a partially installed renewal without discarding recovery")
    func revokedDuringPartialRenewal() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let authority = CredentialAuthority()
        let network = NetworkID()
        let identity = NodeIdentity()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try await AuthorityTrustStateCoordinator.open(authority: authority, networkID: network,
            environment: "test", ledgerURL: root.appendingPathComponent("authority.json"), now: now)
        let original = try authority.issue(nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: network, environment: "test", validity: 120, serviceScopes: ["lan"], now: now)
        try await server.approve(credential: original, certificatePublicKey: identity.publicKeyRepresentation, now: now)
        let baseline = CredentialRenewalPublishedTrust(membership: await server.membershipSnapshot(),
                                                        revocations: await server.revocationSnapshot())
        let storage = FixtureStepStorage(.init(credential: original, trust: baseline))
        let path = root.appendingPathComponent("pending.json")
        let store = try PendingCredentialRenewalStore.open(fileURL: path, networkID: network, nodeID: identity.nodeID)
        let request = try CredentialRenewalRequest.signed(credential: original, identity: identity, requestID: UUID())
        try await store.stage(request)
        let authorityClock = MutableFixtureClock(now)
        let transport = CredentialRenewalHTTPClient(transport: LoopbackRenewalHTTP(handler:
            CredentialRenewalHTTPHandler(authority: server, validity: 300, clock: { authorityClock.now() })))
        let recovery = CredentialRenewalRecoveryCoordinator(store: store, identity: identity,
            authorityPublicKey: authority.publicKeyRepresentation, transport: transport,
            installer: CredentialRenewalStepInstaller(storage: storage))
        await #expect(throws: RenewalFixtureError.injected) { try await recovery.resume(now: { now }) }
        let partial = await storage.read()
        #expect(partial.credential == original)
        #expect(partial.trust.membership != baseline.membership)
        try await server.removeAndRevoke(nodeID: identity.nodeID, reason: "fixture", now: now)
        let afterExpiry = now.addingTimeInterval(121)
        authorityClock.set(afterExpiry)
        let reopened = try PendingCredentialRenewalStore.open(fileURL: path, networkID: network, nodeID: identity.nodeID)
        let retry = CredentialRenewalRecoveryCoordinator(store: reopened, identity: identity,
            authorityPublicKey: authority.publicKeyRepresentation, transport: transport,
            installer: CredentialRenewalStepInstaller(storage: storage))
        await #expect(throws: CredentialRenewalWire.Error.httpStatus(403)) { try await retry.resume(now: { afterExpiry }) }
        #expect(await storage.read() == partial)
        #expect(await reopened.pending() == request)
        #expect(try await reopened.verifiedBaseline(trustedAuthorityPublicKey: authority.publicKeyRepresentation, now: now) == baseline)
    }

    @Test("Confirmed renewal activation is replayable and cannot restore revoked access")
    func activateConfirmedRenewal() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let authority = CredentialAuthority()
        let network = NetworkID()
        let identity = NodeIdentity()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("trust.json")
        let coordinator = try await AuthorityTrustStateCoordinator.open(
            authority: authority, networkID: network, environment: "test", ledgerURL: path, now: now)
        let original = try authority.issue(nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: network, environment: "test", validity: 120, serviceScopes: ["lan"], now: now)
        try await coordinator.approve(credential: original, certificatePublicKey: identity.publicKeyRepresentation, now: now)
        let before = await coordinator.membershipSnapshot()
        let beforeRevocations = await coordinator.revocationSnapshot()
        let request = try CredentialRenewalRequest.signed(credential: original, identity: identity, requestID: UUID())
        let response = try await coordinator.stageRenewal(request, validity: 300, now: now)
        let confirmation = try CredentialRenewalConfirmation.signed(response: response, identity: identity)
        await #expect(throws: RenewalCandidateVerifier.Error.notCurrentMember) {
            try await coordinator.renewalPublishedTrust(request, confirmation: confirmation, now: now)
        }
        let alternateRequest = try CredentialRenewalRequest.signed(credential: original, identity: identity, requestID: UUID())
        let alternateResponse = try CredentialRenewalResponse.signed(request: alternateRequest,
            replacement: response.replacement, authority: authority)
        let alternateConfirmation = try CredentialRenewalConfirmation.signed(response: alternateResponse, identity: identity)
        await #expect(throws: CredentialRenewalConfirmation.Error.responseMismatch) {
            try await coordinator.activateRenewal(request, confirmation: alternateConfirmation, now: now)
        }
        #expect(await coordinator.membershipSnapshot() == before)
        let backup = root.appendingPathExtension("fixture-backup")
        defer { try? FileManager.default.removeItem(at: backup) }
        try FileManager.default.moveItem(at: root, to: backup)
        try Data([1]).write(to: root)
        await #expect(throws: (any Error).self) {
            try await coordinator.activateRenewal(request, confirmation: confirmation, now: now)
        }
        #expect(await coordinator.membershipSnapshot() == before)
        try FileManager.default.removeItem(at: root)
        try FileManager.default.moveItem(at: backup, to: root)
        let changed = try await coordinator.activateRenewal(request, confirmation: confirmation, now: now)
        #expect(changed.claims.generation == before.claims.generation + 1)
        #expect(changed.claims.records.first?.credential == response.replacement)
        #expect(changed.claims.records.first?.sessionID == before.claims.records.first?.sessionID)
        let publishedTrust = try await coordinator.renewalPublishedTrust(request, confirmation: confirmation, now: now)
        #expect(publishedTrust.membership == changed)
        let currentRevocations = publishedTrust.revocations
        let baselineTrust = CredentialRenewalPublishedTrust(membership: before, revocations: beforeRevocations)
        let readGate = LeaseTestGate()
        let blockedStorage = BlockingStepReadStorage(.init(credential: original, trust: baselineTrust), gate: readGate)
        let blockedCoordinator = CredentialRenewalInstallationCoordinator(storage: blockedStorage)
        let blockedAttempt = Task {
            try await blockedCoordinator.resume(response: response, request: request, previous: baselineTrust,
                target: publishedTrust, authorityPublicKey: authority.publicKeyRepresentation, now: { now })
        }
        await readGate.waitUntilEntered()
        blockedAttempt.cancel()
        await readGate.release()
        await #expect(throws: CancellationError.self) { try await blockedAttempt.value }
        #expect(await blockedStorage.underlying.read() == .init(credential: original, trust: baselineTrust))
        let commitGate = LeaseTestGate()
        let commitStorage = BlockingStepCommitStorage(.init(credential: original, trust: baselineTrust), gate: commitGate)
        let commitCoordinator = CredentialRenewalInstallationCoordinator(storage: commitStorage)
        let commitAttempt = Task {
            try await commitCoordinator.resume(response: response, request: request, previous: baselineTrust,
                target: publishedTrust, authorityPublicKey: authority.publicKeyRepresentation, now: { now })
        }
        await commitGate.waitUntilEntered()
        commitAttempt.cancel()
        await commitGate.release()
        await #expect(throws: CancellationError.self) { try await commitAttempt.value }
        #expect(await commitStorage.underlying.read() == .init(credential: original, trust: baselineTrust))
        let afterCommitGate = LeaseTestGate()
        let afterCommitStorage = BlockingStepAfterCommitStorage(.init(credential: original, trust: baselineTrust),
                                                                gate: afterCommitGate)
        let afterCommitCoordinator = CredentialRenewalInstallationCoordinator(storage: afterCommitStorage)
        let afterCommitAttempt = Task {
            try await afterCommitCoordinator.resume(response: response, request: request, previous: baselineTrust,
                target: publishedTrust, authorityPublicKey: authority.publicKeyRepresentation, now: { now })
        }
        await afterCommitGate.waitUntilEntered()
        afterCommitAttempt.cancel()
        await afterCommitGate.release()
        await #expect(throws: CancellationError.self) { try await afterCommitAttempt.value }
        #expect(await afterCommitStorage.underlying.read() == .init(credential: original,
            trust: .init(membership: publishedTrust.membership, revocations: baselineTrust.revocations)))
        let afterCommitRetry = CredentialRenewalInstallationCoordinator(storage: afterCommitStorage.underlying)
        #expect(try await !afterCommitRetry.resume(response: response, request: request, previous: baselineTrust,
            target: publishedTrust, authorityPublicKey: authority.publicKeyRepresentation, now: { now }))
        #expect(try await !afterCommitRetry.resume(response: response, request: request, previous: baselineTrust,
            target: publishedTrust, authorityPublicKey: authority.publicKeyRepresentation, now: { now }))
        #expect(try await afterCommitRetry.resume(response: response, request: request, previous: baselineTrust,
            target: publishedTrust, authorityPublicKey: authority.publicKeyRepresentation, now: { now }))
        let staleStorage = FixtureStepStorage(.init(credential: original, trust: baselineTrust))
        let clock = AdvancingFixtureClock(initial: now)
        let staleCoordinator = CredentialRenewalInstallationCoordinator(storage: staleStorage)
        await #expect(throws: LANHandshakeError.staleRevocationSnapshot) {
            try await staleCoordinator.resume(response: response, request: request, previous: baselineTrust,
                target: publishedTrust, authorityPublicKey: authority.publicKeyRepresentation, now: { clock.now() })
        }
        #expect(await staleStorage.read() == .init(credential: original, trust: baselineTrust))
        let changedState = CredentialRenewalStoredState(credential: response.replacement, trust: baselineTrust)
        let racingStorage = FixtureStepStorage(.init(credential: original, trust: baselineTrust), competingState: changedState)
        let racingCoordinator = CredentialRenewalInstallationCoordinator(storage: racingStorage)
        await #expect(throws: CredentialRenewalInstallationCoordinator.Failure.stateChanged) {
            try await racingCoordinator.resume(response: response, request: request, previous: baselineTrust,
                target: publishedTrust, authorityPublicKey: authority.publicKeyRepresentation, now: { now })
        }
        #expect(await racingStorage.read() == changedState)
        let stepStorage = FixtureStepStorage(.init(credential: original, trust: baselineTrust))
        for _ in 0..<3 {
            let coordinator = CredentialRenewalInstallationCoordinator(storage: stepStorage)
            await #expect(throws: RenewalFixtureError.injected) {
                try await coordinator.resume(response: response, request: request, previous: baselineTrust,
                    target: publishedTrust, authorityPublicKey: authority.publicKeyRepresentation, now: { now })
            }
        }
        let resumed = CredentialRenewalInstallationCoordinator(storage: stepStorage)
        #expect(try await resumed.resume(response: response, request: request, previous: baselineTrust,
            target: publishedTrust, authorityPublicKey: authority.publicKeyRepresentation, now: { now }))
        #expect(await stepStorage.read() == .init(credential: response.replacement, trust: publishedTrust))
        var recoveredCredential = original
        var recoveredTrust = baselineTrust
        let expectedSequence: [CredentialRenewalInstallationState.Step] = [
            .installMembership, .installRevocations, .installCredential, .complete
        ]
        for expected in expectedSequence {
            let step = try CredentialRenewalInstallationState.nextStep(response: response, request: request,
                currentCredential: recoveredCredential, current: recoveredTrust,
                previous: baselineTrust, target: publishedTrust,
                authorityPublicKey: authority.publicKeyRepresentation, now: now)
            #expect(step == expected)
            switch step {
            case .installMembership:
                recoveredTrust = .init(membership: publishedTrust.membership, revocations: recoveredTrust.revocations)
            case .installRevocations:
                recoveredTrust = .init(membership: recoveredTrust.membership, revocations: publishedTrust.revocations)
            case .installCredential:
                recoveredCredential = response.replacement
            case .complete:
                break
            }
        }
        #expect(recoveredCredential == response.replacement)
        #expect(recoveredTrust == publishedTrust)
        for useReplacement in [false, true] {
            for useMembership in [false, true] {
                for useRevocations in [false, true] {
                    let current = CredentialRenewalPublishedTrust(
                        membership: useMembership ? changed : before,
                        revocations: useRevocations ? currentRevocations : beforeRevocations)
                    let status = try CredentialRenewalInstallationState.classify(
                        currentCredential: useReplacement ? response.replacement : original,
                        current: current, previousCredential: original, previous: baselineTrust,
                        replacement: response.replacement, target: publishedTrust)
                    #expect(status == (useReplacement && current == publishedTrust ? .complete : .resume))
                    #expect(try CredentialRenewalInstallationState.verifyAndClassify(response: response, request: request,
                        currentCredential: useReplacement ? response.replacement : original, current: current,
                        previous: baselineTrust, target: publishedTrust,
                        authorityPublicKey: authority.publicKeyRepresentation, now: now) == status)
                    let expectedStep: CredentialRenewalInstallationState.Step =
                        status == .complete ? .complete :
                        current.membership != publishedTrust.membership ? .installMembership :
                        current.revocations != publishedTrust.revocations ? .installRevocations : .installCredential
                    #expect(try CredentialRenewalInstallationState.nextStep(response: response, request: request,
                        currentCredential: useReplacement ? response.replacement : original, current: current,
                        previous: baselineTrust, target: publishedTrust,
                        authorityPublicKey: authority.publicKeyRepresentation, now: now) == expectedStep)
                }
            }
        }
        let unrelated = try authority.issue(nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: network, environment: "test", validity: 400, serviceScopes: ["lan"], now: now)
        #expect(throws: CredentialRenewalInstallationState.Failure.unexpectedStoredValue) {
            try CredentialRenewalInstallationState.classify(currentCredential: unrelated, current: publishedTrust,
                previousCredential: original, previous: baselineTrust, replacement: response.replacement, target: publishedTrust)
        }
        #expect(try CredentialRenewalInstallationVerifier.verify(response: response, request: request,
            membership: changed, revocations: currentRevocations, previousMembership: before,
            previousRevocations: beforeRevocations, trustedAuthorityPublicKey: authority.publicKeyRepresentation,
            now: now) == response.replacement)
        #expect(throws: CredentialRenewalInstallationVerifier.Error.membershipRollback) {
            try CredentialRenewalInstallationVerifier.verify(response: response, request: request,
                membership: before, revocations: currentRevocations, previousMembership: changed,
                previousRevocations: currentRevocations, trustedAuthorityPublicKey: authority.publicKeyRepresentation, now: now)
        }
        #expect(throws: CredentialRenewalInstallationVerifier.Error.membershipRollback) {
            try CredentialRenewalInstallationState.verifyAndClassify(response: response, request: request,
                currentCredential: original, current: baselineTrust,
                previous: .init(membership: changed, revocations: currentRevocations),
                target: .init(membership: before, revocations: currentRevocations),
                authorityPublicKey: authority.publicKeyRepresentation, now: now)
        }
        #expect(throws: CredentialRenewalInstallationVerifier.Error.revocationRollback) {
            try CredentialRenewalInstallationVerifier.verify(response: response, request: request,
                membership: changed, revocations: beforeRevocations, previousMembership: before,
                previousRevocations: currentRevocations, trustedAuthorityPublicKey: authority.publicKeyRepresentation, now: now)
        }
        #expect(throws: CredentialRenewalInstallationVerifier.Error.revocationRollback) {
            try CredentialRenewalInstallationState.verifyAndClassify(response: response, request: request,
                currentCredential: original, current: baselineTrust,
                previous: .init(membership: before, revocations: currentRevocations),
                target: .init(membership: changed, revocations: beforeRevocations),
                authorityPublicKey: authority.publicKeyRepresentation, now: now)
        }
        let oldRevoked = try authority.issueRevocationSnapshot(revocations: [
            .init(credentialID: original.claims.credentialID,
                  revokedAtMilliseconds: Int64(now.timeIntervalSince1970 * 1_000), reason: "fixture")
        ], now: now.addingTimeInterval(1))
        #expect(throws: CredentialVerificationError.revoked) {
            try CredentialRenewalInstallationState.verifyAndClassify(response: response, request: request,
                currentCredential: original, current: baselineTrust, previous: baselineTrust,
                target: .init(membership: changed, revocations: oldRevoked),
                authorityPublicKey: authority.publicKeyRepresentation, now: now.addingTimeInterval(1))
        }
        #expect(throws: CredentialVerificationError.revoked) {
            try CredentialRenewalInstallationState.nextStep(response: response, request: request,
                currentCredential: original, current: baselineTrust, previous: baselineTrust,
                target: .init(membership: changed, revocations: oldRevoked),
                authorityPublicKey: authority.publicKeyRepresentation, now: now.addingTimeInterval(1))
        }
        #expect(throws: CredentialVerificationError.revoked) {
            try CredentialRenewalInstallationVerifier.verify(response: response, request: request,
                membership: changed, revocations: oldRevoked, previousMembership: before,
                previousRevocations: beforeRevocations, trustedAuthorityPublicKey: authority.publicKeyRepresentation,
                now: now.addingTimeInterval(1))
        }
        #expect(throws: LANHandshakeError.staleRevocationSnapshot) {
            try CredentialRenewalInstallationVerifier.verify(response: response, request: request,
                membership: changed, revocations: currentRevocations, previousMembership: before,
                previousRevocations: beforeRevocations, trustedAuthorityPublicKey: authority.publicKeyRepresentation,
                now: now.addingTimeInterval(86_500))
        }
        #expect(throws: LANHandshakeError.staleRevocationSnapshot) {
            try CredentialRenewalInstallationState.verifyAndClassify(response: response, request: request,
                currentCredential: original, current: baselineTrust, previous: baselineTrust, target: publishedTrust,
                authorityPublicKey: authority.publicKeyRepresentation, now: now.addingTimeInterval(86_500))
        }
        #expect(try await coordinator.activateRenewal(request, confirmation: confirmation, now: now) == changed)
        let reopened = try await AuthorityTrustStateCoordinator.open(
            authority: authority, networkID: network, environment: "test", ledgerURL: path, now: now)
        #expect(try await reopened.activateRenewal(request, confirmation: confirmation, now: now) == changed)
        let afterOriginalExpiry = now.addingTimeInterval(121)
        #expect(try await reopened.stageRenewal(request, validity: 300, now: afterOriginalExpiry) == response)
        #expect(try await reopened.activateRenewal(request, confirmation: confirmation, now: afterOriginalExpiry) == changed)
        try await reopened.removeAndRevoke(nodeID: identity.nodeID, reason: "fixture", now: afterOriginalExpiry)
        await #expect(throws: CredentialVerificationError.revoked) {
            try await reopened.stageRenewal(request, validity: 300, now: afterOriginalExpiry)
        }
        await #expect(throws: CredentialVerificationError.revoked) {
            try await reopened.renewalPublishedTrust(request, confirmation: confirmation, now: afterOriginalExpiry)
        }
        await #expect(throws: CredentialVerificationError.revoked) {
            try await reopened.activateRenewal(request, confirmation: confirmation, now: now)
        }
    }

    @Test("Renewal confirmation binds a specific response to the device key")
    func renewalConfirmationProof() throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let authority = CredentialAuthority()
        let identity = NodeIdentity()
        let network = NetworkID()
        let original = try authority.issue(nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: network, environment: "test", validity: 120, serviceScopes: ["lan"], now: now)
        let request = try CredentialRenewalRequest.signed(credential: original, identity: identity, requestID: UUID())
        let replacement = try authority.issue(nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: network, environment: "test", validity: 300, serviceScopes: ["lan"], now: now)
        let response = try CredentialRenewalResponse.signed(request: request, replacement: replacement, authority: authority)
        let confirmation = try CredentialRenewalConfirmation.signed(response: response, identity: identity)
        let data = try JSONEncoder().encode(confirmation)
        let restored = try JSONDecoder().decode(CredentialRenewalConfirmation.self, from: data)
        #expect(restored == confirmation)
        try restored.verify(for: response)
        #expect(throws: CredentialRenewalConfirmation.Error.identityMismatch) {
            try CredentialRenewalConfirmation.signed(response: response, identity: NodeIdentity())
        }
        let otherRequest = try CredentialRenewalRequest.signed(credential: original, identity: identity, requestID: UUID())
        let otherResponse = try CredentialRenewalResponse.signed(request: otherRequest, replacement: replacement, authority: authority)
        #expect(throws: CredentialRenewalConfirmation.Error.responseMismatch) {
            try restored.verify(for: otherResponse)
        }
        var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json["signature"] = Data([0]).base64EncodedString()
        let forged = try JSONDecoder().decode(CredentialRenewalConfirmation.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(throws: CredentialRenewalConfirmation.Error.invalidSignature) { try forged.verify(for: response) }
    }

    @Test("Access renewal schedules before expiry and stops retrying at expiry")
    func accessRenewalScheduling() throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let authority = CredentialAuthority()
        let identity = NodeIdentity()
        let credential = try authority.issue(nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: NetworkID(), environment: "test", validity: 900, serviceScopes: ["lan"], now: now)
        let policy = try AccessCredentialRenewalPolicy(renewalFraction: 0.5, scheduleJitterFraction: 0.1,
            initialRetryDelay: 10, maximumRetryDelay: 40, expirySafetyMargin: 60)
        #expect(try policy.nextAttempt(for: credential, now: now, jitterUnit: 0) == now.addingTimeInterval(450))
        #expect(try policy.nextAttempt(for: credential, now: now, jitterUnit: 1) == now.addingTimeInterval(540))
        #expect(try policy.nextAttempt(for: credential, now: now.addingTimeInterval(800), jitterUnit: 0) == now.addingTimeInterval(800))
        #expect(try policy.nextAttempt(for: credential, now: now.addingTimeInterval(900), jitterUnit: 0) == nil)
        let expiry = now.addingTimeInterval(900)
        #expect(try policy.retry(after: 1, now: now, expiresAt: expiry) == now.addingTimeInterval(10))
        #expect(try policy.retry(after: 10, now: now, expiresAt: expiry) == now.addingTimeInterval(40))
        #expect(try policy.retry(after: 1, now: expiry.addingTimeInterval(-10), expiresAt: expiry) == nil)
        #expect(try policy.retry(after: 1, now: expiry, expiresAt: expiry) == nil)
        #expect(throws: AccessCredentialRenewalPolicy.Error.invalidPolicy) {
            try AccessCredentialRenewalPolicy(initialRetryDelay: .infinity)
        }
        #expect(throws: AccessCredentialRenewalPolicy.Error.invalidTime) {
            try policy.nextAttempt(for: credential, now: now, jitterUnit: .nan)
        }
    }

    @Test("Staged authority renewal survives restart and revocation blocks replay")
    func stagedRenewalReplay() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let authority = CredentialAuthority()
        let network = NetworkID()
        let identity = NodeIdentity()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("trust.json")
        let coordinator = try await AuthorityTrustStateCoordinator.open(
            authority: authority, networkID: network, environment: "test", ledgerURL: path, now: now)
        let credential = try authority.issue(nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: network, environment: "test", validity: 120, serviceScopes: ["lan"], now: now)
        try await coordinator.approve(credential: credential, certificatePublicKey: identity.publicKeyRepresentation, now: now)
        let before = await coordinator.membershipSnapshot()
        let request = try CredentialRenewalRequest.signed(credential: credential, identity: identity, requestID: UUID())
        let backup = root.appendingPathExtension("fixture-backup")
        defer { try? FileManager.default.removeItem(at: backup) }
        try FileManager.default.moveItem(at: root, to: backup)
        try Data([1]).write(to: root)
        await #expect(throws: (any Error).self) {
            try await coordinator.stageRenewal(request, validity: 300, now: now)
        }
        try FileManager.default.removeItem(at: root)
        try FileManager.default.moveItem(at: backup, to: root)
        let response = try await coordinator.stageRenewal(request, validity: 300, now: now)
        #expect(try await coordinator.stageRenewal(request, validity: 300, now: now) == response)
        await #expect(throws: CredentialVerificationError.expired) {
            try await coordinator.stageRenewal(request, validity: 300, now: now.addingTimeInterval(120))
        }
        let confirmation = try CredentialRenewalConfirmation.signed(response: response, identity: identity)
        await #expect(throws: CredentialVerificationError.expired) {
            try await coordinator.activateRenewal(request, confirmation: confirmation, now: now.addingTimeInterval(120))
        }
        #expect(await coordinator.membershipSnapshot() == before)
        await #expect(throws: AuthorityTrustStateError.renewalConflict) {
            try await coordinator.stageRenewal(request, validity: 600, now: now)
        }
        #expect(await coordinator.membershipSnapshot() == before)
        try await coordinator.renameNetwork(to: "Renamed Fixture", now: now)
        try await coordinator.refreshRevocationSnapshot(now: now)
        #expect(try await coordinator.stageRenewal(request, validity: 300, now: now) == response)
        let competing = try CredentialRenewalRequest.signed(credential: credential, identity: identity, requestID: UUID())
        await #expect(throws: AuthorityTrustStateError.renewalConflict) {
            try await coordinator.stageRenewal(competing, validity: 300, now: now)
        }
        let reopened = try await AuthorityTrustStateCoordinator.open(
            authority: authority, networkID: network, environment: "test", ledgerURL: path, now: now)
        #expect(try await reopened.stageRenewal(request, validity: 300, now: now) == response)
        try await reopened.removeAndRevoke(nodeID: identity.nodeID, reason: "fixture", now: now)
        await #expect(throws: CredentialVerificationError.revoked) {
            try await reopened.stageRenewal(request, validity: 300, now: now)
        }
        let afterRemoval = try await AuthorityTrustStateCoordinator.open(
            authority: authority, networkID: network, environment: "test", ledgerURL: path, now: now)
        await #expect(throws: CredentialVerificationError.revoked) {
            try await afterRemoval.stageRenewal(request, validity: 300, now: now)
        }
    }

    @Test("Pending renewal preserves the exact request across restart and rejects conflicts")
    func pendingRenewalPersistence() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("pending.json")
        let identity = NodeIdentity()
        let authority = CredentialAuthority()
        let network = NetworkID()
        let credential = try authority.issue(nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: network, environment: "test", validity: 120, serviceScopes: ["lan"])
        let request = try CredentialRenewalRequest.signed(credential: credential, identity: identity, requestID: UUID())
        let different = try CredentialRenewalRequest.signed(credential: credential, identity: identity, requestID: UUID())
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let blocker = root.appendingPathComponent("not-a-directory")
        try Data([1]).write(to: blocker)
        #expect(throws: (any Error).self) {
            try PendingCredentialRenewalStore.open(fileURL: blocker.appendingPathComponent("pending.json"),
                                                   networkID: network, nodeID: identity.nodeID)
        }
        #expect(throws: (any Error).self) {
            try PendingCredentialRenewalStore.open(fileURL: root.appendingPathComponent("missing/pending.json"),
                                                   networkID: network, nodeID: identity.nodeID)
        }
        let dangling = root.appendingPathComponent("dangling.json")
        try FileManager.default.createSymbolicLink(at: dangling, withDestinationURL: root.appendingPathComponent("absent.json"))
        #expect(throws: (any Error).self) {
            try PendingCredentialRenewalStore.open(fileURL: dangling, networkID: network, nodeID: identity.nodeID)
        }
        let parentAlias = root.appendingPathComponent("parent-alias")
        try FileManager.default.createSymbolicLink(at: parentAlias, withDestinationURL: root)
        #expect(throws: (any Error).self) {
            try PendingCredentialRenewalStore.open(fileURL: parentAlias.appendingPathComponent("pending.json"),
                                                   networkID: network, nodeID: identity.nodeID)
        }
        #expect(throws: PendingCredentialRenewalStore.Error.invalidFileType) {
            try PendingCredentialRenewalStore.open(fileURL: root, networkID: network, nodeID: identity.nodeID)
        }
        let store = try PendingCredentialRenewalStore.open(fileURL: path, networkID: network, nodeID: identity.nodeID)
        try await store.stage(request)
        try await store.stage(request)
        await #expect(throws: PendingCredentialRenewalStore.Error.conflictingRequest) { try await store.stage(different) }
        await #expect(throws: PendingCredentialRenewalStore.Error.conflictingRequest) { try await store.finish(different) }
        let reopened = try PendingCredentialRenewalStore.open(fileURL: path, networkID: network, nodeID: identity.nodeID)
        #expect(await reopened.pending() == request)
        let checkpointFixture = root.appendingPathComponent("checkpoint-fixture.json")
        let pendingBytes = try Data(contentsOf: path)
        try pendingBytes.write(to: checkpointFixture)
        let digest = Data(SHA256.hash(data: pendingBytes))
        let protected = AuthorityRenewalCheckpoint.stable(digest: digest)
        let checked = try PendingCredentialRenewalStore.open(fileURL: checkpointFixture, networkID: network,
                                                              nodeID: identity.nodeID, checkpoint: protected)
        #expect(await checked.pending() == request)
        let nextDigest = Data(SHA256.hash(data: Data("future".utf8)))
        #expect(throws: PendingCredentialRenewalStore.Error.checkpointRecoveryRequired) {
            try PendingCredentialRenewalStore.open(fileURL: checkpointFixture, networkID: network,
                nodeID: identity.nodeID, checkpoint: .pending(previous: digest, next: nextDigest))
        }
        try FileManager.default.removeItem(at: checkpointFixture)
        #expect(throws: AuthorityRenewalCheckpoint.Failure.mismatch) {
            try PendingCredentialRenewalStore.open(fileURL: checkpointFixture, networkID: network,
                                                   nodeID: identity.nodeID, checkpoint: protected)
        }
        let checkedEmpty = try PendingCredentialRenewalStore.open(fileURL: checkpointFixture, networkID: network,
            nodeID: identity.nodeID, checkpoint: .stable(digest: nil))
        await #expect(throws: PendingCredentialRenewalStore.Error.checkpointReadOnly) {
            try await checkedEmpty.stage(request)
        }
        #expect(await checkedEmpty.pending() == nil)
        #expect(!FileManager.default.fileExists(atPath: checkpointFixture.path))
        #expect(throws: PendingCredentialRenewalStore.Error.wrongProfile) {
            try PendingCredentialRenewalStore.open(fileURL: path, networkID: NetworkID(), nodeID: identity.nodeID)
        }
        await #expect(throws: PendingCredentialRenewalStore.Error.missingResponse) { try await reopened.finish(request) }
        let replacement = try authority.issue(nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: network, environment: "test", validity: 300, serviceScopes: ["lan"])
        let response = try CredentialRenewalResponse.signed(request: request, replacement: replacement, authority: authority)
        try await reopened.stageResponse(response, trustedAuthorityPublicKey: authority.publicKeyRepresentation,
                                         revokedCredentialIDs: [], now: Date())
        let responseBytes = try Data(contentsOf: path)
        let responseCheckpoint = AuthorityRenewalCheckpoint.stable(digest: Data(SHA256.hash(data: responseBytes)))
        // A valid earlier snapshot is still a rollback when a protected checkpoint
        // expects the response-bearing snapshot. Failed open must preserve it.
        try pendingBytes.write(to: checkpointFixture, options: .atomic)
        #expect(throws: AuthorityRenewalCheckpoint.Failure.mismatch) {
            try PendingCredentialRenewalStore.open(fileURL: checkpointFixture, networkID: network,
                nodeID: identity.nodeID, checkpoint: responseCheckpoint)
        }
        #expect(try Data(contentsOf: checkpointFixture) == pendingBytes)
        try responseBytes.write(to: checkpointFixture, options: .atomic)
        let checkedResponse = try PendingCredentialRenewalStore.open(fileURL: checkpointFixture, networkID: network,
            nodeID: identity.nodeID, checkpoint: responseCheckpoint)
        #expect(try await checkedResponse.verifiedReplacement(trustedAuthorityPublicKey: authority.publicKeyRepresentation,
            revokedCredentialIDs: [], now: Date()) == replacement)
        let staged = try PendingCredentialRenewalStore.open(fileURL: path, networkID: network, nodeID: identity.nodeID)
        #expect(try await staged.verifiedReplacement(trustedAuthorityPublicKey: authority.publicKeyRepresentation,
                                                     revokedCredentialIDs: [], now: Date()) == replacement)
        await #expect(throws: CredentialVerificationError.revoked) {
            try await staged.verifiedReplacement(trustedAuthorityPublicKey: authority.publicKeyRepresentation,
                                                 revokedCredentialIDs: [replacement.claims.credentialID], now: Date())
        }
        await #expect(throws: PendingCredentialRenewalStore.Error.missingConfirmation) { try await staged.finish(request) }
        let confirmation = try CredentialRenewalConfirmation.signed(response: response, identity: identity)
        try await staged.stageConfirmation(confirmation)
        let confirmationRestored = try PendingCredentialRenewalStore.open(fileURL: path, networkID: network, nodeID: identity.nodeID)
        #expect(try await confirmationRestored.verifiedConfirmation(
            trustedAuthorityPublicKey: authority.publicKeyRepresentation, revokedCredentialIDs: [], now: Date()) == confirmation)
        await #expect(throws: CredentialVerificationError.revoked) {
            try await confirmationRestored.verifiedConfirmation(trustedAuthorityPublicKey: authority.publicKeyRepresentation,
                revokedCredentialIDs: [replacement.claims.credentialID], now: Date())
        }
        try await confirmationRestored.finish(request)
        let completed = try PendingCredentialRenewalStore.open(fileURL: path, networkID: network, nodeID: identity.nodeID)
        #expect(await completed.pending() == nil)
        try Data("invalid".utf8).write(to: path, options: .atomic)
        #expect(throws: PendingCredentialRenewalStore.Error.invalidSnapshot) {
            try PendingCredentialRenewalStore.open(fileURL: path, networkID: network, nodeID: identity.nodeID)
        }
    }

    @Test("Renewal response preserves identity, permissions and request binding")
    func renewalResponseVerification() throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let authority = CredentialAuthority()
        let identity = NodeIdentity()
        let network = NetworkID()
        func issue(_ scopes: [String], networkID: NetworkID, validity: TimeInterval) throws -> NodeCredential {
            try authority.issue(nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
                networkID: networkID, environment: "test", validity: validity, serviceScopes: scopes, now: now)
        }
        let original = try issue(["lan"], networkID: network, validity: 120)
        let request = try CredentialRenewalRequest.signed(credential: original, identity: identity, requestID: UUID())
        let replacement = try issue(["lan"], networkID: network, validity: 240)
        let response = try CredentialRenewalResponse.signed(request: request, replacement: replacement, authority: authority)
        #expect(try response.verify(for: request, trustedAuthorityPublicKey: authority.publicKeyRepresentation,
                                    revokedCredentialIDs: [], now: now) == replacement)
        let otherRequest = try CredentialRenewalRequest.signed(credential: original, identity: identity, requestID: UUID())
        #expect(throws: CredentialRenewalResponse.Error.requestMismatch) {
            try response.verify(for: otherRequest, trustedAuthorityPublicKey: authority.publicKeyRepresentation,
                                revokedCredentialIDs: [], now: now)
        }
        #expect(throws: CredentialRenewalResponse.Error.invalidSignature) {
            try response.verify(for: request, trustedAuthorityPublicKey: CredentialAuthority().publicKeyRepresentation,
                                revokedCredentialIDs: [], now: now)
        }
        #expect(throws: CredentialVerificationError.revoked) {
            try response.verify(for: request, trustedAuthorityPublicKey: authority.publicKeyRepresentation,
                                revokedCredentialIDs: [replacement.claims.credentialID], now: now)
        }
        for bad in [try issue(["lan", "admin"], networkID: network, validity: 240),
                    try issue(["lan"], networkID: NetworkID(), validity: 240),
                    try issue(["lan"], networkID: network, validity: 60)] {
            let signed = try CredentialRenewalResponse.signed(request: request, replacement: bad, authority: authority)
            #expect(throws: CredentialRenewalResponse.Error.replacementMismatch) {
                try signed.verify(for: request, trustedAuthorityPublicKey: authority.publicKeyRepresentation,
                                  revokedCredentialIDs: [], now: now)
            }
        }
    }

    @Test("Renewal preflight checks the latest durable authority ledger")
    func renewalPreflightFollowsRemoval() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let authority = CredentialAuthority()
        let networkID = NetworkID()
        let identity = NodeIdentity()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledgerURL = root.appendingPathComponent("trust.json")
        let coordinator = try await AuthorityTrustStateCoordinator.open(
            authority: authority, networkID: networkID, environment: "test", ledgerURL: ledgerURL, now: now
        )
        let credential = try authority.issue(
            nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: networkID, environment: "test", validity: 120, serviceScopes: ["lan"], now: now
        )
        try await coordinator.approve(credential: credential, certificatePublicKey: identity.publicKeyRepresentation, now: now)
        let request = try CredentialRenewalRequest.signed(credential: credential, identity: identity, requestID: UUID())
        try await coordinator.verifyRenewalPreflight(request, now: now)
        try await coordinator.removeAndRevoke(nodeID: identity.nodeID, reason: "fixture", now: now)
        await #expect(throws: CredentialVerificationError.revoked) {
            try await coordinator.verifyRenewalPreflight(request, now: now)
        }
        let reopened = try await AuthorityTrustStateCoordinator.open(
            authority: authority, networkID: networkID, environment: "test", ledgerURL: ledgerURL, now: now
        )
        await #expect(throws: CredentialVerificationError.revoked) {
            try await reopened.verifyRenewalPreflight(request, now: now)
        }
    }

    @Test("Renewal proof binds the request and credential to the node identity")
    func renewalRequestProof() throws {
        let identity = NodeIdentity()
        let authority = CredentialAuthority()
        let credential = try authority.issue(
            nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: NetworkID(), environment: "test", validity: 120, serviceScopes: ["lan"]
        )
        let request = try CredentialRenewalRequest.signed(credential: credential, identity: identity, requestID: UUID())
        let encoded = try JSONEncoder().encode(request)
        let decoded = try JSONDecoder().decode(CredentialRenewalRequest.self, from: encoded)
        #expect(decoded == request)
        try decoded.verifyProof()
        #expect(throws: CredentialRenewalRequest.Error.identityMismatch) {
            try CredentialRenewalRequest.signed(credential: credential, identity: NodeIdentity(), requestID: UUID())
        }
        var json = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var claims = try #require(json["claims"] as? [String: Any])
        claims["requestID"] = UUID().uuidString
        json["claims"] = claims
        let modified = try JSONDecoder().decode(CredentialRenewalRequest.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(throws: CredentialRenewalRequest.Error.invalidSignature) { try modified.verifyProof() }
        let otherCredential = try authority.issue(
            nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: NetworkID(), environment: "test", validity: 120, serviceScopes: ["lan"]
        )
        let otherRequest = try CredentialRenewalRequest.signed(credential: otherCredential, identity: identity, requestID: request.requestID)
        let otherJSON = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(otherRequest)) as? [String: Any])
        let otherClaims = try #require(otherJSON["claims"] as? [String: Any])
        var originalJSON = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var originalClaims = try #require(originalJSON["claims"] as? [String: Any])
        let otherCredentialJSON: Any = try #require(otherClaims["credential"])
        originalClaims["credential"] = otherCredentialJSON
        originalJSON["claims"] = originalClaims
        let substituted = try JSONDecoder().decode(CredentialRenewalRequest.self, from: JSONSerialization.data(withJSONObject: originalJSON))
        #expect(throws: CredentialRenewalRequest.Error.invalidSignature) { try substituted.verifyProof() }
    }

    @Test("Renewal candidate must be current, signed, unrevoked and strictly unexpired")
    func renewalCandidateAdmission() throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let authority = CredentialAuthority()
        let identity = NodeIdentity()
        let networkID = NetworkID()
        let credential = try authority.issue(
            nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: networkID, environment: "test", validity: 120,
            serviceScopes: ["lan"], now: now
        )
        let signer = try ProfileMembershipAuthority(privateKeyRepresentation: authority.privateKeyRepresentation)
        func membership(_ records: [ProfileMembershipRecord]) throws -> ProfileMembershipSnapshot {
            try signer.sign(.init(networkID: networkID, generation: 1,
                                  generatedAtMilliseconds: Int64(now.timeIntervalSince1970 * 1_000), records: records))
        }
        let record = ProfileMembershipRecord(credential: credential,
                                             certificatePublicKey: identity.publicKeyRepresentation, sessionID: SessionID())
        let snapshot = try membership([record])
        func verify(_ candidate: NodeCredential, _ snapshot: ProfileMembershipSnapshot,
                    revoked: Set<UUID> = [], at date: Date) throws {
            try RenewalCandidateVerifier.verify(candidate, membership: snapshot,
                trustedAuthorityPublicKey: authority.publicKeyRepresentation, networkID: networkID,
                environment: "test", revokedCredentialIDs: revoked, now: date)
        }
        try verify(credential, snapshot, at: now.addingTimeInterval(119))
        #expect(throws: CredentialVerificationError.expired) {
            try verify(credential, snapshot, at: now.addingTimeInterval(120))
        }
        #expect(throws: CredentialVerificationError.revoked) {
            try verify(credential, snapshot, revoked: [credential.claims.credentialID], at: now)
        }
        #expect(throws: RenewalCandidateVerifier.Error.notCurrentMember) {
            try verify(credential, membership([]), at: now)
        }
        let replacement = try authority.issue(
            nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: networkID, environment: "test", validity: 300, serviceScopes: ["lan"], now: now
        )
        let replaced = try membership([.init(credential: replacement,
                                             certificatePublicKey: identity.publicKeyRepresentation, sessionID: record.sessionID)])
        #expect(throws: RenewalCandidateVerifier.Error.notCurrentMember) {
            try verify(credential, replaced, at: now)
        }
        let other = NodeIdentity()
        let expired = try authority.issue(
            nodeID: other.nodeID, nodePublicKey: other.publicKeyRepresentation,
            networkID: networkID, environment: "test", validity: 30,
            serviceScopes: ["lan"], now: now.addingTimeInterval(-60)
        )
        let withExpiredMember = try membership([record, .init(credential: expired,
            certificatePublicKey: other.publicKeyRepresentation, sessionID: SessionID())])
        try verify(credential, withExpiredMember, at: now)
        let forged = NodeCredential(claims: credential.claims, issuerSignature: Data([0]))
        #expect(throws: CredentialVerificationError.invalidSignature) {
            try verify(forged, snapshot, at: now)
        }
        let forgedMembership = ProfileMembershipSnapshot(claims: snapshot.claims, authoritySignature: Data([0]))
        #expect(throws: ProfileMembershipVerificationError.invalidSignature) {
            try verify(credential, forgedMembership, at: now)
        }
    }

    @Test("An expired member is retained when an authority ledger reopens")
    func expiredMemberDoesNotPreventAuthorityReopening() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let authority = CredentialAuthority()
        let networkID = NetworkID()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledgerURL = root.appendingPathComponent("trust.json")
        let coordinator = try await AuthorityTrustStateCoordinator.open(
            authority: authority, networkID: networkID, environment: "test", ledgerURL: ledgerURL, now: now
        )
        let member = NodeIdentity()
        let credential = try authority.issue(
            nodeID: member.nodeID, nodePublicKey: member.publicKeyRepresentation,
            networkID: networkID, environment: "test", validity: 120,
            serviceScopes: ["lan"], now: now
        )
        try await coordinator.approve(credential: credential, certificatePublicKey: member.publicKeyRepresentation, now: now)
        let later = now.addingTimeInterval(300)
        let reopened = try await AuthorityTrustStateCoordinator.open(
            authority: authority, networkID: networkID, environment: "test", ledgerURL: ledgerURL, now: later
        )
        let snapshot = await reopened.membershipSnapshot()
        #expect(snapshot.claims.records.map(\.credential) == [credential])
        #expect(throws: CredentialVerificationError.expired) {
            try CredentialVerifier.verify(credential, trustedAuthorityPublicKey: authority.publicKeyRepresentation,
                                          networkID: networkID, environment: "test", now: later)
        }
        #expect(throws: CredentialVerificationError.expired) {
            try ProfileMembershipVerifier.verify(snapshot, networkID: networkID, environment: "test",
                                                  trustedAuthorityPublicKey: authority.publicKeyRepresentation,
                                                  revokedCredentialIDs: [], now: later)
        }
        let forged = NodeCredential(claims: credential.claims, issuerSignature: Data([0]))
        let forgedSnapshot = try ProfileMembershipAuthority(privateKeyRepresentation: authority.privateKeyRepresentation)
            .sign(.init(networkID: networkID, generation: 2,
                        generatedAtMilliseconds: Int64(later.timeIntervalSince1970 * 1_000),
                        records: [.init(credential: forged, certificatePublicKey: member.publicKeyRepresentation, sessionID: SessionID())]))
        #expect(throws: CredentialVerificationError.invalidSignature) {
            try ProfileMembershipVerifier.verify(forgedSnapshot, networkID: networkID, environment: "test",
                                                  trustedAuthorityPublicKey: authority.publicKeyRepresentation,
                                                  revokedCredentialIDs: [], now: later, allowExpiredRecords: true)
        }
        try await reopened.refreshRevocationSnapshot(now: later)
        #expect(await reopened.membershipSnapshot() == snapshot)
    }

    @Test("An idle authority renews stale signed revocations on conditional GET without changing membership")
    func idleAuthorityRenewsOnRequest() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let authority = CredentialAuthority()
        let networkID = NetworkID()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledgerURL = root.appendingPathComponent("trust.json")
        let coordinator = try await AuthorityTrustStateCoordinator.open(
            authority: authority, networkID: networkID, environment: "test",
            ledgerURL: ledgerURL, now: now
        )
        let identity = NodeIdentity()
        let credential = try authority.issue(
            nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: networkID, environment: "test", validity: 7 * 86_400,
            serviceScopes: ["lan"], now: now
        )
        try await coordinator.approve(
            credential: credential, certificatePublicKey: identity.publicKeyRepresentation, now: now
        )
        let remainingIdentity = NodeIdentity()
        let remainingCredential = try authority.issue(
            nodeID: remainingIdentity.nodeID, nodePublicKey: remainingIdentity.publicKeyRepresentation,
            networkID: networkID, environment: "test", validity: 7 * 86_400,
            serviceScopes: ["lan"], now: now
        )
        try await coordinator.approve(
            credential: remainingCredential,
            certificatePublicKey: remainingIdentity.publicKeyRepresentation, now: now
        )
        try await coordinator.removeAndRevoke(nodeID: identity.nodeID, reason: "fixture", now: now)
        let membership = await coordinator.membershipSnapshot()
        let old = await coordinator.revocationSnapshot()
        let later = now.addingTimeInterval(90_000)
        #expect(throws: LANHandshakeError.staleRevocationSnapshot) {
            try LANHandshakeAuthenticator.validatedRevokedCredentialIDs(
                in: old, trustedAuthorityPublicKey: authority.publicKeyRepresentation, now: later
            )
        }
        let endpoint = await coordinator.revocationEndpoint
        let request = CertificateEnrollmentHTTPRequest(
            method: "GET", path: RevocationSnapshotHTTPEndpoint.path,
            headers: ["if-none-match": RevocationSnapshotHTTPEndpoint.etag(for: old)]
        )
        let response = await endpoint.handle(request, now: later)
        #expect(response.statusCode == 200)
        let fresh = try RevocationSnapshotWireCodec.decode(response.body)
        #expect(fresh.claims.generatedAtMilliseconds > old.claims.generatedAtMilliseconds)
        #expect(fresh.claims.revocations == old.claims.revocations)
        let revoked = try LANHandshakeAuthenticator.validatedRevokedCredentialIDs(
            in: fresh, trustedAuthorityPublicKey: authority.publicKeyRepresentation, now: later
        )
        #expect(revoked.contains(credential.claims.credentialID))
        #expect(await coordinator.membershipSnapshot() == membership)
        let reopened = try await AuthorityTrustStateCoordinator.open(
            authority: authority, networkID: networkID, environment: "test",
            ledgerURL: ledgerURL, now: later
        )
        #expect(await reopened.revocationSnapshot() == fresh)
        #expect(await reopened.membershipSnapshot() == membership)
        let unchanged = await endpoint.handle(.init(
            method: "GET", path: RevocationSnapshotHTTPEndpoint.path,
            headers: ["if-none-match": RevocationSnapshotHTTPEndpoint.etag(for: fresh)]
        ), now: later.addingTimeInterval(60))
        #expect(unchanged.statusCode == 304)
    }

    @Test("Concurrent refresh requests renew once and invalid requests do not renew")
    func concurrentRevocationRenewal() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = try await AuthorityTrustStateCoordinator.open(
            authority: CredentialAuthority(), networkID: NetworkID(), environment: "test",
            ledgerURL: root.appendingPathComponent("trust.json"), now: now
        )
        let old = await coordinator.revocationSnapshot()
        let endpoint = await coordinator.revocationEndpoint
        let later = now.addingTimeInterval(90_000)
        #expect(await endpoint.handle(.init(method: "POST", path: RevocationSnapshotHTTPEndpoint.path),
                                      now: later).statusCode == 405)
        #expect(await coordinator.revocationSnapshot() == old)
        let snapshots = try await withThrowingTaskGroup(of: CredentialRevocationSnapshot.self) { group in
            for _ in 0..<12 {
                group.addTask {
                    let response = await endpoint.handle(.init(
                        method: "GET", path: RevocationSnapshotHTTPEndpoint.path
                    ), now: later)
                    #expect(response.statusCode == 200)
                    return try RevocationSnapshotWireCodec.decode(response.body)
                }
            }
            var results: [CredentialRevocationSnapshot] = []
            for try await snapshot in group { results.append(snapshot) }
            return results
        }
        let current = await coordinator.revocationSnapshot()
        #expect(current.claims.generatedAtMilliseconds == Int64(later.timeIntervalSince1970 * 1_000))
        #expect(snapshots.allSatisfy { $0 == current })
    }

    @Test("Failed durable renewal returns unavailable rather than stale success")
    func renewalPersistenceFailure() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = try await AuthorityTrustStateCoordinator.open(
            authority: CredentialAuthority(), networkID: NetworkID(), environment: "test",
            ledgerURL: root.appendingPathComponent("trust.json"), now: now
        )
        let old = await coordinator.revocationSnapshot()
        // Replace only this disposable fixture directory with a file to deny writes.
        try FileManager.default.removeItem(at: root)
        try Data([1]).write(to: root)
        let response = await coordinator.revocationEndpoint.handle(.init(
            method: "GET", path: RevocationSnapshotHTTPEndpoint.path,
            headers: ["if-none-match": RevocationSnapshotHTTPEndpoint.etag(for: old)]
        ), now: now.addingTimeInterval(90_000))
        #expect(response.statusCode == 503)
        #expect(response.body.isEmpty)
        #expect(await coordinator.revocationSnapshot() == old)
    }

    @Test("Approval and removal atomically advance membership and accumulated revocations")
    func approveThenRemove() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let authority = CredentialAuthority()
        let networkID = NetworkID()
        let identity = NodeIdentity()
        let credential = try authority.issue(
            nodeID: identity.nodeID,
            nodePublicKey: identity.publicKeyRepresentation,
            networkID: networkID,
            environment: "test",
            validity: 3_600,
            serviceScopes: ["lan"],
            now: now
        )
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("beakr-trust-ledger-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledgerURL = root.appendingPathComponent("trust.json")
        let coordinator = try await AuthorityTrustStateCoordinator.open(
            authority: authority,
            networkID: networkID,
            environment: "test",
            ledgerURL: ledgerURL,
            now: now
        )

        try await coordinator.approve(
            credential: credential,
            certificatePublicKey: identity.publicKeyRepresentation,
            now: now
        )
        #expect(await coordinator.membershipSnapshot().claims.generation == 1)
        #expect(await coordinator.membershipSnapshot().claims.records.count == 1)

        try await coordinator.removeAndRevoke(
            nodeID: identity.nodeID,
            reason: "operator removal",
            now: now
        )
        #expect(await coordinator.membershipSnapshot().claims.generation == 2)
        #expect(await coordinator.membershipSnapshot().claims.records.isEmpty)
        #expect(await coordinator.revocationSnapshot().claims.revocations.map(\.credentialID) == [
            credential.claims.credentialID
        ])

        let reopened = try await AuthorityTrustStateCoordinator.open(
            authority: authority,
            networkID: networkID,
            environment: "test",
            ledgerURL: ledgerURL,
            now: now
        )
        #expect(await reopened.membershipSnapshot() == coordinator.membershipSnapshot())
        #expect(await reopened.revocationSnapshot() == coordinator.revocationSnapshot())
    }

    @Test("A failed removal leaves both generations unchanged")
    func failedMutationIsAtomic() async throws {
        let authority = CredentialAuthority()
        let networkID = NetworkID()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("beakr-trust-ledger-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = try await AuthorityTrustStateCoordinator.open(
            authority: authority,
            networkID: networkID,
            environment: "test",
            ledgerURL: root.appendingPathComponent("trust.json")
        )
        let beforeMembership = await coordinator.membershipSnapshot()
        let beforeRevocations = await coordinator.revocationSnapshot()

        await #expect(throws: AuthorityTrustStateError.nodeNotFound) {
            try await coordinator.removeAndRevoke(nodeID: NodeID(), reason: "missing")
        }
        #expect(await coordinator.membershipSnapshot() == beforeMembership)
        #expect(await coordinator.revocationSnapshot() == beforeRevocations)
    }

    @Test("Renaming advances signed metadata without changing network identity or membership")
    func renamePreservesIdentityAndMembership() async throws {
        let authority = CredentialAuthority()
        let networkID = NetworkID()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("beakr-trust-rename-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = try await AuthorityTrustStateCoordinator.open(
            authority: authority,
            networkID: networkID,
            environment: "test",
            networkDisplayName: "Green",
            ledgerURL: root.appendingPathComponent("trust.json")
        )
        let before = await coordinator.membershipSnapshot()

        try await coordinator.renameNetwork(to: "Home")

        let after = await coordinator.membershipSnapshot()
        #expect(after.claims.networkID == networkID)
        #expect(after.claims.networkDisplayName == "Home")
        #expect(after.claims.records == before.claims.records)
        #expect(after.claims.generation == before.claims.generation + 1)
    }
}
