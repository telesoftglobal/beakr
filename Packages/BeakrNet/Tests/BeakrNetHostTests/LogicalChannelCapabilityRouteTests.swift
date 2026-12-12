import Foundation
import Testing
import BeakrNetCore
import BeakrNetData
import BeakrNetAuthority
@testable import BeakrNetHost

private actor CapabilityTestTransport: BeakrNetTransport, RevocationSnapshotConsumer {
    enum TestError: Error { case dataSendFailed }
    nonisolated var revocationConsumerID: TransportID { id }
    func installRevocationSnapshot(_ snapshot: CredentialRevocationSnapshot) {}
    nonisolated let id = TransportID()
    nonisolated let kind = TransportKind.local
    nonisolated let capabilities = TransportCapabilities(preservesOrder: true, supportsImmediateDelivery: true,
        supportsQueuedDelivery: true, supportsBackgroundDelivery: false)
    let inbound: AsyncStream<BeakrNetEnvelope>
    let outbound: AsyncStream<BeakrNetEnvelope>.Continuation
    let dropConfirmations: Bool
    let confirmationGate: CapabilitySendGate?
    let confirmationReturnGate: CapabilitySendGate?
    let dataGate: CapabilitySendGate?
    let failDataAfterGate: Bool
    let openGate: CapabilitySendGate?
    let closeGate: CapabilitySendGate?
    let reconcileGate: CapabilitySendGate?
    let openedGate: CapabilitySendGate?
    private(set) var sent: [BeakrNetEnvelope] = []
    init(inbound: AsyncStream<BeakrNetEnvelope>, outbound: AsyncStream<BeakrNetEnvelope>.Continuation, dropConfirmations: Bool = false, confirmationGate: CapabilitySendGate? = nil, confirmationReturnGate: CapabilitySendGate? = nil, dataGate: CapabilitySendGate? = nil, failDataAfterGate: Bool = false, openGate: CapabilitySendGate? = nil, closeGate: CapabilitySendGate? = nil, reconcileGate: CapabilitySendGate? = nil, openedGate: CapabilitySendGate? = nil) {
        self.inbound = inbound; self.outbound = outbound; self.dropConfirmations = dropConfirmations; self.confirmationGate = confirmationGate; self.confirmationReturnGate = confirmationReturnGate; self.dataGate = dataGate; self.failDataAfterGate = failDataAfterGate; self.openGate = openGate; self.closeGate = closeGate; self.reconcileGate = reconcileGate; self.openedGate = openedGate
    }
    func send(_ envelope: BeakrNetEnvelope) async throws {
        sent.append(envelope)
        if case .confirmation = try? LogicalChannelCapabilityCodec().decode(envelope: envelope) {
            if dropConfirmations { return }
            if let confirmationGate { await confirmationGate.wait() }
        }
        if case .data = try? LogicalDataChannelCodec().decode(envelope: envelope).message, let dataGate {
            await dataGate.wait()
            if failDataAfterGate { throw TestError.dataSendFailed }
        }
        if case .open = try? LogicalDataChannelCodec().decode(envelope: envelope).message, let openGate {
            await openGate.wait()
        }
        if case .close = try? LogicalDataChannelCodec().decode(envelope: envelope).message, let closeGate {
            await closeGate.wait()
        }
        if case .reconcile = try? LogicalDataChannelCodec().decode(envelope: envelope).message, let reconcileGate {
            await reconcileGate.wait()
        }
        if case .opened = try? LogicalDataChannelCodec().decode(envelope: envelope).message, let openedGate {
            await openedGate.wait()
        }
        outbound.yield(envelope)
        if case .confirmation = try? LogicalChannelCapabilityCodec().decode(envelope: envelope), let confirmationReturnGate {
            await confirmationReturnGate.wait()
        }
    }
    func receive() async -> BeakrNetEnvelope? { var iterator = inbound.makeAsyncIterator(); return await iterator.next() }
    func close() async { outbound.finish() }
}

private actor CapabilitySendGate {
    private(set) var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async {
        entered = true
        await withCheckedContinuation { continuation = $0 }
    }
    func release() { continuation?.resume(); continuation = nil }
}

private actor CapabilityInboxProbe {
    private(set) var ids: [MessageID] = []
    func record(_ envelope: BeakrNetEnvelope) -> Bool { ids.append(envelope.messageID); return true }
}

private actor LogicalChannelDataProbe {
    private(set) var values: [UUID: [Data]] = [:]
    func receive(_ channel: UUID, _ data: Data) { values[channel, default: []].append(data) }
}

private actor ChannelDrainProbe {
    private(set) var result: LogicalChannelStoreWriter.DrainResult?
    func record(_ value: LogicalChannelStoreWriter.DrainResult) { result = value }
}

private actor ChannelControlProbe {
    private(set) var returned = false
    private(set) var failure: LogicalDataChannelState.Failure?
    func record(_ value: LogicalDataChannelState.Failure?) { failure = value; returned = true }
}

