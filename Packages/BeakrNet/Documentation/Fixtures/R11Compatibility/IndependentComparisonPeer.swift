#if os(macOS)
import Foundation
import Network
import Testing
import BeakrNetCore
import BeakrNetSecurity
import BeakrNetHost
import BeakrNetData

private struct PeerInput: Codable {
    let reverseRoles: Bool
    let port: UInt16
    let privateKey: Data
    let credential: NodeCredential
    let authorityKey: Data
    let network: NetworkID
    let snapshot: CredentialRevocationSnapshot
    let localDER: Data
    let peerDER: Data
    let peerKey: Data
    let peerID: NodeID
    let session: SessionID
}

private actor PeerEvents {
    var ready = false
    var received: [String] = []
    var rejectedOffers = 0
    func setReady() { ready = true }
    func accept(_ envelope: BeakrNetEnvelope, inbox: ApplicationMessageInbox) async -> Bool {
        let success = await inbox.record(envelope)
        if envelope.payloadType == "application/vnd.beakrnet.logical-channel-capability+json", !success { rejectedOffers += 1 }
        if success, let message = try? DataCodec().decode(envelope: envelope), let text = String(data: message.body, encoding: .utf8) { received.append(text) }
        return success
    }
}

private final class PeerCertificateConnection: BonjourConnection, @unchecked Sendable {
    let base: NetworkBonjourConnection
    let certificate: BonjourPeerCertificate
    var id: UUID { base.id }
    init(base: NetworkBonjourConnection, certificate: BonjourPeerCertificate) { self.base = base; self.certificate = certificate }
    func start(stateHandler: @escaping @Sendable (BonjourConnectionState) -> Void) { base.start(stateHandler: stateHandler) }
    func sendFrame(_ data: Data) async throws { try await base.sendFrame(data) }
    func receiveFrame(maximumBytes: Int) async throws -> Data { try await base.receiveFrame(maximumBytes: maximumBytes) }
    func peerCertificate() throws -> BonjourPeerCertificate { certificate }
    func cancel() { base.cancel() }
}

@Suite("Independent pinned comparison peer", .enabled(if: ProcessInfo.processInfo.environment["BEAKR_MIXED_INPUT"] != nil))
struct IndependentComparisonPeer {
    @Test("Exchange across processes", .timeLimit(.minutes(1)))
    func exchange() async throws {
        let inputPath = try #require(ProcessInfo.processInfo.environment["BEAKR_MIXED_INPUT"])
        let input = try JSONDecoder().decode(PeerInput.self, from: Data(contentsOf: URL(fileURLWithPath: inputPath)))
        let identity = try NodeIdentity(privateKeyRepresentation: input.privateKey)
        let events = PeerEvents()
        let port = try #require(NWEndpoint.Port(rawValue: input.port))
        let base = NetworkBonjourConnection(connection: NWConnection(host: "127.0.0.1", port: port,
            using: try RelayTLSConfiguration.parameters(preSharedKey: Data(repeating: 0x42, count: 32))))
        base.start { state in if state == .ready { Task { await events.setReady() } } }
        defer { base.cancel() }
        let readyDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await events.ready), ContinuousClock.now < readyDeadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await events.ready)
        let certificate = BonjourPeerCertificate(derRepresentation: input.peerDER, publicKeyRepresentation: input.peerKey)
        let config = LANTransportConfiguration(identity: identity, credential: input.credential, trustedAuthorityPublicKey: input.authorityKey,
            networkID: input.network, environment: "integration", revocationSnapshot: input.snapshot,
            localCertificateDER: input.localDER, localCertificatePublicKey: identity.publicKeyRepresentation,
            capabilities: TransportCapabilities(maximumEnvelopeBytes: 512_000, preservesOrder: true, supportsImmediateDelivery: true,
                supportsQueuedDelivery: true, supportsBackgroundDelivery: false), now: { Date(timeIntervalSince1970: 2_000_000_000) })
        let transport = try await LANTransport.authenticate(connection: PeerCertificateConnection(base: base, certificate: certificate),
            role: input.reverseRoles ? .acceptor : .initiator, expectedPeerNodeID: input.peerID, advertisementNonce: Data(repeating: 0xa5, count: 32), configuration: config)
        let session = BeakrNetSession(id: input.session, networkID: input.network, localNodeID: identity.nodeID, remoteNodeID: input.peerID, state: .active)
        let routes = PeerRouteCoordinator(networkID: input.network, remoteNodeID: input.peerID)
        let driver = SessionDeliveryDriver(session: session, coordinator: routes)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = try await PersistentDataState.open(fileURL: root.appendingPathComponent("messages.json"))
        let inbox = ApplicationMessageInbox()
        await inbox.attach(state, context: MessageProvenanceContext(profileID: UUID(), authorityID: UUID(), authorityEndpoint: "https://fixture.invalid", localCredentialID: UUID()))
        let owner = await AuthenticatedTransportRouteOwner(transport: transport, coordinator: routes, driver: driver,
            incomingEnvelopeSink: { await events.accept($0, inbox: inbox) })
        await owner.setPermitted(true)
        let codec = DataCodec()
        func message(_ body: String, _ sequence: UInt64) throws -> BeakrNetEnvelope {
            let value = DataMessage(kind: .message, operation: DataOperation(namespace: "beakr", name: "text-message", version: 1), correlationID: DataCorrelationID(), body: Data(body.utf8))
            return try codec.makeEnvelope(for: value, networkID: input.network, sessionID: input.session, sourceNodeID: identity.nodeID,
                destinationNodeID: input.peerID, sequenceNumber: sequence, createdAt: Date(timeIntervalSince1970: 2_000_000_000), deliveryPolicy: .init(durability: .ephemeral))
        }
        try await transport.send(message("old-before", 1))
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while await events.received.count < 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await events.received == ["new-before", "new-after"])
        #expect(await events.rejectedOffers == 1)
        #expect(await state.recordedResults().count == 2)
        try await transport.send(message("old-after", 2))
        try await Task.sleep(for: .milliseconds(300))
        await owner.setPermitted(false)
        await transport.close()
        let reopened = try await PersistentDataState.open(fileURL: root.appendingPathComponent("messages.json"))
        let persisted = await reopened.recordedResults()
        #expect(persisted.compactMap { $0.response.flatMap { String(data: $0.body, encoding: .utf8) } } == ["new-before", "new-after"])
    }
}
#endif
