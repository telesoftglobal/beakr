import Foundation
import Testing
import BeakrNetAuthority
import BeakrNetCore
import BeakrNetControl
import BeakrNetData
import BeakrNetHost
import BeakrNetSecurity
@testable import Beakr

private final class RecoverySilentDiscovery: BonjourBrowsing, BonjourListening, BonjourConnectionFactory, @unchecked Sendable {
    func start(eventHandler: @escaping @Sendable (BonjourBrowserEvent) -> Void) {}
    func start(eventHandler: @escaping @Sendable (BonjourListenerEvent) -> Void) {}
    func cancel() {}
    func makeConnection(to endpointID: BonjourEndpointID) throws -> any BonjourConnection {
        throw BonjourConnectionIOError.connectionClosed
    }
}

private struct RecoverySnapshotRequester: RevocationSnapshotRequesting {
    func fetchSnapshot(after generatedAtMilliseconds: Int64?) async throws -> CredentialRevocationSnapshot? { nil }
}

private struct RecoveryMembershipRequester: ProfileMembershipSnapshotRequesting {
    func fetchSnapshot(after generation: UInt64?) async throws -> ProfileMembershipSnapshot? { nil }
}

private actor RecoveryPreparationGate {
    let entered = AsyncStream<Void>.makeStream()
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async {
        entered.continuation.yield(())
        await withCheckedContinuation { continuation = $0 }
    }
    func release() {
        continuation?.resume()
        continuation = nil
    }
}

@MainActor
struct SelectedProfileOrdinaryRecoveryTests {
    @Test("Ordinary LAN can restart after interrupted channel preparation", .timeLimit(.minutes(1)))
    func ordinaryRestartAfterInterruptedPreparation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BeakrOrdinaryRecovery-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date(), identity = NodeIdentity(), authority = CredentialAuthority(), network = NetworkID(), peer = NodeID()
        let profile = try NetworkProfile(networkID: network, localNodeID: identity.nodeID, displayName: "Recovery fixture")
        let credential = try authority.issue(nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: network, environment: "runtime-test", validity: 3_600, serviceScopes: ["lan"], now: now)
        let configuration = DevelopmentAuthorityConfiguration(
            controlPlaneURL: try #require(URL(string: "https://authority.example")), networkID: network,
            authorityPublicKey: authority.publicKeyRepresentation, credential: credential
        )
        let profiles = ApplicationProfileRuntimeManager(applicationRoot: root)
        try await profiles.addAndActivate(profile)
        let runtime = try await profiles.start(profile: profile)
        let snapshot = try authority.issueRevocationSnapshot(revocations: [], now: now)
        let signer = try ProfileMembershipAuthority(privateKeyRepresentation: authority.privateKeyRepresentation)
        let membership = try signer.sign(.init(networkID: network, generation: 1,
            generatedAtMilliseconds: Int64(now.timeIntervalSince1970 * 1_000), records: [
                .init(credential: credential, certificatePublicKey: identity.publicKeyRepresentation, sessionID: SessionID())
            ]))
        try FileManager.default.createDirectory(at: runtime.paths.revocationSnapshotURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try CredentialFiles.saveRevocationSnapshot(snapshot, to: runtime.paths.revocationSnapshotURL)
        try ProfileMembershipWireCodec.encode(membership).write(to: runtime.paths.membershipSnapshotURL, options: .atomic)
        let distributor = RevocationSnapshotDistributor(trustedAuthorityPublicKey: authority.publicKeyRepresentation)
        let directory = try await ProfileMembershipDirectory.open(fileURL: runtime.paths.membershipSnapshotURL,
            networkID: network, environment: "runtime-test", trustedAuthorityPublicKey: authority.publicKeyRepresentation,
            revokedCredentialIDs: [])
        let trust = ProfileTrustMaintenanceController(
            revocationRefresh: RevocationRefreshController(distributor: distributor, requester: RecoverySnapshotRequester(),
                store: FileRevocationSnapshotStore(fileURL: runtime.paths.revocationSnapshotURL), policy: try .init()),
            revocations: distributor, membershipDirectory: directory,
            membershipRefresh: ProfileMembershipRefreshController(directory: directory, requester: RecoveryMembershipRequester(),
                                                                    policy: try .init())
        )
        let capabilities = TransportCapabilities(maximumEnvelopeBytes: 512_000, preservesOrder: true,
            supportsImmediateDelivery: true, supportsQueuedDelivery: true, supportsBackgroundDelivery: false)
        let lanConfiguration = LANTransportConfiguration(
            identity: identity, credential: credential, trustedAuthorityPublicKey: authority.publicKeyRepresentation,
            networkID: network, environment: "runtime-test", revocationSnapshot: snapshot,
            localCertificateDER: Data("fixture-certificate".utf8),
            localCertificatePublicKey: identity.publicKeyRepresentation, capabilities: capabilities, now: { now }
        )
        let discovery = RecoverySilentDiscovery()
        let gate = RecoveryPreparationGate()
        let manager = ApplicationLANRuntimeManager(
            runtimeFactoryOverride: { registry, sessionID, acceptedPeer in
                let controller = ProfileLANConnectionController(registry: registry, configuration: lanConfiguration)
                return ProfileBonjourRuntimeService.make(localNodeID: identity.nodeID, networkID: network,
                    localAdvertisementNonce: Data(repeating: 0, count: 32), browser: discovery,
                    connectionFactory: discovery, listener: discovery, connections: controller,
                    sessionID: sessionID, acceptedPeer: acceptedPeer)
            },
            startupTrustMaintenanceOverride: trust,
            afterChannelProvision: { _ in await gate.wait() }
        )
        let operation = SelectedProfileChannelActivation(
            manager: manager, runtime: runtime, configuration: configuration, displayName: "Fixture",
            peer: peer, isCurrent: { true }
        )
        let activation = Task { @MainActor in try await operation.activate(grant: .initial({ _ in })) }
        var entered = gate.entered.stream.makeAsyncIterator()
        _ = await entered.next()
        activation.cancel()
        await gate.release()
        do {
            _ = try await activation.value
            Issue.record("Cancelled activation should fail")
        } catch let SelectedProfileChannelActivation.Failure.failed(cause, failures, uncertain) {
            #expect(cause is CancellationError)
            #expect(failures.isEmpty)
            #expect(!uncertain)
        }
        try await operation.recoverOrdinaryMessaging()
        #expect(await manager.running())
        #expect(await manager.logicalChannelRoute(for: peer) == nil)
        await manager.stop()
        try await profiles.stop()
    }
}