@Suite("Authenticated route capability negotiation")
struct LogicalChannelCapabilityRouteTests {
    @Test("A reconciliation batch stops after its route changes", .timeLimit(.minutes(1)))
    func reconciliationBatchRouteChange() async throws {
        let network = NetworkID(), sessionID = SessionID(), left = NodeID(), right = NodeID()
        let leftState = LogicalDataChannelState(networkID: network, localNodeID: left, peerNodeID: right)
        let rightState = LogicalDataChannelState(networkID: network, localNodeID: right, peerNodeID: left)
        await leftState.setGranted(true); await rightState.setGranted(true)
        let leftSession = BeakrNetSession(id: sessionID, networkID: network, localNodeID: left, remoteNodeID: right, state: .active)
        let rightSession = BeakrNetSession(id: sessionID, networkID: network, localNodeID: right, remoteNodeID: left, state: .active)
        let leftRoutes = PeerRouteCoordinator(networkID: network, remoteNodeID: right)
        let rightRoutes = PeerRouteCoordinator(networkID: network, remoteNodeID: left)
        let toLeft = AsyncStream<BeakrNetEnvelope>.makeStream(), toRight = AsyncStream<BeakrNetEnvelope>.makeStream()
        let a = CapabilityTestTransport(inbound: toLeft.stream, outbound: toRight.continuation)
        let b = CapabilityTestTransport(inbound: toRight.stream, outbound: toLeft.continuation)
        let firstLeft = await AuthenticatedTransportRouteOwner(transport: a, coordinator: leftRoutes,
            driver: SessionDeliveryDriver(session: leftSession, coordinator: leftRoutes), capabilitySession: leftSession, logicalChannelState: leftState)
        let firstRight = await AuthenticatedTransportRouteOwner(transport: b, coordinator: rightRoutes,
            driver: SessionDeliveryDriver(session: rightSession, coordinator: rightRoutes), capabilitySession: rightSession, logicalChannelState: rightState)
        await firstLeft.setPermitted(true); await firstRight.setPermitted(true)
        let readyDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < readyDeadline {
            if await firstLeft.logicalChannelCapabilityStatus() == .available(2), await firstRight.logicalChannelCapabilityStatus() == .available(2) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await firstLeft.logicalChannelCapabilityStatus() == .available(2))
        try #require(await firstRight.logicalChannelCapabilityStatus() == .available(2))
        let first = try await firstLeft.openLogicalDataChannel(), second = try await firstLeft.openLogicalDataChannel()
        let openDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < openDeadline {
            if await leftState.status(channel: first) == .open, await leftState.status(channel: second) == .open { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await leftState.status(channel: first) == .open)
        try #require(await leftState.status(channel: second) == .open)
        await firstLeft.setPermitted(false); await firstRight.setPermitted(false)
        toLeft.continuation.finish(); toRight.continuation.finish()

        let nextToLeft = AsyncStream<BeakrNetEnvelope>.makeStream(), nextToRight = AsyncStream<BeakrNetEnvelope>.makeStream()
        let gate = CapabilitySendGate()
        let nextA = CapabilityTestTransport(inbound: nextToLeft.stream, outbound: nextToRight.continuation, reconcileGate: gate)
        let nextB = CapabilityTestTransport(inbound: nextToRight.stream, outbound: nextToLeft.continuation)
        let nextLeft = await AuthenticatedTransportRouteOwner(transport: nextA, coordinator: leftRoutes,
            driver: SessionDeliveryDriver(session: leftSession, coordinator: leftRoutes), capabilitySession: leftSession, logicalChannelState: leftState)
        let nextRight = await AuthenticatedTransportRouteOwner(transport: nextB, coordinator: rightRoutes,
            driver: SessionDeliveryDriver(session: rightSession, coordinator: rightRoutes), capabilitySession: rightSession, logicalChannelState: rightState)
        await nextLeft.setPermitted(true); await nextRight.setPermitted(true)
        let reconnectDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < reconnectDeadline {
            if await nextLeft.logicalChannelCapabilityStatus() == .available(2), await nextRight.logicalChannelCapabilityStatus() == .available(2) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await nextLeft.logicalChannelCapabilityStatus() == .available(2))
        try #require(await nextRight.logicalChannelCapabilityStatus() == .available(2))
        let batch = Task { try await nextLeft.reconcileSuspendedLogicalDataChannels() }
        let gateDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !(await gate.entered), ContinuousClock.now < gateDeadline { try await Task.sleep(for: .milliseconds(10)) }
        guard await gate.entered else {
            Issue.record("Reconciliation did not reach the gate")
            await gate.release(); await nextLeft.setPermitted(false); await nextRight.setPermitted(false)
            _ = try? await batch.value
            nextToLeft.continuation.finish(); nextToRight.continuation.finish()
            return
        }
        await nextLeft.setPermitted(false)
        await gate.release()
        let results = try await batch.value
        let ordered = [first, second].sorted { $0.uuidString < $1.uuidString }
        #expect(Set(results.keys) == Set(ordered))
        #expect(results[ordered[1]] == .failed(.staleRoute))
        let sent = await nextA.sent.filter { (try? LogicalDataChannelCodec().decode(envelope: $0)).map { if case .reconcile = $0.message { true } else { false } } ?? false }
        #expect(sent.count == 1)
        await nextRight.setPermitted(false)
        nextToLeft.continuation.finish(); nextToRight.continuation.finish()
    }

    @Test("A renewed grant uses a fresh channel on the existing route", .timeLimit(.minutes(1)))
    func renewedGrantOnActiveRoute() async throws {
        let network = NetworkID(), sessionID = SessionID(), left = NodeID(), right = NodeID()
        let toLeft = AsyncStream<BeakrNetEnvelope>.makeStream(), toRight = AsyncStream<BeakrNetEnvelope>.makeStream()
        let leftTransport = CapabilityTestTransport(inbound: toLeft.stream, outbound: toRight.continuation)
        let rightTransport = CapabilityTestTransport(inbound: toRight.stream, outbound: toLeft.continuation)
        let leftState = LogicalDataChannelState(networkID: network, localNodeID: left, peerNodeID: right)
        let rightState = LogicalDataChannelState(networkID: network, localNodeID: right, peerNodeID: left)
        await leftState.setGranted(true); await rightState.setGranted(true)
        let leftSession = BeakrNetSession(id: sessionID, networkID: network, localNodeID: left, remoteNodeID: right, state: .active)
        let rightSession = BeakrNetSession(id: sessionID, networkID: network, localNodeID: right, remoteNodeID: left, state: .active)
        let leftRoutes = PeerRouteCoordinator(networkID: network, remoteNodeID: right)
        let rightRoutes = PeerRouteCoordinator(networkID: network, remoteNodeID: left)
        let leftOwner = await AuthenticatedTransportRouteOwner(transport: leftTransport, coordinator: leftRoutes,
            driver: SessionDeliveryDriver(session: leftSession, coordinator: leftRoutes), capabilitySession: leftSession, logicalChannelState: leftState)
        let rightOwner = await AuthenticatedTransportRouteOwner(transport: rightTransport, coordinator: rightRoutes,
            driver: SessionDeliveryDriver(session: rightSession, coordinator: rightRoutes), capabilitySession: rightSession, logicalChannelState: rightState)
        await leftOwner.setPermitted(true); await rightOwner.setPermitted(true)
        let readyDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < readyDeadline {
            if await leftOwner.logicalChannelCapabilityStatus() == .available(2), await rightOwner.logicalChannelCapabilityStatus() == .available(2) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await leftOwner.logicalChannelCapabilityStatus() == .available(2))
        try #require(await rightOwner.logicalChannelCapabilityStatus() == .available(2))
        let old = try await leftOwner.openLogicalDataChannel()
        let oldDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await leftState.status(channel: old) != .open, ContinuousClock.now < oldDeadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await leftState.status(channel: old) == .open)
        await leftState.setGranted(false)
        await #expect(throws: LogicalDataChannelState.Failure.unauthorized) {
            try await leftOwner.sendLogicalData(Data("withdrawn".utf8), channel: old)
        }
        await leftState.setGranted(true)
        await #expect(throws: LogicalDataChannelState.Failure.invalidState) {
            try await leftOwner.sendLogicalData(Data("stale".utf8), channel: old)
        }
        let fresh = try await leftOwner.openLogicalDataChannel()
        let freshDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await leftState.status(channel: fresh) != .open, ContinuousClock.now < freshDeadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await leftState.status(channel: fresh) == .open)
        try await leftOwner.sendLogicalData(Data("fresh".utf8), channel: fresh)
        let dataDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await rightState.committedData().isEmpty, ContinuousClock.now < dataDeadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await rightState.committedData().map(\.body) == [Data("fresh".utf8)])
        #expect(await rightState.status(channel: old) == .open)
        let secondFresh = try await leftOwner.openLogicalDataChannel()
        let capacityDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await leftState.status(channel: secondFresh) == .opening, ContinuousClock.now < capacityDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await leftState.status(channel: secondFresh) == .closedUnconfirmed)
        #expect(await rightState.status(channel: secondFresh) == nil)
        await leftOwner.setPermitted(false); await rightOwner.setPermitted(false)
        toLeft.continuation.finish(); toRight.continuation.finish()

        let nextToLeft = AsyncStream<BeakrNetEnvelope>.makeStream(), nextToRight = AsyncStream<BeakrNetEnvelope>.makeStream()
        let nextLeftTransport = CapabilityTestTransport(inbound: nextToLeft.stream, outbound: nextToRight.continuation)
        let nextRightTransport = CapabilityTestTransport(inbound: nextToRight.stream, outbound: nextToLeft.continuation)
        let nextLeft = await AuthenticatedTransportRouteOwner(transport: nextLeftTransport, coordinator: leftRoutes,
            driver: SessionDeliveryDriver(session: leftSession, coordinator: leftRoutes), capabilitySession: leftSession, logicalChannelState: leftState)
        let nextRight = await AuthenticatedTransportRouteOwner(transport: nextRightTransport, coordinator: rightRoutes,
            driver: SessionDeliveryDriver(session: rightSession, coordinator: rightRoutes), capabilitySession: rightSession, logicalChannelState: rightState)
        await nextLeft.setPermitted(true); await nextRight.setPermitted(true)
        let reconnectDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < reconnectDeadline {
            if await nextLeft.logicalChannelCapabilityStatus() == .available(2), await nextRight.logicalChannelCapabilityStatus() == .available(2) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await nextLeft.logicalChannelCapabilityStatus() == .available(2))
        try #require(await nextRight.logicalChannelCapabilityStatus() == .available(2))
        let submissions = try await nextRight.reconcileSuspendedLogicalDataChannels()
        #expect(Set(submissions.keys) == Set([old, fresh]))
        #expect(submissions[fresh] == .submitted)
        let staleDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await rightState.status(channel: old) == .reconciling, ContinuousClock.now < staleDeadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await rightState.status(channel: old) == .closedUnconfirmed)
        let reconcileDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await leftState.status(channel: fresh) != .open, ContinuousClock.now < reconcileDeadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await leftState.status(channel: fresh) == .open)
        let replacement = try await nextLeft.openLogicalDataChannel()
        let replacementDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await leftState.status(channel: replacement) == .opening, ContinuousClock.now < replacementDeadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await leftState.status(channel: replacement) == .open)
        try await nextLeft.sendLogicalData(Data("replacement".utf8), channel: replacement)
        let replacementDataDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await rightState.committedData().count < 2, ContinuousClock.now < replacementDataDeadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await rightState.committedData().map(\.body) == [Data("fresh".utf8), Data("replacement".utf8)])
        await nextLeft.setPermitted(false); await nextRight.setPermitted(false)
        await #expect(throws: LogicalDataChannelState.Failure.unavailable) {
            try await nextRight.reconcileSuspendedLogicalDataChannels()
        }
        nextToLeft.continuation.finish(); nextToRight.continuation.finish()
    }

    @Test("An early channel open during a suspended confirmation", .timeLimit(.minutes(1)), arguments: [false, true])
    func earlyOpenDuringConfirmation(holdPastDeadline: Bool) async throws {
        let network = NetworkID(), sessionID = SessionID(), left = NodeID(), right = NodeID()
        let toLeft = AsyncStream<BeakrNetEnvelope>.makeStream(), toRight = AsyncStream<BeakrNetEnvelope>.makeStream()
        let gate = CapabilitySendGate(), inbox = CapabilityInboxProbe()
        let a = CapabilityTestTransport(inbound: toLeft.stream, outbound: toRight.continuation, confirmationReturnGate: gate)
        let b = CapabilityTestTransport(inbound: toRight.stream, outbound: toLeft.continuation)
        let leftState = LogicalDataChannelState(networkID: network, localNodeID: left, peerNodeID: right)
        let rightState = LogicalDataChannelState(networkID: network, localNodeID: right, peerNodeID: left)
        await leftState.setGranted(true); await rightState.setGranted(true)
        let leftSession = BeakrNetSession(id: sessionID, networkID: network, localNodeID: left, remoteNodeID: right, state: .active)
        let rightSession = BeakrNetSession(id: sessionID, networkID: network, localNodeID: right, remoteNodeID: left, state: .active)
        let leftRoutes = PeerRouteCoordinator(networkID: network, remoteNodeID: right), rightRoutes = PeerRouteCoordinator(networkID: network, remoteNodeID: left)
        let leftOwner = await AuthenticatedTransportRouteOwner(transport: a, coordinator: leftRoutes,
            driver: SessionDeliveryDriver(session: leftSession, coordinator: leftRoutes), incomingEnvelopeSink: { await inbox.record($0) },
            capabilitySession: leftSession, logicalChannelState: leftState)
        let rightOwner = await AuthenticatedTransportRouteOwner(transport: b, coordinator: rightRoutes,
            driver: SessionDeliveryDriver(session: rightSession, coordinator: rightRoutes), capabilitySession: rightSession, logicalChannelState: rightState)
        await leftOwner.setPermitted(true); await rightOwner.setPermitted(true)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < deadline {
            if await gate.entered, await rightOwner.logicalChannelCapabilityStatus() == .available(2) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard await gate.entered, await rightOwner.logicalChannelCapabilityStatus() == .available(2) else {
            Issue.record("Negotiation did not reach the gated interleaving")
            await gate.release(); await leftOwner.setPermitted(false); await rightOwner.setPermitted(false)
            toLeft.continuation.finish(); toRight.continuation.finish(); return
        }
        #expect(await leftOwner.logicalChannelCapabilityStatus() == .negotiating)
        let channel = try await rightOwner.openLogicalDataChannel()
        #expect(await rightState.status(channel: channel) == .opening)
        #expect(await leftState.status(channel: channel) == nil)
        if holdPastDeadline {
            let expiry = ContinuousClock.now.advanced(by: .seconds(7))
            while ContinuousClock.now < expiry {
                if await leftOwner.logicalChannelCapabilityStatus() == .unavailable,
                   await rightState.status(channel: channel) == .closedUnconfirmed { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(await leftOwner.logicalChannelCapabilityStatus() == .unavailable)
            #expect(await rightState.status(channel: channel) == .closedUnconfirmed)
            await gate.release()
            let marker = BeakrNetEnvelope(networkID: network, sessionID: sessionID, sourceNodeID: right, destinationNodeID: left,
                sequenceNumber: 99, channel: .data, deliveryPolicy: .init(durability: .ephemeral), payloadType: "fixture.marker", payload: Data())
            try await b.send(marker)
            let markerDeadline = ContinuousClock.now.advanced(by: .seconds(3))
            while await inbox.ids.isEmpty, ContinuousClock.now < markerDeadline { try await Task.sleep(for: .milliseconds(10)) }
            #expect(await inbox.ids == [marker.messageID])
            #expect(await leftState.status(channel: channel) == nil)
            #expect(await rightState.status(channel: channel) == .closedUnconfirmed)
            #expect(await rightOwner.logicalChannelCapabilityStatus() == .available(2))
            let oldOpen = try #require(await b.sent.first {
                guard let frame = try? LogicalDataChannelCodec().decode(envelope: $0), case .open(let id, _) = frame.message else { return false }
                return id == channel
            })
            await leftOwner.setPermitted(false); await rightOwner.setPermitted(false)
            toLeft.continuation.finish(); toRight.continuation.finish()
            let newToLeft = AsyncStream<BeakrNetEnvelope>.makeStream(), newToRight = AsyncStream<BeakrNetEnvelope>.makeStream()
            let newA = CapabilityTestTransport(inbound: newToLeft.stream, outbound: newToRight.continuation)
            let newB = CapabilityTestTransport(inbound: newToRight.stream, outbound: newToLeft.continuation)
            let newLeft = await AuthenticatedTransportRouteOwner(transport: newA, coordinator: leftRoutes,
                driver: SessionDeliveryDriver(session: leftSession, coordinator: leftRoutes), incomingEnvelopeSink: { await inbox.record($0) },
                capabilitySession: leftSession, logicalChannelState: leftState)
            let newRight = await AuthenticatedTransportRouteOwner(transport: newB, coordinator: rightRoutes,
                driver: SessionDeliveryDriver(session: rightSession, coordinator: rightRoutes), capabilitySession: rightSession, logicalChannelState: rightState)
            await newLeft.setPermitted(true); await newRight.setPermitted(true)
            let readyDeadline = ContinuousClock.now.advanced(by: .seconds(3))
            while ContinuousClock.now < readyDeadline {
                if await newLeft.logicalChannelCapabilityStatus() == .available(2), await newRight.logicalChannelCapabilityStatus() == .available(2) { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(await newLeft.logicalChannelCapabilityStatus() == .available(2))
            try #require(await newRight.logicalChannelCapabilityStatus() == .available(2))
            await #expect(throws: LogicalDataChannelState.Failure.invalidState) { try await newRight.reconcileLogicalDataChannel(channel) }
            let staleID = MessageID()
            let staleOpen = BeakrNetEnvelope(messageID: staleID, networkID: network, sessionID: sessionID, sourceNodeID: right,
                destinationNodeID: left, sequenceNumber: 100, channel: .data, deliveryPolicy: .init(durability: .ephemeral),
                payloadType: oldOpen.payloadType, payload: oldOpen.payload)
            try await newB.send(staleOpen)
            let newMarker = BeakrNetEnvelope(networkID: network, sessionID: sessionID, sourceNodeID: right, destinationNodeID: left,
                sequenceNumber: 101, channel: .data, deliveryPolicy: .init(durability: .ephemeral), payloadType: "fixture.marker", payload: Data())
            try await newB.send(newMarker)
            let replayDeadline = ContinuousClock.now.advanced(by: .seconds(3))
            while await inbox.ids.count < 2, ContinuousClock.now < replayDeadline { try await Task.sleep(for: .milliseconds(10)) }
            #expect(await inbox.ids == [marker.messageID, newMarker.messageID])
            #expect(await leftSession.diagnosticHistory.contains { if case .envelopeAccepted(let id, _) = $0 { id == staleID } else { false } })
            #expect(await leftState.status(channel: channel) == nil)
            let freshFirst = try await newRight.openLogicalDataChannel()
            let freshSecond = try await newRight.openLogicalDataChannel()
            let freshDeadline = ContinuousClock.now.advanced(by: .seconds(3))
            while ContinuousClock.now < freshDeadline {
                if await rightState.status(channel: freshFirst) == .open, await rightState.status(channel: freshSecond) == .open { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(await rightState.status(channel: freshFirst) == .open)
            try #require(await rightState.status(channel: freshSecond) == .open)
            #expect(await leftState.status(channel: freshFirst) == .open)
            #expect(await leftState.status(channel: freshSecond) == .open)
            #expect(await rightState.status(channel: channel) == .closedUnconfirmed)
            #expect(await leftState.status(channel: channel) == nil)
            try await newRight.sendLogicalData(Data("first after timeout".utf8), channel: freshFirst)
            try await newRight.sendLogicalData(Data("second after timeout".utf8), channel: freshSecond)
            let dataDeadline = ContinuousClock.now.advanced(by: .seconds(3))
            while await leftState.committedData().count < 2, ContinuousClock.now < dataDeadline { try await Task.sleep(for: .milliseconds(10)) }
            let committed = await leftState.committedData()
            #expect(committed.contains { $0.channelID == freshFirst && $0.body == Data("first after timeout".utf8) })
            #expect(committed.contains { $0.channelID == freshSecond && $0.body == Data("second after timeout".utf8) })
            await newLeft.setPermitted(false); await newRight.setPermitted(false)
            newToLeft.continuation.finish(); newToRight.continuation.finish(); return
        }
        await gate.release()
        let openDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < openDeadline {
            if await leftState.status(channel: channel) == .open, await rightState.status(channel: channel) == .open { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await leftState.status(channel: channel) == .open)
        #expect(await rightState.status(channel: channel) == .open)
        await leftOwner.setPermitted(false); await rightOwner.setPermitted(false)
        toLeft.continuation.finish(); toRight.continuation.finish()
    }
    @Test("A stalled channel response does not block later incoming traffic indefinitely", .timeLimit(.minutes(1)))
    func responseDeadlineUnblocksReceive() async throws {
        let network = NetworkID(), sessionID = SessionID(), left = NodeID(), right = NodeID()
        let toLeft = AsyncStream<BeakrNetEnvelope>.makeStream(), toRight = AsyncStream<BeakrNetEnvelope>.makeStream()
        let gate = CapabilitySendGate(), inbox = CapabilityInboxProbe()
        let a = CapabilityTestTransport(inbound: toLeft.stream, outbound: toRight.continuation)
        let b = CapabilityTestTransport(inbound: toRight.stream, outbound: toLeft.continuation, openedGate: gate)
        let leftState = LogicalDataChannelState(networkID: network, localNodeID: left, peerNodeID: right)
        let rightState = LogicalDataChannelState(networkID: network, localNodeID: right, peerNodeID: left)
        await leftState.setGranted(true); await rightState.setGranted(true)
        let leftSession = BeakrNetSession(id: sessionID, networkID: network, localNodeID: left, remoteNodeID: right, state: .active)
        let rightSession = BeakrNetSession(id: sessionID, networkID: network, localNodeID: right, remoteNodeID: left, state: .active)
        let leftRoutes = PeerRouteCoordinator(networkID: network, remoteNodeID: right), rightRoutes = PeerRouteCoordinator(networkID: network, remoteNodeID: left)
        let sender = await AuthenticatedTransportRouteOwner(transport: a, coordinator: leftRoutes,
            driver: SessionDeliveryDriver(session: leftSession, coordinator: leftRoutes), capabilitySession: leftSession, logicalChannelState: leftState)
        let receiver = await AuthenticatedTransportRouteOwner(transport: b, coordinator: rightRoutes,
            driver: SessionDeliveryDriver(session: rightSession, coordinator: rightRoutes), incomingEnvelopeSink: { await inbox.record($0) },
            capabilitySession: rightSession, logicalChannelState: rightState)
        await sender.setPermitted(true); await receiver.setPermitted(true)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < deadline {
            if await sender.logicalChannelCapabilityStatus() == .available(2), await receiver.logicalChannelCapabilityStatus() == .available(2) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await sender.logicalChannelCapabilityStatus() == .available(2))
        try #require(await receiver.logicalChannelCapabilityStatus() == .available(2))
        let channel = try await sender.openLogicalDataChannel()
        let gateDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !(await gate.entered), ContinuousClock.now < gateDeadline { try await Task.sleep(for: .milliseconds(10)) }
        guard await gate.entered else {
            Issue.record("Response did not reach gate"); await gate.release()
            await sender.setPermitted(false); await receiver.setPermitted(false)
            toLeft.continuation.finish(); toRight.continuation.finish(); return
        }
        let marker = BeakrNetEnvelope(networkID: network, sessionID: sessionID, sourceNodeID: left, destinationNodeID: right,
            sequenceNumber: 99, channel: .data, deliveryPolicy: .init(durability: .ephemeral), payloadType: "fixture.marker", payload: Data())
        try await a.send(marker)
        let markerDeadline = ContinuousClock.now.advanced(by: .seconds(7))
        while await inbox.ids.isEmpty, ContinuousClock.now < markerDeadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(await inbox.ids == [marker.messageID])
        #expect(await leftState.status(channel: channel) == .closedUnconfirmed)
        await gate.release()
        await sender.setPermitted(false); await receiver.setPermitted(false)
        toLeft.continuation.finish(); toRight.continuation.finish()
    }

    @Test("Timed-out Data releases its slot after a late transport outcome", .timeLimit(.minutes(1)), arguments: [false, true])
    func dataDeadlineDuringSend(failAfterGate: Bool) async throws {
        let network = NetworkID(), sessionID = SessionID(), left = NodeID(), right = NodeID()
        let toLeft = AsyncStream<BeakrNetEnvelope>.makeStream(), toRight = AsyncStream<BeakrNetEnvelope>.makeStream()
        let gate = CapabilitySendGate()
        let a = CapabilityTestTransport(inbound: toLeft.stream, outbound: toRight.continuation, dataGate: gate, failDataAfterGate: failAfterGate)
        let b = CapabilityTestTransport(inbound: toRight.stream, outbound: toLeft.continuation)
        let leftState = LogicalDataChannelState(networkID: network, localNodeID: left, peerNodeID: right)
        let rightState = LogicalDataChannelState(networkID: network, localNodeID: right, peerNodeID: left)
        await leftState.setGranted(true); await rightState.setGranted(true)
        let leftSession = BeakrNetSession(id: sessionID, networkID: network, localNodeID: left, remoteNodeID: right, state: .active)
        let rightSession = BeakrNetSession(id: sessionID, networkID: network, localNodeID: right, remoteNodeID: left, state: .active)
        let leftRoutes = PeerRouteCoordinator(networkID: network, remoteNodeID: right), rightRoutes = PeerRouteCoordinator(networkID: network, remoteNodeID: left)
        let sender = await AuthenticatedTransportRouteOwner(transport: a, coordinator: leftRoutes,
            driver: SessionDeliveryDriver(session: leftSession, coordinator: leftRoutes), capabilitySession: leftSession, logicalChannelState: leftState)
        let receiver = await AuthenticatedTransportRouteOwner(transport: b, coordinator: rightRoutes,
            driver: SessionDeliveryDriver(session: rightSession, coordinator: rightRoutes), capabilitySession: rightSession, logicalChannelState: rightState)
        await sender.setPermitted(true); await receiver.setPermitted(true)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < deadline {
            if await sender.logicalChannelCapabilityStatus() == .available(2), await receiver.logicalChannelCapabilityStatus() == .available(2) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await sender.logicalChannelCapabilityStatus() == .available(2))
        try #require(await receiver.logicalChannelCapabilityStatus() == .available(2))
        let channel = try await sender.openLogicalDataChannel()
        let openDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await leftState.status(channel: channel) != .open, ContinuousClock.now < openDeadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await leftState.status(channel: channel) == .open)
        let result = ChannelControlProbe()
        let pending = Task {
            do { try await sender.sendLogicalData(Data("late data".utf8), channel: channel); await result.record(nil) }
            catch let error as LogicalDataChannelState.Failure { await result.record(error) }
            catch { Issue.record("Unexpected Data error: \(error)"); await result.record(nil) }
        }
        let gateDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !(await gate.entered), ContinuousClock.now < gateDeadline { try await Task.sleep(for: .milliseconds(10)) }
        guard await gate.entered else {
            Issue.record("Data did not reach gate"); await gate.release(); await pending.value
            await sender.setPermitted(false); await receiver.setPermitted(false)
            toLeft.continuation.finish(); toRight.continuation.finish(); return
        }
        let expiryDeadline = ContinuousClock.now.advanced(by: .seconds(7))
        while !(await result.returned), ContinuousClock.now < expiryDeadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(await result.returned)
        #expect(await result.failure == .submissionUncertain)
        #expect(await rightState.committedData().isEmpty)
        #expect(await leftState.status(channel: channel) == .open)
        // The timed-out transport send still owns its admission slot.
        #expect(await leftState.inFlightSubmissionCount == 1)
        await gate.release(); await pending.value
        let receiveDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        if !failAfterGate {
            while await rightState.committedData().isEmpty, ContinuousClock.now < receiveDeadline { try await Task.sleep(for: .milliseconds(10)) }
            #expect(await rightState.committedData().map(\.body) == [Data("late data".utf8)])
        }
        while await leftState.inFlightSubmissionCount != 0, ContinuousClock.now < receiveDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await leftState.inFlightSubmissionCount == 0)
        if failAfterGate { #expect(await rightState.committedData().isEmpty) }
        #expect(await result.failure == .submissionUncertain)
        await sender.setPermitted(false); await receiver.setPermitted(false)
        toLeft.continuation.finish(); toRight.continuation.finish()
    }

    @Test("Close and reconcile callers time out while transport remains suspended", .timeLimit(.minutes(1)), arguments: [false, true])
    func controlDeadlineDuringSend(reconcile: Bool) async throws {
        let network = NetworkID(), sessionID = SessionID(), left = NodeID(), right = NodeID()
        let firstLeft = AsyncStream<BeakrNetEnvelope>.makeStream(), firstRight = AsyncStream<BeakrNetEnvelope>.makeStream()
        let gate = CapabilitySendGate()
        let a = CapabilityTestTransport(inbound: firstLeft.stream, outbound: firstRight.continuation, closeGate: reconcile ? nil : gate)
        let b = CapabilityTestTransport(inbound: firstRight.stream, outbound: firstLeft.continuation)
        let leftState = LogicalDataChannelState(networkID: network, localNodeID: left, peerNodeID: right)
        let rightState = LogicalDataChannelState(networkID: network, localNodeID: right, peerNodeID: left)
        await leftState.setGranted(true); await rightState.setGranted(true)
        let leftSession = BeakrNetSession(id: sessionID, networkID: network, localNodeID: left, remoteNodeID: right, state: .active)
        let rightSession = BeakrNetSession(id: sessionID, networkID: network, localNodeID: right, remoteNodeID: left, state: .active)
        let leftRoutes = PeerRouteCoordinator(networkID: network, remoteNodeID: right), rightRoutes = PeerRouteCoordinator(networkID: network, remoteNodeID: left)
        let leftDriver = SessionDeliveryDriver(session: leftSession, coordinator: leftRoutes), rightDriver = SessionDeliveryDriver(session: rightSession, coordinator: rightRoutes)
        let firstSender = await AuthenticatedTransportRouteOwner(transport: a, coordinator: leftRoutes, driver: leftDriver, capabilitySession: leftSession, logicalChannelState: leftState)
        let firstReceiver = await AuthenticatedTransportRouteOwner(transport: b, coordinator: rightRoutes, driver: rightDriver, capabilitySession: rightSession, logicalChannelState: rightState)
        await firstSender.setPermitted(true); await firstReceiver.setPermitted(true)
        let firstDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < firstDeadline {
            if await firstSender.logicalChannelCapabilityStatus() == .available(2), await firstReceiver.logicalChannelCapabilityStatus() == .available(2) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await firstSender.logicalChannelCapabilityStatus() == .available(2))
        try #require(await firstReceiver.logicalChannelCapabilityStatus() == .available(2))
        let channel = try await firstSender.openLogicalDataChannel()
        let openDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await leftState.status(channel: channel) != .open, ContinuousClock.now < openDeadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await leftState.status(channel: channel) == .open)
        let target: AuthenticatedTransportRouteOwner
        let receiver: AuthenticatedTransportRouteOwner
        let secondLeft = AsyncStream<BeakrNetEnvelope>.makeStream(), secondRight = AsyncStream<BeakrNetEnvelope>.makeStream()
        if reconcile {
            await firstSender.setPermitted(false); await firstReceiver.setPermitted(false)
            firstLeft.continuation.finish(); firstRight.continuation.finish()
            let nextA = CapabilityTestTransport(inbound: secondLeft.stream, outbound: secondRight.continuation, reconcileGate: gate)
            let nextB = CapabilityTestTransport(inbound: secondRight.stream, outbound: secondLeft.continuation)
            target = await AuthenticatedTransportRouteOwner(transport: nextA, coordinator: leftRoutes, driver: leftDriver, capabilitySession: leftSession, logicalChannelState: leftState)
            receiver = await AuthenticatedTransportRouteOwner(transport: nextB, coordinator: rightRoutes, driver: rightDriver, capabilitySession: rightSession, logicalChannelState: rightState)
            await target.setPermitted(true); await receiver.setPermitted(true)
            let nextDeadline = ContinuousClock.now.advanced(by: .seconds(3))
            while ContinuousClock.now < nextDeadline {
                if await target.logicalChannelCapabilityStatus() == .available(2), await receiver.logicalChannelCapabilityStatus() == .available(2) { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(await target.logicalChannelCapabilityStatus() == .available(2))
            try #require(await receiver.logicalChannelCapabilityStatus() == .available(2))
        } else { target = firstSender; receiver = firstReceiver }
        let result = ChannelControlProbe()
        let pending = Task {
            do {
                if reconcile { try await target.reconcileLogicalDataChannel(channel) }
                else { try await target.closeLogicalDataChannel(channel) }
                await result.record(nil)
            } catch let error as LogicalDataChannelState.Failure { await result.record(error) }
            catch { Issue.record("Unexpected control error: \(error)"); await result.record(nil) }
        }
        let gateDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !(await gate.entered), ContinuousClock.now < gateDeadline { try await Task.sleep(for: .milliseconds(10)) }
        guard await gate.entered else {
            Issue.record("Control send did not reach gate"); await gate.release(); await pending.value
            await target.setPermitted(false); await receiver.setPermitted(false)
            firstLeft.continuation.finish(); firstRight.continuation.finish(); secondLeft.continuation.finish(); secondRight.continuation.finish(); return
        }
        let expiryDeadline = ContinuousClock.now.advanced(by: .seconds(7))
        while !(await result.returned), ContinuousClock.now < expiryDeadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(await result.returned)
        #expect(await result.failure == .submissionUncertain)
        #expect(await leftState.status(channel: channel) == .closedUnconfirmed)
        await gate.release()
        await pending.value
        #expect(await leftState.status(channel: channel) == .closedUnconfirmed)
        let peerDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        let expectedPeerStatus: LogicalDataChannelState.ChannelStatus = reconcile ? .open : .closed
        while await rightState.status(channel: channel) != expectedPeerStatus, ContinuousClock.now < peerDeadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await rightState.status(channel: channel) == expectedPeerStatus)
        await target.setPermitted(false); await receiver.setPermitted(false)
        firstLeft.continuation.finish(); firstRight.continuation.finish(); secondLeft.continuation.finish(); secondRight.continuation.finish()
    }

    @Test("Open deadline runs while admitted transport send is suspended", .timeLimit(.minutes(1)))
    func openDeadlineDuringSend() async throws {
        let network = NetworkID(), sessionID = SessionID(), left = NodeID(), right = NodeID()
        let toLeft = AsyncStream<BeakrNetEnvelope>.makeStream(), toRight = AsyncStream<BeakrNetEnvelope>.makeStream()
        let gate = CapabilitySendGate()
        let a = CapabilityTestTransport(inbound: toLeft.stream, outbound: toRight.continuation, openGate: gate)
        let b = CapabilityTestTransport(inbound: toRight.stream, outbound: toLeft.continuation)
        let leftState = LogicalDataChannelState(networkID: network, localNodeID: left, peerNodeID: right)
        let rightState = LogicalDataChannelState(networkID: network, localNodeID: right, peerNodeID: left)
        await leftState.setGranted(true); await rightState.setGranted(true)
        let leftSession = BeakrNetSession(id: sessionID, networkID: network, localNodeID: left, remoteNodeID: right, state: .active)
        let rightSession = BeakrNetSession(id: sessionID, networkID: network, localNodeID: right, remoteNodeID: left, state: .active)
        let leftRoutes = PeerRouteCoordinator(networkID: network, remoteNodeID: right), rightRoutes = PeerRouteCoordinator(networkID: network, remoteNodeID: left)
        let leftOwner = await AuthenticatedTransportRouteOwner(transport: a, coordinator: leftRoutes,
            driver: SessionDeliveryDriver(session: leftSession, coordinator: leftRoutes), capabilitySession: leftSession, logicalChannelState: leftState)
        let rightOwner = await AuthenticatedTransportRouteOwner(transport: b, coordinator: rightRoutes,
            driver: SessionDeliveryDriver(session: rightSession, coordinator: rightRoutes), capabilitySession: rightSession, logicalChannelState: rightState)
        await leftOwner.setPermitted(true); await rightOwner.setPermitted(true)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < deadline {
            if await leftOwner.logicalChannelCapabilityStatus() == .available(2), await rightOwner.logicalChannelCapabilityStatus() == .available(2) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await leftOwner.logicalChannelCapabilityStatus() == .available(2))
        try #require(await rightOwner.logicalChannelCapabilityStatus() == .available(2))
        let result = ChannelControlProbe()
        let pending = Task {
            do { _ = try await leftOwner.openLogicalDataChannel(); await result.record(nil) }
            catch let error as LogicalDataChannelState.Failure { await result.record(error) }
            catch { Issue.record("Unexpected open error: \(error)"); await result.record(nil) }
        }
        let gateDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !(await gate.entered), ContinuousClock.now < gateDeadline { try await Task.sleep(for: .milliseconds(10)) }
        guard await gate.entered else {
            Issue.record("Open did not reach transport gate"); await gate.release(); await pending.value
            await leftOwner.setPermitted(false); await rightOwner.setPermitted(false)
            toLeft.continuation.finish(); toRight.continuation.finish(); return
        }
        let frames = await a.sent
        let message = try #require(frames.compactMap { try? LogicalDataChannelCodec().decode(envelope: $0).message }.first)
        guard case .open(let channel, _) = message else { Issue.record("Expected open"); await gate.release(); await pending.value; return }
        let expiryDeadline = ContinuousClock.now.advanced(by: .seconds(7))
        while await leftState.status(channel: channel) != .closedUnconfirmed, ContinuousClock.now < expiryDeadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(await leftState.status(channel: channel) == .closedUnconfirmed)
        while !(await result.returned), ContinuousClock.now < expiryDeadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(await result.returned)
        #expect(await result.failure == .submissionUncertain)
        await gate.release()
        await pending.value
        #expect(await leftState.status(channel: channel) == .closedUnconfirmed)
        await leftOwner.setPermitted(false); await rightOwner.setPermitted(false)
        toLeft.continuation.finish(); toRight.continuation.finish()
    }

    @Test("An admitted outbound Data send can finish after sender withdrawal and stop")
    func admittedSendAfterWithdrawal() async throws {
        let network = NetworkID(), sessionID = SessionID(), left = NodeID(), right = NodeID()
        let toLeft = AsyncStream<BeakrNetEnvelope>.makeStream(), toRight = AsyncStream<BeakrNetEnvelope>.makeStream()
        let gate = CapabilitySendGate()
        let a = CapabilityTestTransport(inbound: toLeft.stream, outbound: toRight.continuation, dataGate: gate)
        let b = CapabilityTestTransport(inbound: toRight.stream, outbound: toLeft.continuation)
        let leftState = LogicalDataChannelState(networkID: network, localNodeID: left, peerNodeID: right)
        let rightState = LogicalDataChannelState(networkID: network, localNodeID: right, peerNodeID: left)
        await leftState.setGranted(true); await rightState.setGranted(true)
        let leftSession = BeakrNetSession(id: sessionID, networkID: network, localNodeID: left, remoteNodeID: right, state: .active)
        let rightSession = BeakrNetSession(id: sessionID, networkID: network, localNodeID: right, remoteNodeID: left, state: .active)
        let leftRoutes = PeerRouteCoordinator(networkID: network, remoteNodeID: right), rightRoutes = PeerRouteCoordinator(networkID: network, remoteNodeID: left)
        let leftOwner = await AuthenticatedTransportRouteOwner(transport: a, coordinator: leftRoutes,
            driver: SessionDeliveryDriver(session: leftSession, coordinator: leftRoutes), capabilitySession: leftSession, logicalChannelState: leftState)
        let rightOwner = await AuthenticatedTransportRouteOwner(transport: b, coordinator: rightRoutes,
            driver: SessionDeliveryDriver(session: rightSession, coordinator: rightRoutes), capabilitySession: rightSession, logicalChannelState: rightState)
        await leftOwner.setPermitted(true); await rightOwner.setPermitted(true)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < deadline {
            if await leftOwner.logicalChannelCapabilityStatus() == .available(2), await rightOwner.logicalChannelCapabilityStatus() == .available(2) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await leftOwner.logicalChannelCapabilityStatus() == .available(2))
        try #require(await rightOwner.logicalChannelCapabilityStatus() == .available(2))
        let channel = try await leftOwner.openLogicalDataChannel()
        let openDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await leftState.status(channel: channel) != .open, ContinuousClock.now < openDeadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await leftState.status(channel: channel) == .open)
        let send = Task { try await leftOwner.sendLogicalData(Data("admitted".utf8), channel: channel) }
        let gateDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !(await gate.entered), ContinuousClock.now < gateDeadline { try await Task.sleep(for: .milliseconds(10)) }
        guard await gate.entered else {
            Issue.record("Send did not reach transport gate"); await gate.release(); _ = try? await send.value
            await leftOwner.setPermitted(false); await rightOwner.setPermitted(false)
            toLeft.continuation.finish(); toRight.continuation.finish(); return
        }
        await leftState.setGranted(false)
        await leftOwner.setPermitted(false)
        #expect(await leftState.status(channel: channel) == .closedUnconfirmed)
        await gate.release()
        try await send.value
        let receiveDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await rightState.committedData().isEmpty, ContinuousClock.now < receiveDeadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await rightState.committedData().map(\.body) == [Data("admitted".utf8)])
        await #expect(throws: LogicalDataChannelState.Failure.unavailable) { try await leftOwner.sendLogicalData(Data(), channel: channel) }
        await rightOwner.setPermitted(false)
        toLeft.continuation.finish(); toRight.continuation.finish()
    }

    @Test("Retirement fences a route callback paused after channel commitment")
    func retirementDuringChannelDrain() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = NetworkID(), sessionID = SessionID(), left = NodeID(), right = NodeID(), profile = NetworkProfileID()
        let context = ContextRecord(displayName: "Receiver", knownNetworkIDs: [network], attachedProfileIDs: [profile])
        let url = root.appendingPathComponent("records.json")
        let leftState = LogicalDataChannelState(networkID: network, localNodeID: left, peerNodeID: right)
        let rightState = LogicalDataChannelState(networkID: network, localNodeID: right, peerNodeID: left)
        await leftState.setGranted(true); await rightState.setGranted(true)
        let store = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile, networkID: network)
        let gate = CapabilitySendGate(), probe = ChannelDrainProbe()
        let writer = LogicalChannelStoreWriter(state: rightState, store: store, afterSnapshot: { await gate.wait() })
        let toLeft = AsyncStream<BeakrNetEnvelope>.makeStream(), toRight = AsyncStream<BeakrNetEnvelope>.makeStream()
        let a = CapabilityTestTransport(inbound: toLeft.stream, outbound: toRight.continuation)
        let b = CapabilityTestTransport(inbound: toRight.stream, outbound: toLeft.continuation)
        let leftSession = BeakrNetSession(id: sessionID, networkID: network, localNodeID: left, remoteNodeID: right, state: .active)
        let rightSession = BeakrNetSession(id: sessionID, networkID: network, localNodeID: right, remoteNodeID: left, state: .active)
        let leftRoutes = PeerRouteCoordinator(networkID: network, remoteNodeID: right), rightRoutes = PeerRouteCoordinator(networkID: network, remoteNodeID: left)
        let leftOwner = await AuthenticatedTransportRouteOwner(transport: a, coordinator: leftRoutes,
            driver: SessionDeliveryDriver(session: leftSession, coordinator: leftRoutes), capabilitySession: leftSession, logicalChannelState: leftState)
        let rightOwner = await AuthenticatedTransportRouteOwner(transport: b, coordinator: rightRoutes,
            driver: SessionDeliveryDriver(session: rightSession, coordinator: rightRoutes), capabilitySession: rightSession, logicalChannelState: rightState,
            logicalChannelDataSink: { _, _ in await probe.record(await writer.drain()) })
        await leftOwner.setPermitted(true); await rightOwner.setPermitted(true)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < deadline {
            if await leftOwner.logicalChannelCapabilityStatus() == .available(2), await rightOwner.logicalChannelCapabilityStatus() == .available(2) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await leftOwner.logicalChannelCapabilityStatus() == .available(2))
        try #require(await rightOwner.logicalChannelCapabilityStatus() == .available(2))
        let channel = try await leftOwner.openLogicalDataChannel()
        let openDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await leftState.status(channel: channel) != .open, ContinuousClock.now < openDeadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await leftState.status(channel: channel) == .open)
        try await leftOwner.sendLogicalData(Data("committed".utf8), channel: channel)
        let gateDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !(await gate.entered), ContinuousClock.now < gateDeadline { try await Task.sleep(for: .milliseconds(10)) }
        guard await gate.entered else {
            Issue.record("Drain did not reach gate"); await gate.release()
            await leftOwner.setPermitted(false); await rightOwner.setPermitted(false)
            toLeft.continuation.finish(); toRight.continuation.finish(); return
        }
        #expect(await rightState.committedData().map(\.body) == [Data("committed".utf8)])
        await rightState.setGranted(false)
        await rightOwner.setPermitted(false)
        await writer.retire()
        let reopened = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile, networkID: network)
        await gate.release()
        let resultDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await probe.result == nil, ContinuousClock.now < resultDeadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await probe.result == .retired)
        #expect(try await reopened.snapshot().isEmpty)
        #expect(await rightState.committedData().map(\.body) == [Data("committed".utf8)])
        let recovery = LogicalChannelStoreWriter(state: rightState, store: reopened)
        #expect(await recovery.drain() == .saved(1))
        #expect(try await reopened.snapshot().map(\.body) == [Data("committed".utf8)])
        #expect(await rightState.committedData().isEmpty)
        await recovery.retire(); await leftOwner.setPermitted(false)
        toLeft.continuation.finish(); toRight.continuation.finish()
    }

    @Test("Registry provisions require the matching peer and persist two channels", arguments: [false, true])
    func registryProvision(wrongPeer: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = NetworkID(), sessionID = SessionID(), left = NodeID(), right = NodeID()
        let leftProfile = NetworkProfileID(), rightProfile = NetworkProfileID()
        let leftContext = ContextRecord(displayName: "Left", knownNetworkIDs: [network], attachedProfileIDs: [leftProfile])
        let rightContext = ContextRecord(displayName: "Right", knownNetworkIDs: [network], attachedProfileIDs: [rightProfile])
        let leftState = LogicalDataChannelState(networkID: network, localNodeID: left, peerNodeID: right)
        let rightState = LogicalDataChannelState(networkID: network, localNodeID: right, peerNodeID: wrongPeer ? NodeID() : left)
        let leftStore = try ContextChannelStore.open(fileURL: root.appendingPathComponent("left.json"), context: leftContext, profileID: leftProfile, networkID: network)
        let rightStore = try ContextChannelStore.open(fileURL: root.appendingPathComponent("right.json"), context: rightContext, profileID: rightProfile, networkID: network)
        let leftWriter = LogicalChannelStoreWriter(state: leftState, store: leftStore)
        let rightWriter = LogicalChannelStoreWriter(state: rightState, store: rightStore)
        await rightState.setGranted(true)
        let revocations = RevocationSnapshotDistributor(verifier: { _, _ in })
        _ = try await revocations.publish(CredentialRevocationSnapshot(claims: CredentialRevocationClaims(
            issuerID: AuthorityID(rawValue: UUID()), generatedAtMilliseconds: 1_000_000, revocations: []), issuerSignature: Data([1])))
        let policyA = ProfileRoutePolicyController(), policyB = ProfileRoutePolicyController()
        await policyA.setAllRoutesPermitted(true); await policyA.setLANPermitted(true)
        await policyB.setAllRoutesPermitted(true); await policyB.setLANPermitted(true)
        let leftRegistry = ProfileConnectionRegistry(networkID: network, localNodeID: left, revocations: revocations, routePolicy: policyA,
            logicalChannelProvision: LogicalChannelRouteProvision(writer: leftWriter))
        let rightRegistry = ProfileConnectionRegistry(networkID: network, localNodeID: right, revocations: revocations, routePolicy: policyB,
            logicalChannelProvision: LogicalChannelRouteProvision(writer: rightWriter))
        let toLeft = AsyncStream<BeakrNetEnvelope>.makeStream(), toRight = AsyncStream<BeakrNetEnvelope>.makeStream()
        let a = CapabilityTestTransport(inbound: toLeft.stream, outbound: toRight.continuation)
        let b = CapabilityTestTransport(inbound: toRight.stream, outbound: toLeft.continuation)
        let connectionA = try await leftRegistry.admit(transport: a, remoteNodeID: right, sessionID: sessionID)
        let connectionB = try await rightRegistry.admit(transport: b, remoteNodeID: left, sessionID: sessionID)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < deadline {
            if await connectionA.routeOwner.logicalChannelCapabilityStatus() == .available(2),
               await connectionB.routeOwner.logicalChannelCapabilityStatus() == .available(2) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await connectionA.routeOwner.logicalChannelCapabilityStatus() == .available(2))
        try #require(await connectionB.routeOwner.logicalChannelCapabilityStatus() == .available(2))
        let selected = try #require(await leftRegistry.logicalChannelRoute(for: right))
        #expect(selected === connectionA.routeOwner)
        #expect(await leftRegistry.logicalChannelRoute(for: NodeID()) == nil)
        if wrongPeer {
            #expect(await rightRegistry.logicalChannelRoute(for: left) == nil)
            await #expect(throws: LogicalDataChannelState.Failure.unavailable) { try await connectionB.routeOwner.openLogicalDataChannel() }
            await leftRegistry.remove(transport: a); await rightRegistry.remove(transport: b)
            await leftWriter.retire(); await rightWriter.retire()
            return
        }
        let extraInput = AsyncStream<BeakrNetEnvelope>.makeStream(), extraOutput = AsyncStream<BeakrNetEnvelope>.makeStream()
        let extra = CapabilityTestTransport(inbound: extraInput.stream, outbound: extraOutput.continuation)
        _ = try await leftRegistry.admit(transport: extra, remoteNodeID: right, sessionID: sessionID)
        #expect(await leftRegistry.logicalChannelRoute(for: right) == nil)
        await leftRegistry.remove(transport: extra)
        extraInput.continuation.finish(); extraOutput.continuation.finish()
        #expect(await leftRegistry.logicalChannelRoute(for: right) === selected)
        await #expect(throws: LogicalDataChannelState.Failure.unauthorized) { try await connectionA.routeOwner.openLogicalDataChannel() }
        await leftState.setGranted(true)
        let first = try await selected.openLogicalDataChannel(), second = try await selected.openLogicalDataChannel()
        let openDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < openDeadline {
            if await leftState.status(channel: first) == .open, await leftState.status(channel: second) == .open { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await leftState.status(channel: first) == .open)
        try #require(await leftState.status(channel: second) == .open)
        try await connectionA.routeOwner.sendLogicalData(Data("one".utf8), channel: first)
        try await connectionA.routeOwner.sendLogicalData(Data("two".utf8), channel: second)
        let saveDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while try await rightStore.snapshot().count < 2, ContinuousClock.now < saveDeadline { try await Task.sleep(for: .milliseconds(10)) }
        let stored = try await rightStore.snapshot()
        #expect(Set(stored.map(\.channelID)) == Set([first, second]))
        #expect(Set(stored.map(\.body)) == Set([Data("one".utf8), Data("two".utf8)]))
        #expect(stored.allSatisfy { $0.networkID == network && $0.sourceNodeID == left })
        await leftRegistry.remove(transport: a); await rightRegistry.remove(transport: b)
        #expect(await leftRegistry.logicalChannelRoute(for: right) == nil)
        await #expect(throws: LogicalDataChannelState.Failure.unavailable) { try await selected.openLogicalDataChannel() }
        await leftWriter.retire(); await rightWriter.retire()
        let reopened = try ContextChannelStore.open(fileURL: root.appendingPathComponent("right.json"), context: rightContext, profileID: rightProfile, networkID: network)
        #expect(try await reopened.snapshot().count == 2)
        await reopened.retire()
    }
    @Test("Committed delivery survives grant withdrawal and route stop while callback waits")
    func committedDeliveryDuringShutdown() async throws {
        let network = NetworkID(), id = SessionID(), left = NodeID(), right = NodeID()
        let toLeft = AsyncStream<BeakrNetEnvelope>.makeStream(), toRight = AsyncStream<BeakrNetEnvelope>.makeStream()
        let a = CapabilityTestTransport(inbound: toLeft.stream, outbound: toRight.continuation)
        let b = CapabilityTestTransport(inbound: toRight.stream, outbound: toLeft.continuation)
        let sa = BeakrNetSession(id: id, networkID: network, localNodeID: left, remoteNodeID: right, state: .active)
        let sb = BeakrNetSession(id: id, networkID: network, localNodeID: right, remoteNodeID: left, state: .active)
        let ra = PeerRouteCoordinator(networkID: network, remoteNodeID: right), rb = PeerRouteCoordinator(networkID: network, remoteNodeID: left)
        let ca = LogicalDataChannelState(networkID: network, localNodeID: left, peerNodeID: right)
        let cb = LogicalDataChannelState(networkID: network, localNodeID: right, peerNodeID: left)
        await ca.setGranted(true); await cb.setGranted(true)
        let gate = CapabilitySendGate(), delivered = LogicalChannelDataProbe()
        let oa = await AuthenticatedTransportRouteOwner(transport: a, coordinator: ra,
            driver: SessionDeliveryDriver(session: sa, coordinator: ra), capabilitySession: sa, logicalChannelState: ca)
        let ob = await AuthenticatedTransportRouteOwner(transport: b, coordinator: rb,
            driver: SessionDeliveryDriver(session: sb, coordinator: rb), capabilitySession: sb, logicalChannelState: cb,
            logicalChannelDataSink: { channel, body in await gate.wait(); await delivered.receive(channel, body) })
        await oa.setPermitted(true); await ob.setPermitted(true)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while ContinuousClock.now < deadline {
            if await oa.logicalChannelCapabilityStatus() == .available(2), await ob.logicalChannelCapabilityStatus() == .available(2) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await oa.logicalChannelCapabilityStatus() == .available(2))
        try #require(await ob.logicalChannelCapabilityStatus() == .available(2))
        let channel = try await oa.openLogicalDataChannel()
        let openDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await ca.status(channel: channel) != .open, ContinuousClock.now < openDeadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await ca.status(channel: channel) == .open)
        try await oa.sendLogicalData(Data("committed".utf8), channel: channel)
        let gateDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !(await gate.entered), ContinuousClock.now < gateDeadline { try await Task.sleep(for: .milliseconds(10)) }
        guard await gate.entered else {
            Issue.record("Data callback did not reach the gate")
            await gate.release(); await oa.setPermitted(false); await ob.setPermitted(false)
            toLeft.continuation.finish(); toRight.continuation.finish(); return
        }
        #expect(await cb.committedData().map(\.body) == [Data("committed".utf8)])
        await cb.setGranted(false)
        await ob.setPermitted(false)
        #expect(await cb.committedData().map(\.body) == [Data("committed".utf8)])
        await gate.release()
        let deliveryDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await delivered.values[channel] == nil, ContinuousClock.now < deliveryDeadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await delivered.values[channel] == [Data("committed".utf8)])
        await oa.setPermitted(false)
        toLeft.continuation.finish(); toRight.continuation.finish()
    }

    @Test("A version-1-only peer does not negotiate the connection-bound channel protocol")
    func oldCapabilityVersion() async throws {
        let network = NetworkID(), id = SessionID(), local = NodeID(), remote = NodeID()
        let inbound = AsyncStream<BeakrNetEnvelope>.makeStream(), outbound = AsyncStream<BeakrNetEnvelope>.makeStream()
        let transport = CapabilityTestTransport(inbound: inbound.stream, outbound: outbound.continuation)
        let session = BeakrNetSession(id: id, networkID: network, localNodeID: local, remoteNodeID: remote, state: .active)
        let routes = PeerRouteCoordinator(networkID: network, remoteNodeID: remote)
        let owner = await AuthenticatedTransportRouteOwner(transport: transport, coordinator: routes,
            driver: SessionDeliveryDriver(session: session, coordinator: routes), capabilitySession: session)
        await owner.setPermitted(true)
        let payload = try LogicalChannelCapabilityCodec().encode(.offer(nonce: UUID(), versions: [1]))
        inbound.continuation.yield(BeakrNetEnvelope(networkID: network, sessionID: id, sourceNodeID: remote,
            destinationNodeID: local, sequenceNumber: 1, channel: .data, deliveryPolicy: DeliveryPolicy(durability: .ephemeral),
            payloadType: LogicalChannelCapabilityCodec.payloadType, payload: payload))
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await owner.logicalChannelCapabilityStatus() == .negotiating, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await owner.logicalChannelCapabilityStatus() == .unavailable)
        await owner.setPermitted(false)
        inbound.continuation.finish(); outbound.continuation.finish()
    }

    @Test("Two explicitly granted channels use the authenticated route dispatch")
    func twoLogicalChannels() async throws {
        let network = NetworkID(), id = SessionID(), left = NodeID(), right = NodeID()
        let toLeft = AsyncStream<BeakrNetEnvelope>.makeStream(), toRight = AsyncStream<BeakrNetEnvelope>.makeStream()
        let a = CapabilityTestTransport(inbound: toLeft.stream, outbound: toRight.continuation)
        let b = CapabilityTestTransport(inbound: toRight.stream, outbound: toLeft.continuation)
        let sa = BeakrNetSession(id: id, networkID: network, localNodeID: left, remoteNodeID: right, state: .active)
        let sb = BeakrNetSession(id: id, networkID: network, localNodeID: right, remoteNodeID: left, state: .active)
        let ra = PeerRouteCoordinator(networkID: network, remoteNodeID: right), rb = PeerRouteCoordinator(networkID: network, remoteNodeID: left)
        let ca = LogicalDataChannelState(networkID: network, localNodeID: left, peerNodeID: right)
        let cb = LogicalDataChannelState(networkID: network, localNodeID: right, peerNodeID: left)
        await ca.setGranted(true); await cb.setGranted(true)
        let received = LogicalChannelDataProbe()
        let oa = await AuthenticatedTransportRouteOwner(transport: a, coordinator: ra,
            driver: SessionDeliveryDriver(session: sa, coordinator: ra), capabilitySession: sa, logicalChannelState: ca)
        let ob = await AuthenticatedTransportRouteOwner(transport: b, coordinator: rb,
            driver: SessionDeliveryDriver(session: sb, coordinator: rb), capabilitySession: sb, logicalChannelState: cb,
            logicalChannelDataSink: { await received.receive($0, $1) })
        await oa.setPermitted(true); await ob.setPermitted(true)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while ContinuousClock.now < deadline {
            let leftStatus = await oa.logicalChannelCapabilityStatus(), rightStatus = await ob.logicalChannelCapabilityStatus()
            if leftStatus == .available(2), rightStatus == .available(2) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await oa.logicalChannelCapabilityStatus() == .available(2))
        try #require(await ob.logicalChannelCapabilityStatus() == .available(2))
        let first = try await oa.openLogicalDataChannel(), second = try await oa.openLogicalDataChannel()
        let openDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while ContinuousClock.now < openDeadline {
            if await ca.status(channel: first) == .open, await ca.status(channel: second) == .open { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await ca.status(channel: first) == .open)
        try #require(await ca.status(channel: second) == .open)
        try await oa.sendLogicalData(Data("first".utf8), channel: first)
        try await oa.sendLogicalData(Data("second".utf8), channel: second)
        let dataDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await received.values.count < 2, ContinuousClock.now < dataDeadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await received.values[first] == [Data("first".utf8)])
        #expect(await received.values[second] == [Data("second".utf8)])
        let previousFrames = await a.sent
        let oldChannelEnvelope = try #require(previousFrames.first { $0.payloadType == LogicalDataChannelCodec.payloadType })
        let oldBinding = try LogicalDataChannelCodec().decode(envelope: oldChannelEnvelope).binding
        try await oa.closeLogicalDataChannel(first)
        let closeDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await ca.status(channel: first) != .closed, ContinuousClock.now < closeDeadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await ca.status(channel: first) == .closed)
        #expect(await cb.status(channel: first) == .closed)
        #expect(await ca.status(channel: second) == .open)
        await oa.setPermitted(false); await ob.setPermitted(false)
        toLeft.continuation.finish(); toRight.continuation.finish()
        #expect(await ca.status(channel: second) == .suspended)
        #expect(await cb.status(channel: second) == .suspended)
        let nextLeft = AsyncStream<BeakrNetEnvelope>.makeStream(), nextRight = AsyncStream<BeakrNetEnvelope>.makeStream()
        let nextA = CapabilityTestTransport(inbound: nextLeft.stream, outbound: nextRight.continuation)
        let nextB = CapabilityTestTransport(inbound: nextRight.stream, outbound: nextLeft.continuation)
        let nextOwnerA = await AuthenticatedTransportRouteOwner(transport: nextA, coordinator: ra,
            driver: SessionDeliveryDriver(session: sa, coordinator: ra), capabilitySession: sa, logicalChannelState: ca)
        let nextOwnerB = await AuthenticatedTransportRouteOwner(transport: nextB, coordinator: rb,
            driver: SessionDeliveryDriver(session: sb, coordinator: rb), capabilitySession: sb, logicalChannelState: cb,
            logicalChannelDataSink: { await received.receive($0, $1) })
        await nextOwnerA.setPermitted(true); await nextOwnerB.setPermitted(true)
        let reconnectDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while ContinuousClock.now < reconnectDeadline {
            if await nextOwnerA.logicalChannelCapabilityStatus() == .available(2),
               await nextOwnerB.logicalChannelCapabilityStatus() == .available(2) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await nextOwnerA.logicalChannelCapabilityStatus() == .available(2))
        try #require(await nextOwnerB.logicalChannelCapabilityStatus() == .available(2))
        try await nextOwnerA.reconcileLogicalDataChannel(second)
        let reconciliationDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await ca.status(channel: second) != .open, ContinuousClock.now < reconciliationDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await ca.status(channel: second) == .open)
        #expect(await cb.status(channel: second) == .open)
        let staleChannel = UUID()
        let staleOpen = try LogicalDataChannelCodec().encode(.open(channel: staleChannel, request: UUID()), binding: oldBinding)
        let staleData = try LogicalDataChannelCodec().encode(.data(channel: second, message: UUID(), body: Data("stale".utf8)), binding: oldBinding)
        for payload in [staleOpen, staleData] {
            try await nextA.send(BeakrNetEnvelope(networkID: network, sessionID: id, sourceNodeID: left,
                destinationNodeID: right, sequenceNumber: 0, channel: .data,
                deliveryPolicy: DeliveryPolicy(durability: .ephemeral), payloadType: LogicalDataChannelCodec.payloadType, payload: payload))
        }
        try await nextOwnerA.sendLogicalData(Data("reconnected".utf8), channel: second)
        let finalDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await received.values[second]?.count != 2, ContinuousClock.now < finalDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await received.values[second] == [Data("second".utf8), Data("reconnected".utf8)])
        #expect(await cb.status(channel: staleChannel) == nil)
        await nextOwnerA.setPermitted(false); await nextOwnerB.setPermitted(false)
        nextLeft.continuation.finish(); nextRight.continuation.finish()
        let restartedA = LogicalDataChannelState(networkID: network, localNodeID: left, peerNodeID: right)
        let restartedB = LogicalDataChannelState(networkID: network, localNodeID: right, peerNodeID: left)
        await restartedA.setGranted(true); await restartedB.setGranted(true)
        let restartLeft = AsyncStream<BeakrNetEnvelope>.makeStream(), restartRight = AsyncStream<BeakrNetEnvelope>.makeStream()
        let restartTransportA = CapabilityTestTransport(inbound: restartLeft.stream, outbound: restartRight.continuation)
        let restartTransportB = CapabilityTestTransport(inbound: restartRight.stream, outbound: restartLeft.continuation)
        let restartOwnerA = await AuthenticatedTransportRouteOwner(transport: restartTransportA, coordinator: ra,
            driver: SessionDeliveryDriver(session: sa, coordinator: ra), capabilitySession: sa, logicalChannelState: restartedA)
        let restartOwnerB = await AuthenticatedTransportRouteOwner(transport: restartTransportB, coordinator: rb,
            driver: SessionDeliveryDriver(session: sb, coordinator: rb), capabilitySession: sb, logicalChannelState: restartedB)
        await restartOwnerA.setPermitted(true); await restartOwnerB.setPermitted(true)
        let restartDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while ContinuousClock.now < restartDeadline {
            if await restartOwnerA.logicalChannelCapabilityStatus() == .available(2),
               await restartOwnerB.logicalChannelCapabilityStatus() == .available(2) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await restartOwnerA.logicalChannelCapabilityStatus() == .available(2))
        try #require(await restartOwnerB.logicalChannelCapabilityStatus() == .available(2))
        try await restartTransportA.send(BeakrNetEnvelope(networkID: network, sessionID: id, sourceNodeID: left,
            destinationNodeID: right, sequenceNumber: 0, channel: .data,
            deliveryPolicy: DeliveryPolicy(durability: .ephemeral), payloadType: LogicalDataChannelCodec.payloadType, payload: staleOpen))
        let fresh = try await restartOwnerA.openLogicalDataChannel()
        let freshDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await restartedA.status(channel: fresh) != .open, ContinuousClock.now < freshDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await restartedA.status(channel: fresh) == .open)
        #expect(await restartedB.status(channel: staleChannel) == nil)
        await restartOwnerA.setPermitted(false); await restartOwnerB.setPermitted(false)
        restartLeft.continuation.finish(); restartRight.continuation.finish()
    }

    @Test("Retired route stays inactive when an in-flight confirmation completes")
    func interruptedConfirmation() async throws {
        let network = NetworkID(), id = SessionID(), left = NodeID(), right = NodeID()
        let toLeft = AsyncStream<BeakrNetEnvelope>.makeStream(), toRight = AsyncStream<BeakrNetEnvelope>.makeStream()
        let gate = CapabilitySendGate()
        let a = CapabilityTestTransport(inbound: toLeft.stream, outbound: toRight.continuation, confirmationGate: gate)
        let b = CapabilityTestTransport(inbound: toRight.stream, outbound: toLeft.continuation)
        let sa = BeakrNetSession(id: id, networkID: network, localNodeID: left, remoteNodeID: right, state: .active)
        let sb = BeakrNetSession(id: id, networkID: network, localNodeID: right, remoteNodeID: left, state: .active)
        let ra = PeerRouteCoordinator(networkID: network, remoteNodeID: right), rb = PeerRouteCoordinator(networkID: network, remoteNodeID: left)
        let oa = await AuthenticatedTransportRouteOwner(transport: a, coordinator: ra, driver: SessionDeliveryDriver(session: sa, coordinator: ra), capabilitySession: sa)
        let ob = await AuthenticatedTransportRouteOwner(transport: b, coordinator: rb, driver: SessionDeliveryDriver(session: sb, coordinator: rb), capabilitySession: sb)
        await oa.setPermitted(true); await ob.setPermitted(true)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !(await gate.entered), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        guard await gate.entered else {
            Issue.record("Confirmation did not reach the gate")
            await gate.release(); await oa.setPermitted(false); await ob.setPermitted(false)
            toLeft.continuation.finish(); toRight.continuation.finish()
            return
        }
        await oa.setPermitted(false)
        #expect(await oa.logicalChannelCapabilityStatus() == .inactive)
        let replacementInput = AsyncStream<BeakrNetEnvelope>.makeStream()
        let replacementOutput = AsyncStream<BeakrNetEnvelope>.makeStream()
        let replacement = CapabilityTestTransport(inbound: replacementInput.stream, outbound: replacementOutput.continuation)
        let replacementOwner = await AuthenticatedTransportRouteOwner(transport: replacement, coordinator: ra,
            driver: SessionDeliveryDriver(session: sa, coordinator: ra), capabilitySession: sa)
        await replacementOwner.setPermitted(true)
        await gate.release()
        try await Task.sleep(for: .milliseconds(50))
        #expect(await oa.logicalChannelCapabilityStatus() == .inactive)
        #expect(await replacementOwner.logicalChannelCapabilityStatus() == .negotiating)
        await replacementOwner.setPermitted(false)
        await ob.setPermitted(false)
        toLeft.continuation.finish(); toRight.continuation.finish()
        replacementInput.continuation.finish(); replacementOutput.continuation.finish()
    }

    @Test("Two routes negotiate independently and closing a route clears capability")
    func twoPeers() async throws {
        let network = NetworkID(), id = SessionID(), left = NodeID(), right = NodeID()
        let toLeft = AsyncStream<BeakrNetEnvelope>.makeStream(), toRight = AsyncStream<BeakrNetEnvelope>.makeStream()
        let leftTransport = CapabilityTestTransport(inbound: toLeft.stream, outbound: toRight.continuation)
        let rightTransport = CapabilityTestTransport(inbound: toRight.stream, outbound: toLeft.continuation)
        let leftSession = BeakrNetSession(id: id, networkID: network, localNodeID: left, remoteNodeID: right, state: .active)
        let rightSession = BeakrNetSession(id: id, networkID: network, localNodeID: right, remoteNodeID: left, state: .active)
        let leftRoutes = PeerRouteCoordinator(networkID: network, remoteNodeID: right)
        let rightRoutes = PeerRouteCoordinator(networkID: network, remoteNodeID: left)
        let inbox = CapabilityInboxProbe()
        let leftOwner = await AuthenticatedTransportRouteOwner(transport: leftTransport, coordinator: leftRoutes,
            driver: SessionDeliveryDriver(session: leftSession, coordinator: leftRoutes), capabilitySession: leftSession)
        let rightOwner = await AuthenticatedTransportRouteOwner(transport: rightTransport, coordinator: rightRoutes,
            driver: SessionDeliveryDriver(session: rightSession, coordinator: rightRoutes),
            incomingEnvelopeSink: { await inbox.record($0) }, capabilitySession: rightSession)
        await leftOwner.setPermitted(true)
        await rightOwner.setPermitted(true)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while ContinuousClock.now < deadline {
            let a = await leftOwner.logicalChannelCapabilityStatus(), b = await rightOwner.logicalChannelCapabilityStatus()
            if a == .available(2), b == .available(2) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await leftOwner.logicalChannelCapabilityStatus() == .available(2))
        #expect(await rightOwner.logicalChannelCapabilityStatus() == .available(2))
        let ordinary = BeakrNetEnvelope(networkID: network, sessionID: id, sourceNodeID: left, destinationNodeID: right,
            sequenceNumber: 1, payloadType: "example.message", payload: Data("ordinary".utf8))
        try await leftTransport.send(ordinary)
        let deliveryDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await inbox.ids.isEmpty, ContinuousClock.now < deliveryDeadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await inbox.ids == [ordinary.messageID])
        await leftOwner.setPermitted(false)
        #expect(await leftOwner.logicalChannelCapabilityStatus() == .inactive)
        await rightOwner.setPermitted(false)
        toLeft.continuation.finish(); toRight.continuation.finish()
    }

    @Test("Dropped confirmation does not enable its recipient")
    func lostConfirmation() async throws {
        let network = NetworkID(), id = SessionID(), left = NodeID(), right = NodeID()
        let toLeft = AsyncStream<BeakrNetEnvelope>.makeStream(), toRight = AsyncStream<BeakrNetEnvelope>.makeStream()
        let a = CapabilityTestTransport(inbound: toLeft.stream, outbound: toRight.continuation, dropConfirmations: true)
        let b = CapabilityTestTransport(inbound: toRight.stream, outbound: toLeft.continuation)
        let sa = BeakrNetSession(id: id, networkID: network, localNodeID: left, remoteNodeID: right, state: .active)
        let sb = BeakrNetSession(id: id, networkID: network, localNodeID: right, remoteNodeID: left, state: .active)
        let ra = PeerRouteCoordinator(networkID: network, remoteNodeID: right), rb = PeerRouteCoordinator(networkID: network, remoteNodeID: left)
        let oa = await AuthenticatedTransportRouteOwner(transport: a, coordinator: ra, driver: SessionDeliveryDriver(session: sa, coordinator: ra), capabilitySession: sa)
        let ob = await AuthenticatedTransportRouteOwner(transport: b, coordinator: rb, driver: SessionDeliveryDriver(session: sb, coordinator: rb), capabilitySession: sb)
        await oa.setPermitted(true); await ob.setPermitted(true)
        try await Task.sleep(for: .milliseconds(200))
        #expect(await ob.logicalChannelCapabilityStatus() == .negotiating)
        #expect(await oa.logicalChannelCapabilityStatus() == .available(2))
        try await Task.sleep(for: .seconds(5))
        #expect(await ob.logicalChannelCapabilityStatus() == .unavailable)
        await oa.setPermitted(false); await ob.setPermitted(false)
        toLeft.continuation.finish(); toRight.continuation.finish()
    }

    @Test("Silent peer times out; a replacement rejects a stale confirmation")
    func silentPeerAndReplacement() async throws {
        let network = NetworkID(), id = SessionID(), local = NodeID(), remote = NodeID()
        let inbound = AsyncStream<BeakrNetEnvelope>.makeStream(), outbound = AsyncStream<BeakrNetEnvelope>.makeStream()
        let transport = CapabilityTestTransport(inbound: inbound.stream, outbound: outbound.continuation)
        let session = BeakrNetSession(id: id, networkID: network, localNodeID: local, remoteNodeID: remote, state: .active)
        let routes = PeerRouteCoordinator(networkID: network, remoteNodeID: remote)
        let owner = await AuthenticatedTransportRouteOwner(transport: transport, coordinator: routes,
            driver: SessionDeliveryDriver(session: session, coordinator: routes), capabilitySession: session)
        await owner.setPermitted(true)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await transport.sent.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let oldEnvelope = try #require(await transport.sent.first)
        guard case .offer(let oldNonce, _) = try LogicalChannelCapabilityCodec().decode(envelope: oldEnvelope) else {
            Issue.record("Expected initial offer"); return
        }
        try await Task.sleep(for: .seconds(5))
        #expect(await owner.logicalChannelCapabilityStatus() == .unavailable)
        await owner.setPermitted(false)
        let replacementInbound = AsyncStream<BeakrNetEnvelope>.makeStream()
        let replacementOutbound = AsyncStream<BeakrNetEnvelope>.makeStream()
        let replacement = CapabilityTestTransport(inbound: replacementInbound.stream, outbound: replacementOutbound.continuation)
        let replacementOwner = await AuthenticatedTransportRouteOwner(transport: replacement, coordinator: routes,
            driver: SessionDeliveryDriver(session: session, coordinator: routes), capabilitySession: session)
        await replacementOwner.setPermitted(true)
        let nextDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await replacement.sent.isEmpty, ContinuousClock.now < nextDeadline { try await Task.sleep(for: .milliseconds(10)) }
        let newEnvelope = try #require(await replacement.sent.first)
        guard case .offer(let newNonce, _) = try LogicalChannelCapabilityCodec().decode(envelope: newEnvelope) else {
            Issue.record("Expected replacement offer"); return
        }
        #expect(oldNonce != newNonce)
        let peerNonce = UUID()
        let stale = LogicalChannelCapabilityMessage.confirmation(senderNonce: peerNonce, receiverNonce: oldNonce, version: 2)
        let codec = LogicalChannelCapabilityCodec()
        replacementInbound.continuation.yield(BeakrNetEnvelope(networkID: network, sessionID: id, sourceNodeID: remote,
            destinationNodeID: local, sequenceNumber: 1, channel: .data, deliveryPolicy: DeliveryPolicy(durability: .ephemeral),
            payloadType: LogicalChannelCapabilityCodec.payloadType, payload: try codec.encode(stale)))
        try await Task.sleep(for: .milliseconds(50))
        #expect(await replacementOwner.logicalChannelCapabilityStatus() == .negotiating)
        await replacementOwner.setPermitted(false)
        inbound.continuation.finish(); outbound.continuation.finish()
        replacementInbound.continuation.finish(); replacementOutbound.continuation.finish()
    }
}
