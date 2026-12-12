import Foundation
import Testing
import BeakrNetCore
import BeakrNetData
import BeakrNetHost

private actor ProbeLink: BeakrNetTransport {
    nonisolated let id = TransportID()
    nonisolated let kind = TransportKind.local
    nonisolated let capabilities = TransportCapabilities(preservesOrder: true, supportsImmediateDelivery: true, supportsQueuedDelivery: true, supportsBackgroundDelivery: false)
    private let input: AsyncStream<BeakrNetEnvelope>
    private(set) var sent: [BeakrNetEnvelope] = []
    init(_ input: AsyncStream<BeakrNetEnvelope>) { self.input = input }
    func send(_ envelope: BeakrNetEnvelope) async throws { sent.append(envelope) }
    func receive() async -> BeakrNetEnvelope? { var iterator = input.makeAsyncIterator(); return await iterator.next() }
    func close() async {}
}

private actor ProbeResults {
    private(set) var calls: [(MessageID, Bool)] = []
    private(set) var bodies: [String] = []
    func record(_ id: MessageID, _ result: Bool) { calls.append((id, result)) }
    func body(_ value: String) { bodies.append(value) }
}

@Suite("Pinned application route probe")
struct PinnedRouteProbeTests {
    @Test("Unknown discriminator between ordinary texts", arguments: [false, true])
    func probe(reverse: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = try await PersistentDataState.open(fileURL: root.appendingPathComponent("inbox.json"))
        let left = NodeID(), right = NodeID(), network = NetworkID(), sessionID = SessionID()
        let source = reverse ? right : left, destination = reverse ? left : right
        let inbox = ApplicationMessageInbox()
        await inbox.attach(state, context: MessageProvenanceContext(profileID: UUID(), authorityID: UUID(), authorityEndpoint: "https://fixture.invalid", localCredentialID: UUID()))
        let results = ProbeResults(), updates = await inbox.updates()
        let observer = Task { for await message in updates { await results.body(message.body) } }
        defer { observer.cancel() }
        let session = BeakrNetSession(id: sessionID, networkID: network, localNodeID: destination, remoteNodeID: source, state: .active)
        let coordinator = PeerRouteCoordinator(networkID: network, remoteNodeID: source)
        let driver = SessionDeliveryDriver(session: session, coordinator: coordinator)
        let stream = AsyncStream<BeakrNetEnvelope>.makeStream(), link = ProbeLink(stream.stream)
        let owner = await AuthenticatedTransportRouteOwner(transport: link, coordinator: coordinator, driver: driver, incomingEnvelopeSink: { envelope in
            let accepted = await inbox.record(envelope)
            await results.record(envelope.messageID, accepted)
            return accepted
        })
        await owner.setPermitted(true)
        let codec = DataCodec()
        func textEnvelope(_ text: String, _ sequence: UInt64) throws -> BeakrNetEnvelope {
            let message = DataMessage(kind: .message, operation: DataOperation(namespace: "beakr", name: "text-message", version: 1), correlationID: DataCorrelationID(), body: Data(text.utf8))
            return try codec.makeEnvelope(for: message, networkID: network, sessionID: sessionID, sourceNodeID: source, destinationNodeID: destination, sequenceNumber: sequence, createdAt: Date(), deliveryPolicy: .standard)
        }
        let first = try textEnvelope("before", 1), last = try textEnvelope("after", 3)
        let probe = BeakrNetEnvelope(networkID: network, sessionID: sessionID, sourceNodeID: source, destinationNodeID: destination, sequenceNumber: 2, channel: .data, deliveryPolicy: DeliveryPolicy(durability: .ephemeral), payloadType: "application/vnd.example.capability+json", payload: Data("{}".utf8))
        stream.continuation.yield(first)
        stream.continuation.yield(probe)
        stream.continuation.yield(last)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline {
            let callsCount = await results.calls.count
            let sentCount = await link.sent.count
            let bodyCount = await results.bodies.count
            if callsCount == 3 && sentCount == 2 && bodyCount == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let calls = await results.calls
        #expect(calls.map(\.0) == [first.messageID, probe.messageID, last.messageID])
        #expect(calls.map(\.1) == [true, false, true])
        #expect(await results.bodies == ["before", "after"])
        #expect(Set(await state.recordedResults().map(\.messageID)) == Set([first.messageID, last.messageID]))
        let reopened = try await PersistentDataState.open(fileURL: root.appendingPathComponent("inbox.json"))
        #expect(Set(await reopened.recordedResults().map(\.messageID)) == Set([first.messageID, last.messageID]))
        let sent = await link.sent
        let acknowledgements = try sent.map { try JSONDecoder().decode(DeliveryAcknowledgement.self, from: $0.payload) }
        #expect(acknowledgements.map(\.messageID) == [first.messageID, last.messageID])
        #expect(await owner.generation() != nil)
        #expect(try await session.accept(probe) == .duplicate)
        stream.continuation.finish()
        await owner.setPermitted(false)
    }
}
