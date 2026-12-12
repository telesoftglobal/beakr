#if os(macOS) && canImport(Network)
import Foundation
import Network
import Testing
import BeakrNetAuthority
import BeakrNetCore
import BeakrNetData
import BeakrNetHost
import BeakrNetSecurity

@Suite(
    "Apple Network framework integration",
    .enabled(if: ProcessInfo.processInfo.environment["BEAKRNET_RUN_APPLE_NETWORK_INTEGRATION"] == "1"),
    .serialized
)
struct AppleNetworkIntegrationTests {
    @Test("Channel store recovers after failure and LAN route replacement", .timeLimit(.minutes(1)))
    func channelStoreRecoveryOnLAN() async throws {
        let fixture = try Fixture(loopbackOnly: true)
        defer { fixture.cancel() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let reference = fixture.envelope(), network = reference.networkID, session = reference.sessionID
        let left = reference.sourceNodeID, right = reference.destinationNodeID
        let contexts = try PersistentContextRegistry.open(fileURL: root.appendingPathComponent("contexts.json"), contextsRootURL: root.appendingPathComponent("contexts"))
        let profile = try NetworkProfile(networkID: network, localNodeID: right, displayName: "Recovery fixture")
        let context = try await contexts.resolve(for: profile)
        let url = await contexts.channelRecordsURL(for: context)
        let receiverStore = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile.id, networkID: network)
        let senderProfile = NetworkProfileID()
        let senderContext = ContextRecord(displayName: "Sender", knownNetworkIDs: [network], attachedProfileIDs: [senderProfile])
        let senderStore = try ContextChannelStore.open(fileURL: root.appendingPathComponent("sender.json"), context: senderContext, profileID: senderProfile, networkID: network)
        let leftState = LogicalDataChannelState(networkID: network, localNodeID: left, peerNodeID: right)
        let rightState = LogicalDataChannelState(networkID: network, localNodeID: right, peerNodeID: left)
        await leftState.setGranted(true); await rightState.setGranted(true)
        let senderWriter = LogicalChannelStoreWriter(state: leftState, store: senderStore)
        let failedWriter = LogicalChannelStoreWriter(state: rightState, store: receiverStore)
        let distributor = try await fixture.revocationDistributor()
        let leftPolicy = ProfileRoutePolicyController(), rightPolicy = ProfileRoutePolicyController()
        await leftPolicy.setAllRoutesPermitted(true); await leftPolicy.setLANPermitted(true)
        await rightPolicy.setAllRoutesPermitted(true); await rightPolicy.setLANPermitted(true)
        let firstLeft = ProfileConnectionRegistry(networkID: network, localNodeID: left, revocations: distributor, routePolicy: leftPolicy,
            logicalChannelProvision: LogicalChannelRouteProvision(writer: senderWriter))
        let firstRight = ProfileConnectionRegistry(networkID: network, localNodeID: right, revocations: distributor, routePolicy: rightPolicy,
            logicalChannelProvision: LogicalChannelRouteProvision(writer: failedWriter))
        let firstConnections = try await fixture.connectLoopback()
        defer { firstConnections.client.cancel(); firstConnections.server.cancel() }
        let firstTransports = try await fixture.authenticate(firstConnections)
        let firstCapture = ChannelFrameCapture(base: firstTransports.client)
        let firstSender = try await firstLeft.admit(transport: firstCapture, remoteNodeID: right, sessionID: session)
        let firstReceiver = try await firstRight.admit(transport: firstTransports.server, remoteNodeID: left, sessionID: session)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < deadline {
            if await firstSender.routeOwner.logicalChannelCapabilityStatus() == .available(2), await firstReceiver.routeOwner.logicalChannelCapabilityStatus() == .available(2) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await firstSender.routeOwner.logicalChannelCapabilityStatus() == .available(2))
        try #require(await firstReceiver.routeOwner.logicalChannelCapabilityStatus() == .available(2))
        let channel = try await firstSender.routeOwner.openLogicalDataChannel()
        let secondChannel = try await firstSender.routeOwner.openLogicalDataChannel()
        let openDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < openDeadline {
            if await leftState.status(channel: channel) == .open, await leftState.status(channel: secondChannel) == .open { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await leftState.status(channel: channel) == .open)
        try #require(await leftState.status(channel: secondChannel) == .open)
        let oldOpen = try #require(await firstCapture.openEnvelope)
        let oldBinding = try LogicalDataChannelCodec().decode(envelope: oldOpen).binding
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try await firstSender.routeOwner.sendLogicalData(Data("before recovery".utf8), channel: channel)
        let failureDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await failedWriter.latestFailure() == nil, ContinuousClock.now < failureDeadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await failedWriter.latestFailure() == .unclassified)
        #expect(await rightState.committedData().map(\.body) == [Data("before recovery".utf8)])
        try await firstSender.routeOwner.sendLogicalData(Data("second before recovery".utf8), channel: secondChannel)
        let secondFailureDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await rightState.committedData().count < 2, ContinuousClock.now < secondFailureDeadline { try await Task.sleep(for: .milliseconds(10)) }
        let pending = await rightState.committedData()
        #expect(pending.map(\.channelID) == [channel, secondChannel])
        #expect(pending.map(\.body) == [Data("before recovery".utf8), Data("second before recovery".utf8)])
        await firstLeft.remove(transport: firstCapture); await firstRight.remove(transport: firstTransports.server)
        #expect(await leftState.status(channel: channel) == .suspended)
        #expect(await rightState.status(channel: channel) == .suspended)
        #expect(await leftState.status(channel: secondChannel) == .suspended)
        #expect(await rightState.status(channel: secondChannel) == .suspended)
        await failedWriter.retire()
        try FileManager.default.removeItem(at: url)
        let recoveredStore = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile.id, networkID: network)
        let recoveredWriter = LogicalChannelStoreWriter(state: rightState, store: recoveredStore)
        #expect(await recoveredWriter.drain() == .saved(2))
        #expect(await rightState.committedData().isEmpty)

        let nextLeft = ProfileConnectionRegistry(networkID: network, localNodeID: left, revocations: distributor, routePolicy: leftPolicy,
            logicalChannelProvision: LogicalChannelRouteProvision(writer: senderWriter))
        let markerInbox = MixedCurrentInbox()
        let nextRight = ProfileConnectionRegistry(networkID: network, localNodeID: right, revocations: distributor, routePolicy: rightPolicy,
            incomingEnvelopeSink: { await markerInbox.record($0) },
            logicalChannelProvision: LogicalChannelRouteProvision(writer: recoveredWriter))
        let nextConnections = try await fixture.connectLoopback()
        defer { nextConnections.client.cancel(); nextConnections.server.cancel() }
        let nextTransports = try await fixture.authenticate(nextConnections)
        let nextCapture = ChannelFrameCapture(base: nextTransports.client)
        let sender = try await nextLeft.admit(transport: nextCapture, remoteNodeID: right, sessionID: session)
        let receiver = try await nextRight.admit(transport: nextTransports.server, remoteNodeID: left, sessionID: session)
        let nextDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < nextDeadline {
            if await sender.routeOwner.logicalChannelCapabilityStatus() == .available(2), await receiver.routeOwner.logicalChannelCapabilityStatus() == .available(2) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await sender.routeOwner.logicalChannelCapabilityStatus() == .available(2))
        try #require(await receiver.routeOwner.logicalChannelCapabilityStatus() == .available(2))
        try await sender.routeOwner.reconcileLogicalDataChannel(channel)
        try await sender.routeOwner.reconcileLogicalDataChannel(secondChannel)
        let reconcileDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < reconcileDeadline {
            if await leftState.status(channel: channel) == .open, await leftState.status(channel: secondChannel) == .open { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await leftState.status(channel: channel) == .open)
        try #require(await leftState.status(channel: secondChannel) == .open)
        try #require(await rightState.status(channel: channel) == .open)
        let reconciliation = try #require(await nextCapture.reconcileEnvelope)
        let newBinding = try LogicalDataChannelCodec().decode(envelope: reconciliation).binding
        #expect(newBinding != oldBinding)
        let staleDataID = MessageID(), channelMessageID = UUID()
        let dataMessage = LogicalDataChannelMessage.data(channel: channel, message: channelMessageID, body: Data("binding probe".utf8))
        let staleData = try LogicalDataChannelCodec().encode(dataMessage, binding: oldBinding)
        try await nextTransports.client.send(BeakrNetEnvelope(messageID: staleDataID, networkID: network, sessionID: session,
            sourceNodeID: left, destinationNodeID: right, sequenceNumber: 98, channel: .data, representation: .full,
            deliveryPolicy: .init(durability: .ephemeral), payloadType: LogicalDataChannelCodec.payloadType, payload: staleData))
        let staleCloseID = MessageID()
        let staleClose = try LogicalDataChannelCodec().encode(.close(channel: channel, request: UUID()), binding: oldBinding)
        try await nextTransports.client.send(BeakrNetEnvelope(messageID: staleCloseID, networkID: network, sessionID: session,
            sourceNodeID: left, destinationNodeID: right, sequenceNumber: 99, channel: .data, representation: .full,
            deliveryPolicy: .init(durability: .ephemeral), payloadType: LogicalDataChannelCodec.payloadType, payload: staleClose))
        let marker = DataMessage(kind: .message, operation: DataOperation(namespace: "beakr", name: "text-message", version: 1),
            correlationID: DataCorrelationID(), body: Data("after stale close".utf8))
        try await nextTransports.client.send(DataCodec().makeEnvelope(for: marker, networkID: network, sessionID: session,
            sourceNodeID: left, destinationNodeID: right, sequenceNumber: 100, createdAt: Date(), deliveryPolicy: .init(durability: .ephemeral)))
        let markerDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await markerInbox.bodies.isEmpty, ContinuousClock.now < markerDeadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await markerInbox.bodies == ["after stale close"])
        let history = await receiver.session.diagnosticHistory
        #expect(history.contains { if case .envelopeAccepted(let id, _) = $0 { id == staleDataID } else { false } })
        #expect(history.contains { if case .envelopeAccepted(let id, _) = $0 { id == staleCloseID } else { false } })
        #expect(await rightState.status(channel: channel) == .open)
        #expect(await rightState.committedData().isEmpty)
        #expect(try await recoveredStore.snapshot().count == 2)
        let validData = try LogicalDataChannelCodec().encode(dataMessage, binding: newBinding)
        try await nextTransports.client.send(BeakrNetEnvelope(networkID: network, sessionID: session,
            sourceNodeID: left, destinationNodeID: right, sequenceNumber: 101, channel: .data, representation: .full,
            deliveryPolicy: .init(durability: .ephemeral), payloadType: LogicalDataChannelCodec.payloadType, payload: validData))
        let retryDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while try await recoveredStore.snapshot().count < 3, ContinuousClock.now < retryDeadline { try await Task.sleep(for: .milliseconds(10)) }
        let retried = try await recoveredStore.snapshot()
        #expect(retried.count == 3 && retried.last?.messageID == channelMessageID && retried.last?.body == Data("binding probe".utf8))
        try await sender.routeOwner.sendLogicalData(Data("after recovery".utf8), channel: channel)
        try await sender.routeOwner.sendLogicalData(Data("second after recovery".utf8), channel: secondChannel)
        let saveDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while try await recoveredStore.snapshot().count < 5, ContinuousClock.now < saveDeadline { try await Task.sleep(for: .milliseconds(10)) }
        var records = try await recoveredStore.snapshot()
        #expect(records.map(\.body) == [Data("before recovery".utf8), Data("second before recovery".utf8), Data("binding probe".utf8), Data("after recovery".utf8), Data("second after recovery".utf8)])
        #expect(records.map(\.channelID) == [channel, secondChannel, channel, channel, secondChannel])
        #expect(records.allSatisfy { $0.networkID == network && $0.sourceNodeID == left })
        try await sender.routeOwner.closeLogicalDataChannel(channel)
        let closeDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await leftState.status(channel: channel) != .closed, ContinuousClock.now < closeDeadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await leftState.status(channel: channel) == .closed)
        #expect(await rightState.status(channel: channel) == .closed)
        try #require(await leftState.status(channel: secondChannel) == .open)
        let attemptedChannel = UUID(), openRequest = UUID(), staleOpenID = MessageID()
        let openMessage = LogicalDataChannelMessage.open(channel: attemptedChannel, request: openRequest)
        let staleOpen = try LogicalDataChannelCodec().encode(openMessage, binding: oldBinding)
        try await nextTransports.client.send(BeakrNetEnvelope(messageID: staleOpenID, networkID: network, sessionID: session,
            sourceNodeID: left, destinationNodeID: right, sequenceNumber: 102, channel: .data, representation: .full,
            deliveryPolicy: .init(durability: .ephemeral), payloadType: LogicalDataChannelCodec.payloadType, payload: staleOpen))
        let openMarker = DataMessage(kind: .message, operation: DataOperation(namespace: "beakr", name: "text-message", version: 1),
            correlationID: DataCorrelationID(), body: Data("after stale open".utf8))
        try await nextTransports.client.send(DataCodec().makeEnvelope(for: openMarker, networkID: network, sessionID: session,
            sourceNodeID: left, destinationNodeID: right, sequenceNumber: 103, createdAt: Date(), deliveryPolicy: .init(durability: .ephemeral)))
        let openMarkerDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await markerInbox.bodies.count < 2, ContinuousClock.now < openMarkerDeadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await markerInbox.bodies == ["after stale close", "after stale open"])
        let openHistory = await receiver.session.diagnosticHistory
        #expect(openHistory.contains { if case .envelopeAccepted(let id, _) = $0 { id == staleOpenID } else { false } })
        #expect(await rightState.status(channel: attemptedChannel) == nil)
        let validOpen = try LogicalDataChannelCodec().encode(openMessage, binding: newBinding)
        try await nextTransports.client.send(BeakrNetEnvelope(networkID: network, sessionID: session,
            sourceNodeID: left, destinationNodeID: right, sequenceNumber: 104, channel: .data, representation: .full,
            deliveryPolicy: .init(durability: .ephemeral), payloadType: LogicalDataChannelCodec.payloadType, payload: validOpen))
        let validOpenDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await rightState.status(channel: attemptedChannel) != .open, ContinuousClock.now < validOpenDeadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await rightState.status(channel: attemptedChannel) == .open)
        try await sender.routeOwner.sendLogicalData(Data("second remains open".utf8), channel: secondChannel)
        let finalDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while try await recoveredStore.snapshot().count < 6, ContinuousClock.now < finalDeadline { try await Task.sleep(for: .milliseconds(10)) }
        records = try await recoveredStore.snapshot()
        #expect(records.count == 6)
        #expect(records.last?.channelID == secondChannel && records.last?.body == Data("second remains open".utf8))
        #expect(await failedWriter.drain() == .retired)
        await nextLeft.remove(transport: nextCapture); await nextRight.remove(transport: nextTransports.server)
        await senderWriter.retire(); await recoveredWriter.retire()
        let final = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile.id, networkID: network)
        #expect(try await final.snapshot() == records)
        await final.retire()
    }

    @Test("Registry provisions persist two channels over authenticated loopback LAN", .timeLimit(.minutes(1)))
    func registryChannelsOnLAN() async throws {
        let fixture = try Fixture(loopbackOnly: true)
        defer { fixture.cancel() }
        let connections = try await fixture.connectLoopback()
        defer { connections.client.cancel(); connections.server.cancel() }
        let transports = try await fixture.authenticate(connections)
        let reference = fixture.envelope(), network = reference.networkID, session = reference.sessionID
        let left = reference.sourceNodeID, right = reference.destinationNodeID
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let contexts = try PersistentContextRegistry.open(fileURL: root.appendingPathComponent("contexts.json"), contextsRootURL: root.appendingPathComponent("contexts"))
        let profile = try NetworkProfile(networkID: network, localNodeID: right, displayName: "Registry fixture")
        let context = try await contexts.resolve(for: profile)
        let url = await contexts.channelRecordsURL(for: context)
        let rightStore = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile.id, networkID: network)
        let leftProfile = NetworkProfileID()
        let leftContext = ContextRecord(displayName: "Sender", knownNetworkIDs: [network], attachedProfileIDs: [leftProfile])
        let leftStore = try ContextChannelStore.open(fileURL: root.appendingPathComponent("sender.json"), context: leftContext, profileID: leftProfile, networkID: network)
        let leftState = LogicalDataChannelState(networkID: network, localNodeID: left, peerNodeID: right)
        let rightState = LogicalDataChannelState(networkID: network, localNodeID: right, peerNodeID: left)
        await leftState.setGranted(true); await rightState.setGranted(true)
        let leftWriter = LogicalChannelStoreWriter(state: leftState, store: leftStore)
        let rightWriter = LogicalChannelStoreWriter(state: rightState, store: rightStore)
        let distributor = try await fixture.revocationDistributor()
        let leftPolicy = ProfileRoutePolicyController(), rightPolicy = ProfileRoutePolicyController()
        await leftPolicy.setAllRoutesPermitted(true); await leftPolicy.setLANPermitted(true)
        await rightPolicy.setAllRoutesPermitted(true); await rightPolicy.setLANPermitted(true)
        let leftRegistry = ProfileConnectionRegistry(networkID: network, localNodeID: left, revocations: distributor, routePolicy: leftPolicy,
            logicalChannelProvision: LogicalChannelRouteProvision(writer: leftWriter))
        let markerInbox = MixedCurrentInbox()
        let rightRegistry = ProfileConnectionRegistry(networkID: network, localNodeID: right, revocations: distributor, routePolicy: rightPolicy,
            incomingEnvelopeSink: { await markerInbox.record($0) },
            logicalChannelProvision: LogicalChannelRouteProvision(writer: rightWriter))
        let a = try await leftRegistry.admit(transport: transports.client, remoteNodeID: right, sessionID: session)
        let b = try await rightRegistry.admit(transport: transports.server, remoteNodeID: left, sessionID: session)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < deadline {
            if await a.routeOwner.logicalChannelCapabilityStatus() == .available(2), await b.routeOwner.logicalChannelCapabilityStatus() == .available(2) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await a.routeOwner.logicalChannelCapabilityStatus() == .available(2))
        try #require(await b.routeOwner.logicalChannelCapabilityStatus() == .available(2))
        let first = try await a.routeOwner.openLogicalDataChannel(), second = try await a.routeOwner.openLogicalDataChannel()
        let openDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < openDeadline {
            if await leftState.status(channel: first) == .open, await leftState.status(channel: second) == .open { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await leftState.status(channel: first) == .open)
        try #require(await leftState.status(channel: second) == .open)
        try await a.routeOwner.sendLogicalData(Data("one".utf8), channel: first)
        try await a.routeOwner.sendLogicalData(Data("two".utf8), channel: second)
        let saveDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while try await rightStore.snapshot().count < 2, ContinuousClock.now < saveDeadline { try await Task.sleep(for: .milliseconds(10)) }
        let records = try await rightStore.snapshot()
        #expect(Set(records.map(\.channelID)) == Set([first, second]))
        #expect(Set(records.map(\.body)) == Set([Data("one".utf8), Data("two".utf8)]))
        #expect(records.allSatisfy { $0.networkID == network && $0.sourceNodeID == left })
        try await b.routeOwner.sendLogicalData(Data("reply".utf8), channel: second)
        let replyDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while try await leftStore.snapshot().isEmpty, ContinuousClock.now < replyDeadline { try await Task.sleep(for: .milliseconds(10)) }
        let replies = try await leftStore.snapshot()
        #expect(replies.count == 1 && replies.first?.channelID == second && replies.first?.body == Data("reply".utf8))
        #expect(replies.first?.sourceNodeID == right && replies.first?.networkID == network)
        try await a.routeOwner.closeLogicalDataChannel(first)
        let closeDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await leftState.status(channel: first) != .closed, ContinuousClock.now < closeDeadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await leftState.status(channel: first) == .closed)
        #expect(await rightState.status(channel: first) == .closed)
        #expect(await leftState.status(channel: second) == .open)
        #expect(await rightState.status(channel: second) == .open)
        await rightState.setGranted(false)
        #expect(await rightState.status(channel: second) == .closedUnconfirmed)
        try await a.routeOwner.sendLogicalData(Data("after withdrawal".utf8), channel: second)
        let marker = DataMessage(kind: .message, operation: DataOperation(namespace: "beakr", name: "text-message", version: 1),
            correlationID: DataCorrelationID(), body: Data("marker".utf8))
        try await transports.client.send(DataCodec().makeEnvelope(for: marker, networkID: network, sessionID: session,
            sourceNodeID: left, destinationNodeID: right, sequenceNumber: 100, createdAt: Date(), deliveryPolicy: .init(durability: .ephemeral)))
        let markerDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await markerInbox.bodies.isEmpty, ContinuousClock.now < markerDeadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await markerInbox.bodies == ["marker"])
        #expect(try await rightStore.snapshot() == records)
        #expect(await rightState.committedData().isEmpty)
        await leftRegistry.remove(transport: transports.client); await rightRegistry.remove(transport: transports.server)
        await leftWriter.retire(); await rightWriter.retire()
        let reopened = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile.id, networkID: network)
        #expect(try await reopened.snapshot() == records)
        await reopened.retire()
    }

    @Test("Proof store failure leaves the committed channel item available")
    func channelStoreFailure() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let network = NetworkID(), sender = NodeID(), receiver = NodeID(), route = UUID(), channel = UUID()
        let state = LogicalDataChannelState(networkID: network, localNodeID: receiver, peerNodeID: sender)
        await state.setGranted(true)
        try await state.attach(route: route)
        _ = try await state.receive(.open(channel: channel, request: UUID()), network: network, peer: sender, route: route)
        _ = try await state.receive(.data(channel: channel, message: UUID(), body: Data("kept".utf8)), network: network, peer: sender, route: route)
        let profile = NetworkProfileID()
        let context = ContextRecord(displayName: "Fixture", knownNetworkIDs: [network], attachedProfileIDs: [profile])
        let url = root.appendingPathComponent("data.json")
        let store = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile, networkID: network)
        await store.retire()
        let persistence = ProofChannelPersistence(store: store, network: network, peer: sender)
        await persistence.drain(state)
        #expect(await persistence.failed)
        #expect(await state.committedData().map(\.body) == [Data("kept".utf8)])
        let reopened = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile, networkID: network)
        let retry = ProofChannelPersistence(store: reopened, network: network, peer: sender)
        await retry.drain(state)
        #expect(await retry.failed == false)
        #expect(await state.committedData().isEmpty)
        #expect(try await reopened.snapshot().map(\.body) == [Data("kept".utf8)])
    }

    @Test("Old channel open is rejected after peer process restart", .timeLimit(.minutes(1)),
          .enabled(if: ProcessInfo.processInfo.environment["BEAKR_RESTART_SCRATCH"] != nil))
    func channelReplayAfterProcessRestart() async throws {
        let scratch = try #require(ProcessInfo.processInfo.environment["BEAKR_RESTART_SCRATCH"])
        let fixture = try Fixture(loopbackOnly: true)
        defer { fixture.cancel() }
        let sessionID = SessionID()
        let peerInput = try await fixture.externalPeerInput(session: sessionID, reverseRoles: false)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let inputURL = root.appendingPathComponent("input.json")
        let local = peerInput.peerID, remote = peerInput.credential.claims.nodeID, network = peerInput.network
        let registry = try PersistentContextRegistry.open(fileURL: root.appendingPathComponent("contexts.json"), contextsRootURL: root.appendingPathComponent("contexts"))
        let profile = try NetworkProfile(networkID: network, localNodeID: remote, displayName: "Restart fixture")
        let context = try await registry.resolve(for: profile)
        let storeURL = await registry.channelRecordsURL(for: context)
        let session = BeakrNetSession(id: sessionID, networkID: network, localNodeID: local, remoteNodeID: remote, state: .active)
        let routes = PeerRouteCoordinator(networkID: network, remoteNodeID: remote)
        let driver = SessionDeliveryDriver(session: session, coordinator: routes)
        let state = LogicalDataChannelState(networkID: network, localNodeID: local, peerNodeID: remote)
        await state.setGranted(true)

        func launch(previousChannel: UUID?, replayIDs: [MessageID]?) throws -> Process {
            let pidPath = root.appendingPathComponent(previousChannel == nil ? "first.pid" : "second.pid").path
            try JSONEncoder().encode(RestartPeerInput(peer: peerInput, previousChannel: previousChannel, replayIDs: replayIDs, pidPath: pidPath, storePath: storeURL.path, context: context, profileID: profile.id)).write(to: inputURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: inputURL.path)
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            child.arguments = ["swift", "test", "--disable-sandbox", "--skip-build", "--scratch-path", scratch, "--filter", "ChannelRestartPeer"]
            child.currentDirectoryURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            var environment = ProcessInfo.processInfo.environment
            environment["BEAKR_CHANNEL_RESTART_INPUT"] = inputURL.path
            child.environment = environment
            let outputURL = root.appendingPathComponent(previousChannel == nil ? "first.log" : "second.log")
            _ = FileManager.default.createFile(atPath: outputURL.path, contents: nil)
            let output = try FileHandle(forWritingTo: outputURL)
            child.standardOutput = output; child.standardError = output
            try child.run()
            return child
        }
        func waitForExit(_ child: Process, log: String) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while child.isRunning, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            guard !child.isRunning else { child.terminate(); throw IntegrationError.timedOut }
            guard child.terminationStatus == 0 else {
                let output = (try? String(contentsOf: root.appendingPathComponent(log), encoding: .utf8)) ?? "No child output"
                Issue.record("Restart peer failed: \(output)")
                throw IntegrationError.unexpectedEvent
            }
        }

        let firstChild = try launch(previousChannel: nil, replayIDs: nil)
        defer { if firstChild.isRunning { firstChild.terminate() } }
        let firstConnection = try await fixture.acceptExternalPeer()
        defer { firstConnection.cancel() }
        let firstTransport = try await fixture.authenticateExternalPeer(firstConnection, reverseRoles: false)
        let capture = ChannelFrameCapture(base: firstTransport)
        let firstOwner = await AuthenticatedTransportRouteOwner(transport: capture, coordinator: routes,
            driver: driver, capabilitySession: session, logicalChannelState: state)
        await firstOwner.setPermitted(true)
        let firstDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await firstOwner.logicalChannelCapabilityStatus() != .available(2), ContinuousClock.now < firstDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await firstOwner.logicalChannelCapabilityStatus() == .available(2))
        let oldChannel = try await firstOwner.openLogicalDataChannel()
        let oldSecond = try await firstOwner.openLogicalDataChannel()
        let openDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < openDeadline {
            if await state.status(channel: oldChannel) == .open, await state.status(channel: oldSecond) == .open { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await state.status(channel: oldChannel) == .open)
        try #require(await state.status(channel: oldSecond) == .open)
        let oldFrame = try #require(await capture.openEnvelope)
        try await firstOwner.sendLogicalData(Data("first one".utf8), channel: oldChannel)
        try await firstOwner.sendLogicalData(Data("first two".utf8), channel: oldSecond)
        let oldDataFrame = try #require(await capture.dataEnvelope)
        try await waitForExit(firstChild, log: "first.log")
        await firstOwner.setPermitted(false)
        await firstTransport.close()
        firstConnection.cancel()
        // The old peer process has exited: abandon both local ephemeral channels.
        await state.setGranted(false)
        await state.setGranted(true)

        let replayIDs = [MessageID(), MessageID(), MessageID()]
        let secondChild = try launch(previousChannel: oldChannel, replayIDs: replayIDs)
        defer { if secondChild.isRunning { secondChild.terminate() } }
        let secondConnection = try await fixture.acceptExternalPeer()
        defer { secondConnection.cancel() }
        let secondTransport = try await fixture.authenticateExternalPeer(secondConnection, reverseRoles: false)
        let secondCapture = ChannelFrameCapture(base: secondTransport)
        let secondOwner = await AuthenticatedTransportRouteOwner(transport: secondCapture, coordinator: routes,
            driver: driver, capabilitySession: session, logicalChannelState: state)
        await secondOwner.setPermitted(true)
        let secondDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await secondOwner.logicalChannelCapabilityStatus() != .available(2), ContinuousClock.now < secondDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await secondOwner.logicalChannelCapabilityStatus() == .available(2))
        // New outer IDs make each frame independently acceptable to the session.
        let oldBinding = try LogicalDataChannelCodec().decode(envelope: oldFrame).binding
        let capturedData = try LogicalDataChannelCodec().decode(envelope: oldDataFrame)
        #expect(capturedData.binding == oldBinding)
        guard case .data(let dataChannel, _, _) = capturedData.message else { throw IntegrationError.unexpectedEvent }
        #expect(dataChannel == oldChannel)
        let oldClose = try LogicalDataChannelCodec().encode(.close(channel: oldChannel, request: UUID()), binding: oldBinding)
        for (index, payload) in [oldFrame.payload, oldDataFrame.payload, oldClose].enumerated() {
            let replay = BeakrNetEnvelope(messageID: replayIDs[index], networkID: network, sessionID: sessionID,
                sourceNodeID: local, destinationNodeID: remote, sequenceNumber: oldFrame.sequenceNumber,
                channel: .data, representation: .full, deliveryPolicy: DeliveryPolicy(durability: .ephemeral),
                payloadType: oldFrame.payloadType, payload: payload)
            try await secondTransport.send(replay)
        }
        let fresh = try await secondOwner.openLogicalDataChannel()
        let freshSecond = try await secondOwner.openLogicalDataChannel()
        let freshDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < freshDeadline {
            if await state.status(channel: fresh) == .open, await state.status(channel: freshSecond) == .open { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await state.status(channel: fresh) == .open)
        try #require(await state.status(channel: freshSecond) == .open)
        #expect(Set([oldChannel, oldSecond, fresh, freshSecond]).count == 4)
        let freshFrame = try #require(await secondCapture.openEnvelope)
        #expect(try LogicalDataChannelCodec().decode(envelope: freshFrame).binding != LogicalDataChannelCodec().decode(envelope: oldFrame).binding)
        try await secondOwner.sendLogicalData(Data("fresh one".utf8), channel: fresh)
        try await secondOwner.sendLogicalData(Data("fresh two".utf8), channel: freshSecond)
        try await waitForExit(secondChild, log: "second.log")
        let firstPID = try String(contentsOf: root.appendingPathComponent("first.pid"), encoding: .utf8)
        let secondPID = try String(contentsOf: root.appendingPathComponent("second.pid"), encoding: .utf8)
        #expect(Int32(firstPID) != nil && Int32(secondPID) != nil && firstPID != secondPID)
        let restored = try ContextChannelStore.open(fileURL: storeURL, context: context, profileID: profile.id, networkID: network)
        let persisted = try await restored.snapshot()
        #expect(Set(persisted.map(\.body)) == Set([Data("first one".utf8), Data("first two".utf8), Data("fresh one".utf8), Data("fresh two".utf8)]))
        #expect(Set(persisted.map(\.channelID)) == Set([oldChannel, oldSecond, fresh, freshSecond]))
        #expect(persisted.allSatisfy { $0.networkID == network && $0.sourceNodeID == local })
        await secondOwner.setPermitted(false)
        await secondTransport.close()
    }

    @Test("Two logical Data channels over authenticated loopback LAN", .timeLimit(.minutes(1)))
    func twoLogicalChannelsOnLAN() async throws {
        try await exerciseTwoLogicalChannels(useBonjour: false)
    }

    @Test("Two logical Data channels through Bonjour discovery", .timeLimit(.minutes(2)))
    func twoLogicalChannelsOnBonjour() async throws {
        try await exerciseTwoLogicalChannels(useBonjour: true)
    }

    private func exerciseTwoLogicalChannels(useBonjour: Bool) async throws {
        let fixture = try Fixture(loopbackOnly: !useBonjour)
        defer { fixture.cancel() }
        let connections: Fixture.Connections
        if useBonjour {
            connections = try await fixture.connect()
        } else {
            connections = try await fixture.connectLoopback()
        }
        defer { connections.client.cancel(); connections.server.cancel() }
        let transports = try await fixture.authenticate(connections)
        let reference = fixture.envelope(), network = reference.networkID, id = reference.sessionID
        let left = reference.sourceNodeID, right = reference.destinationNodeID
        let sa = BeakrNetSession(id: id, networkID: network, localNodeID: left, remoteNodeID: right, state: .active)
        let sb = BeakrNetSession(id: id, networkID: network, localNodeID: right, remoteNodeID: left, state: .active)
        let ra = PeerRouteCoordinator(networkID: network, remoteNodeID: right), rb = PeerRouteCoordinator(networkID: network, remoteNodeID: left)
        let ca = LogicalDataChannelState(networkID: network, localNodeID: left, peerNodeID: right)
        let cb = LogicalDataChannelState(networkID: network, localNodeID: right, peerNodeID: left)
        await ca.setGranted(true); await cb.setGranted(true)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = try PersistentContextRegistry.open(fileURL: root.appendingPathComponent("contexts.json"), contextsRootURL: root.appendingPathComponent("contexts"))
        let profile = try NetworkProfile(networkID: network, localNodeID: right, displayName: "Loopback fixture")
        let context = try await registry.resolve(for: profile)
        let storeURL = await registry.channelRecordsURL(for: context)
        let store = try ContextChannelStore.open(fileURL: storeURL, context: context, profileID: profile.id, networkID: network)
        let persistence = LogicalChannelStoreWriter(state: cb, store: store)
        let receiver = LoopbackChannelData()
        let oa = await AuthenticatedTransportRouteOwner(transport: transports.client, coordinator: ra,
            driver: SessionDeliveryDriver(session: sa, coordinator: ra), capabilitySession: sa, logicalChannelState: ca)
        let ob = await AuthenticatedTransportRouteOwner(transport: transports.server, coordinator: rb,
            driver: SessionDeliveryDriver(session: sb, coordinator: rb), capabilitySession: sb, logicalChannelState: cb,
            logicalChannelDataSink: { channel, body in
                #expect(await persistence.drain() == .saved(1))
                await receiver.record(channel, body)
            })
        await oa.setPermitted(true); await ob.setPermitted(true)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < deadline {
            if await oa.logicalChannelCapabilityStatus() == .available(2), await ob.logicalChannelCapabilityStatus() == .available(2) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await oa.logicalChannelCapabilityStatus() == .available(2))
        try #require(await ob.logicalChannelCapabilityStatus() == .available(2))
        let first = try await oa.openLogicalDataChannel(), second = try await oa.openLogicalDataChannel()
        let openDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < openDeadline {
            if await ca.status(channel: first) == .open, await ca.status(channel: second) == .open { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await ca.status(channel: first) == .open)
        try #require(await ca.status(channel: second) == .open)
        try await oa.sendLogicalData(Data("one".utf8), channel: first)
        try await oa.sendLogicalData(Data("two".utf8), channel: second)
        let dataDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await receiver.values.count < 2, ContinuousClock.now < dataDeadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await receiver.values[first] == [Data("one".utf8)])
        #expect(await receiver.values[second] == [Data("two".utf8)])
        #expect(await cb.committedData().isEmpty)
        await persistence.retire()
        let reopened = try ContextChannelStore.open(fileURL: storeURL, context: context, profileID: profile.id, networkID: network)
        let persisted = try await reopened.snapshot()
        #expect(Set(persisted.map(\.channelID)) == Set([first, second]))
        #expect(Set(persisted.map(\.body)) == Set([Data("one".utf8), Data("two".utf8)]))
        #expect(persisted.allSatisfy { $0.networkID == network && $0.sourceNodeID == left })
        try await oa.closeLogicalDataChannel(first)
        let closeDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await ca.status(channel: first) != .closed, ContinuousClock.now < closeDeadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await ca.status(channel: first) == .closed)
        #expect(await cb.status(channel: first) == .closed)
        #expect(await ca.status(channel: second) == .open)
        await oa.setPermitted(false); await ob.setPermitted(false)
        await transports.client.close(); await transports.server.close()
    }

    @Test("Separate pinned peer exchanges messages with negotiating route", .timeLimit(.minutes(1)),
          .enabled(if: ProcessInfo.processInfo.environment["BEAKR_MIXED_PACKAGE"] != nil), arguments: [false, true])
    func independentPinnedPeer(reverseRoles: Bool) async throws {
        let package = try #require(ProcessInfo.processInfo.environment["BEAKR_MIXED_PACKAGE"])
        let fixture = try Fixture(loopbackOnly: true)
        defer { fixture.cancel() }
        let sessionID = SessionID()
        let input = try await fixture.externalPeerInput(session: sessionID, reverseRoles: reverseRoles)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("input.json")
        try JSONEncoder().encode(input).write(to: path, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["swift", "test", "--disable-sandbox", "--skip-build", "--filter", "IndependentComparisonPeer"]
        process.currentDirectoryURL = URL(fileURLWithPath: package)
        var environment = ProcessInfo.processInfo.environment
        environment["BEAKR_MIXED_INPUT"] = path.path
        process.environment = environment
        let childOutput = Pipe()
        process.standardOutput = childOutput
        process.standardError = childOutput
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let connection = try await fixture.acceptExternalPeer()
        defer { connection.cancel() }
        let transport = try await fixture.authenticateExternalPeer(connection, reverseRoles: reverseRoles)
        let local = input.peerID
        let remote = input.credential.claims.nodeID
        let profile = NetworkProfileID()
        let context = ContextRecord(displayName: "Comparison fixture", knownNetworkIDs: [input.network], attachedProfileIDs: [profile])
        let storeURL = root.appendingPathComponent("channel-records.json")
        let store = try ContextChannelStore.open(fileURL: storeURL, context: context, profileID: profile, networkID: input.network)
        let state = LogicalDataChannelState(networkID: input.network, localNodeID: local, peerNodeID: remote)
        await state.setGranted(true)
        let priorConnections = try await fixture.connectLoopback()
        defer { priorConnections.client.cancel(); priorConnections.server.cancel() }
        let priorTransports = try await fixture.authenticate(priorConnections)
        let priorRemoteState = LogicalDataChannelState(networkID: input.network, localNodeID: remote, peerNodeID: local)
        await priorRemoteState.setGranted(true)
        let remoteProfile = NetworkProfileID()
        let remoteContext = ContextRecord(displayName: "Retained peer fixture", knownNetworkIDs: [input.network], attachedProfileIDs: [remoteProfile])
        let remoteStoreURL = root.appendingPathComponent("retained-peer-records.json")
        let remoteStore = try ContextChannelStore.open(fileURL: remoteStoreURL, context: remoteContext, profileID: remoteProfile, networkID: input.network)
        let remoteWriter = LogicalChannelStoreWriter(state: priorRemoteState, store: remoteStore)
        let localSession = BeakrNetSession(id: sessionID, networkID: input.network, localNodeID: local, remoteNodeID: remote, state: .active)
        let remoteSession = BeakrNetSession(id: sessionID, networkID: input.network, localNodeID: remote, remoteNodeID: local, state: .active)
        let localRoutes = PeerRouteCoordinator(networkID: input.network, remoteNodeID: remote)
        let remoteRoutes = PeerRouteCoordinator(networkID: input.network, remoteNodeID: local)
        let priorLocal = await AuthenticatedTransportRouteOwner(transport: priorTransports.server, coordinator: localRoutes,
            driver: SessionDeliveryDriver(session: localSession, coordinator: localRoutes), capabilitySession: localSession, logicalChannelState: state)
        let priorRemote = await AuthenticatedTransportRouteOwner(transport: priorTransports.client, coordinator: remoteRoutes,
            driver: SessionDeliveryDriver(session: remoteSession, coordinator: remoteRoutes), capabilitySession: remoteSession,
            logicalChannelState: priorRemoteState, logicalChannelDataSink: { _, _ in _ = await remoteWriter.drain() })
        await priorLocal.setPermitted(true); await priorRemote.setPermitted(true)
        let priorReadyDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < priorReadyDeadline {
            if await priorLocal.logicalChannelCapabilityStatus() == .available(2), await priorRemote.logicalChannelCapabilityStatus() == .available(2) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await priorLocal.logicalChannelCapabilityStatus() == .available(2))
        try #require(await priorRemote.logicalChannelCapabilityStatus() == .available(2))
        let suspendedChannels = try await [priorLocal.openLogicalDataChannel(), priorLocal.openLogicalDataChannel()]
        let priorOpenDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < priorOpenDeadline {
            if await state.status(channel: suspendedChannels[0]) == .open, await state.status(channel: suspendedChannels[1]) == .open { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        for channel in suspendedChannels {
            try #require(await state.status(channel: channel) == .open)
            try #require(await priorRemoteState.status(channel: channel) == .open)
        }
        try await priorLocal.sendLogicalData(Data("prior first".utf8), channel: suspendedChannels[0])
        try await priorLocal.sendLogicalData(Data("prior second".utf8), channel: suspendedChannels[1])
        let priorDataDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while try await remoteStore.snapshot().count < 2, ContinuousClock.now < priorDataDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let priorData = try await remoteStore.snapshot()
        try #require(priorData.count == 2)
        #expect(priorData.contains { $0.channelID == suspendedChannels[0] && $0.body == Data("prior first".utf8) })
        #expect(priorData.contains { $0.channelID == suspendedChannels[1] && $0.body == Data("prior second".utf8) })
        await priorLocal.setPermitted(false); await priorRemote.setPermitted(false)
        await priorTransports.server.close(); await priorTransports.client.close()
        for channel in suspendedChannels { try #require(await state.status(channel: channel) == .suspended) }
        let writer = LogicalChannelStoreWriter(state: state, store: store)
        let distributor = try await fixture.revocationDistributor()
        let policy = ProfileRoutePolicyController()
        await policy.setAllRoutesPermitted(true); await policy.setLANPermitted(true)
        let inboxURL = root.appendingPathComponent("current-mailbox.json")
        let inboxState = try await PersistentDataState.open(fileURL: inboxURL)
        let inbox = MixedPersistentInbox(state: inboxState)
        let registry = ProfileConnectionRegistry(networkID: input.network, localNodeID: local, revocations: distributor,
            routePolicy: policy, incomingEnvelopeSink: { await inbox.record($0) },
            logicalChannelProvision: LogicalChannelRouteProvision(writer: writer))
        let owner = try await registry.admit(transport: transport, remoteNodeID: remote, sessionID: sessionID).routeOwner
        let codec = DataCodec()
        func text(_ body: String, _ sequence: UInt64) throws -> BeakrNetEnvelope {
            let value = DataMessage(kind: .message, operation: DataOperation(namespace: "beakr", name: "text-message", version: 1), correlationID: DataCorrelationID(), body: Data(body.utf8))
            return try codec.makeEnvelope(for: value, networkID: input.network, sessionID: sessionID,
                sourceNodeID: local, destinationNodeID: remote, sequenceNumber: sequence,
                createdAt: Date(timeIntervalSince1970: 2_000_000_000), deliveryPolicy: .init(durability: .ephemeral))
        }
        try await transport.send(text("new-before", 1))
        try #require(await owner.logicalChannelCapabilityStatus() == .negotiating)
        let unsupportedChannel = try #require(suspendedChannels.first)
        await #expect(throws: LogicalDataChannelState.Failure.unavailable) { try await owner.openLogicalDataChannel() }
        await #expect(throws: LogicalDataChannelState.Failure.unavailable) {
            try await owner.sendLogicalData(Data("pending negotiation".utf8), channel: unsupportedChannel)
        }
        await #expect(throws: LogicalDataChannelState.Failure.unavailable) {
            try await owner.closeLogicalDataChannel(unsupportedChannel)
        }
        await #expect(throws: LogicalDataChannelState.Failure.unavailable) {
            try await owner.reconcileLogicalDataChannel(unsupportedChannel)
        }
        for channel in suspendedChannels { #expect(await state.status(channel: channel) == .suspended) }
        let waitDeadline = ContinuousClock.now.advanced(by: .seconds(10))
        while await owner.logicalChannelCapabilityStatus() == .negotiating, ContinuousClock.now < waitDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await owner.logicalChannelCapabilityStatus() == .unavailable)
        await #expect(throws: LogicalDataChannelState.Failure.unavailable) { try await owner.openLogicalDataChannel() }
        await #expect(throws: LogicalDataChannelState.Failure.unavailable) {
            try await owner.sendLogicalData(Data("unsupported".utf8), channel: unsupportedChannel)
        }
        await #expect(throws: LogicalDataChannelState.Failure.unavailable) {
            try await owner.closeLogicalDataChannel(unsupportedChannel)
        }
        await #expect(throws: LogicalDataChannelState.Failure.unavailable) {
            try await owner.reconcileLogicalDataChannel(unsupportedChannel)
        }
        for channel in suspendedChannels {
            #expect(await state.status(channel: channel) == .suspended)
        }
        try await transport.send(text("new-after", 2))
        let messageDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await inbox.bodies.count < 2, ContinuousClock.now < messageDeadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await inbox.bodies == ["old-before", "old-after"])
        let ordinaryRecords = await inboxState.recordedResults()
        #expect(ordinaryRecords.compactMap { $0.response.flatMap { String(data: $0.body, encoding: .utf8) } } == ["old-before", "old-after"])
        let exitDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while process.isRunning, ContinuousClock.now < exitDeadline { try await Task.sleep(for: .milliseconds(10)) }
        if process.isRunning { Issue.record("Pinned peer did not exit") }
        else if process.terminationStatus != 0 {
            let output = childOutput.fileHandleForReading.readDataToEndOfFile()
            Issue.record("Pinned peer failed: \(String(decoding: output, as: UTF8.self))")
        }
        await registry.remove(transport: transport)
        #expect(await state.committedData().isEmpty)
        #expect(try await store.snapshot().isEmpty)
        #expect(try await remoteStore.snapshot() == priorData)
        for channel in suspendedChannels {
            try #require(await state.status(channel: channel) == .suspended)
            try #require(await priorRemoteState.status(channel: channel) == .suspended)
        }
        let returnedConnections = try await fixture.connectLoopback()
        defer { returnedConnections.client.cancel(); returnedConnections.server.cancel() }
        let returnedTransports = try await fixture.authenticate(returnedConnections)
        let returnedLocal = try await registry.admit(transport: returnedTransports.server, remoteNodeID: remote, sessionID: sessionID)
        let returnedSession = BeakrNetSession(id: sessionID, networkID: input.network, localNodeID: remote, remoteNodeID: local, state: .active)
        let returnedRoutes = PeerRouteCoordinator(networkID: input.network, remoteNodeID: local)
        let returnedRemote = await AuthenticatedTransportRouteOwner(transport: returnedTransports.client, coordinator: returnedRoutes,
            driver: SessionDeliveryDriver(session: returnedSession, coordinator: returnedRoutes), capabilitySession: returnedSession,
            logicalChannelState: priorRemoteState, logicalChannelDataSink: { _, _ in _ = await remoteWriter.drain() })
        await returnedRemote.setPermitted(true)
        let returnedReadyDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < returnedReadyDeadline {
            if await returnedLocal.routeOwner.logicalChannelCapabilityStatus() == .available(2),
               await returnedRemote.logicalChannelCapabilityStatus() == .available(2) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await returnedLocal.routeOwner.logicalChannelCapabilityStatus() == .available(2))
        try #require(await returnedRemote.logicalChannelCapabilityStatus() == .available(2))
        for channel in suspendedChannels { try await returnedLocal.routeOwner.reconcileLogicalDataChannel(channel) }
        let resumedDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < resumedDeadline {
            if await state.status(channel: suspendedChannels[0]) == .open, await state.status(channel: suspendedChannels[1]) == .open { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        for channel in suspendedChannels {
            try #require(await state.status(channel: channel) == .open)
            try #require(await priorRemoteState.status(channel: channel) == .open)
        }
        let returnedMessage = DataMessage(kind: .message, operation: DataOperation(namespace: "beakr", name: "text-message", version: 1),
            correlationID: DataCorrelationID(), body: Data("ordinary after return".utf8))
        let returnedEnvelope = try codec.makeEnvelope(for: returnedMessage, networkID: input.network, sessionID: sessionID,
            sourceNodeID: remote, destinationNodeID: local, sequenceNumber: 3,
            createdAt: Date(timeIntervalSince1970: 2_000_000_000), deliveryPolicy: .init(durability: .ephemeral))
        try await returnedTransports.client.send(returnedEnvelope)
        let returnedMessageDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await inbox.bodies.count < 3, ContinuousClock.now < returnedMessageDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await inbox.bodies == ["old-before", "old-after", "ordinary after return"])
        try await returnedLocal.routeOwner.sendLogicalData(Data("returned first".utf8), channel: suspendedChannels[0])
        try await returnedLocal.routeOwner.sendLogicalData(Data("returned second".utf8), channel: suspendedChannels[1])
        let returnedDataDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while try await remoteStore.snapshot().count < 4, ContinuousClock.now < returnedDataDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let returnedData = try await remoteStore.snapshot()
        #expect(returnedData.count == 4)
        #expect(returnedData.contains { $0.channelID == suspendedChannels[0] && $0.body == Data("returned first".utf8) })
        #expect(returnedData.contains { $0.channelID == suspendedChannels[1] && $0.body == Data("returned second".utf8) })
        try await returnedLocal.routeOwner.closeLogicalDataChannel(suspendedChannels[0])
        let closeDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await state.status(channel: suspendedChannels[0]) != .closed, ContinuousClock.now < closeDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await state.status(channel: suspendedChannels[0]) == .closed)
        #expect(await priorRemoteState.status(channel: suspendedChannels[0]) == .closed)
        #expect(await state.status(channel: suspendedChannels[1]) == .open)
        #expect(await priorRemoteState.status(channel: suspendedChannels[1]) == .open)
        try await returnedLocal.routeOwner.sendLogicalData(Data("after recovered close".utf8), channel: suspendedChannels[1])
        let continuationDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while try await remoteStore.snapshot().count < 5, ContinuousClock.now < continuationDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let finalData = try await remoteStore.snapshot()
        #expect(finalData.count == 5)
        #expect(finalData.contains { $0.channelID == suspendedChannels[1] && $0.body == Data("after recovered close".utf8) })
        await registry.remove(transport: returnedTransports.server)
        await returnedRemote.setPermitted(false)
        await returnedTransports.client.close()
        await remoteWriter.retire()
        let reopenedRemote = try ContextChannelStore.open(fileURL: remoteStoreURL, context: remoteContext, profileID: remoteProfile, networkID: input.network)
        #expect(try await reopenedRemote.snapshot() == finalData)
        await reopenedRemote.retire()
        let reopenedInbox = try await PersistentDataState.open(fileURL: inboxURL)
        let reopenedOrdinary = await reopenedInbox.recordedResults()
        #expect(Array(reopenedOrdinary.prefix(2)) == ordinaryRecords)
        #expect(reopenedOrdinary.compactMap { $0.response.flatMap { String(data: $0.body, encoding: .utf8) } } == ["old-before", "old-after", "ordinary after return"])
        await writer.retire()
    }

    @Test("Retired LAN route ignores delayed confirmation completion after replacement", .timeLimit(.minutes(1)))
    func capabilityRouteReplacementOnLoopback() async throws {
        let fixture = try Fixture(loopbackOnly: true)
        defer { fixture.cancel() }
        let firstConnections = try await fixture.connectLoopback()
        defer { firstConnections.client.cancel(); firstConnections.server.cancel() }
        let first = try await fixture.authenticate(firstConnections)
        let reference = fixture.envelope()
        let localSession = BeakrNetSession(id: reference.sessionID, networkID: reference.networkID,
            localNodeID: reference.sourceNodeID, remoteNodeID: reference.destinationNodeID, state: .active)
        let remoteSession = BeakrNetSession(id: reference.sessionID, networkID: reference.networkID,
            localNodeID: reference.destinationNodeID, remoteNodeID: reference.sourceNodeID, state: .active)
        let localRoutes = PeerRouteCoordinator(networkID: reference.networkID, remoteNodeID: reference.destinationNodeID)
        let remoteRoutes = PeerRouteCoordinator(networkID: reference.networkID, remoteNodeID: reference.sourceNodeID)
        let localDriver = SessionDeliveryDriver(session: localSession, coordinator: localRoutes)
        let remoteDriver = SessionDeliveryDriver(session: remoteSession, coordinator: remoteRoutes)
        let localChannels = LogicalDataChannelState(networkID: reference.networkID, localNodeID: reference.sourceNodeID, peerNodeID: reference.destinationNodeID)
        let remoteChannels = LogicalDataChannelState(networkID: reference.networkID, localNodeID: reference.destinationNodeID, peerNodeID: reference.sourceNodeID)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = NetworkProfileID()
        let context = ContextRecord(displayName: "Route replacement", knownNetworkIDs: [reference.networkID], attachedProfileIDs: [profile])
        let url = root.appendingPathComponent("channels.json")
        let store = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile, networkID: reference.networkID)
        let writer = LogicalChannelStoreWriter(state: localChannels, store: store)
        let remoteProfile = NetworkProfileID()
        let remoteContext = ContextRecord(displayName: "Route replacement peer", knownNetworkIDs: [reference.networkID], attachedProfileIDs: [remoteProfile])
        let remoteURL = root.appendingPathComponent("remote-channels.json")
        let remoteStore = try ContextChannelStore.open(fileURL: remoteURL, context: remoteContext, profileID: remoteProfile, networkID: reference.networkID)
        let remoteWriter = LogicalChannelStoreWriter(state: remoteChannels, store: remoteStore)
        await localChannels.setGranted(true); await remoteChannels.setGranted(true)
        let gate = LoopbackConfirmationGate()
        defer { Task { await gate.release() } }
        let gated = CompletionGatedTransport(base: first.client, gate: gate)
        let oldLocal = await AuthenticatedTransportRouteOwner(transport: gated, coordinator: localRoutes,
            driver: localDriver, capabilitySession: localSession, logicalChannelState: localChannels)
        let oldRemote = await AuthenticatedTransportRouteOwner(transport: first.server, coordinator: remoteRoutes,
            driver: remoteDriver, capabilitySession: remoteSession, logicalChannelState: remoteChannels)
        await oldLocal.setPermitted(true)
        await oldRemote.setPermitted(true)
        let gateDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !(await gate.entered), ContinuousClock.now < gateDeadline { try await Task.sleep(for: .milliseconds(10)) }
        guard await gate.entered else {
            Issue.record("Confirmation did not reach completion gate")
            await gate.release()
            await oldLocal.setPermitted(false); await oldRemote.setPermitted(false)
            return
        }
        let oldReadyDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await oldRemote.logicalChannelCapabilityStatus() != .available(2), ContinuousClock.now < oldReadyDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await oldRemote.logicalChannelCapabilityStatus() == .available(2))
        let oldChannel = try await oldRemote.openLogicalDataChannel()
        #expect(await remoteChannels.status(channel: oldChannel) == .opening)
        firstConnections.client.cancel(); firstConnections.server.cancel()
        await oldLocal.setPermitted(false)
        await oldRemote.setPermitted(false)
        #expect(await oldLocal.logicalChannelCapabilityStatus() == .inactive)
        #expect(await remoteChannels.status(channel: oldChannel) == .closedUnconfirmed)
        #expect(await localChannels.status(channel: oldChannel) == nil)
        let secondConnections = try await fixture.connectLoopback()
        defer { secondConnections.client.cancel(); secondConnections.server.cancel() }
        let second = try await fixture.authenticate(secondConnections)
        let newLocal = await AuthenticatedTransportRouteOwner(transport: second.client, coordinator: localRoutes,
            driver: localDriver, capabilitySession: localSession, logicalChannelState: localChannels,
            logicalChannelDataSink: { _, _ in _ = await writer.drain() })
        let newRemote = await AuthenticatedTransportRouteOwner(transport: second.server, coordinator: remoteRoutes,
            driver: remoteDriver, capabilitySession: remoteSession, logicalChannelState: remoteChannels,
            logicalChannelDataSink: { _, _ in _ = await remoteWriter.drain() })
        await newLocal.setPermitted(true)
        await newRemote.setPermitted(true)
        await gate.release()
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < deadline {
            let left = await newLocal.logicalChannelCapabilityStatus()
            let right = await newRemote.logicalChannelCapabilityStatus()
            if left == .available(2), right == .available(2) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await oldLocal.logicalChannelCapabilityStatus() == .inactive)
        #expect(await newLocal.logicalChannelCapabilityStatus() == .available(2))
        #expect(await newRemote.logicalChannelCapabilityStatus() == .available(2))
        #expect(await remoteChannels.status(channel: oldChannel) == .closedUnconfirmed)
        #expect(await localChannels.status(channel: oldChannel) == nil)
        await #expect(throws: LogicalDataChannelState.Failure.invalidState) { try await newRemote.reconcileLogicalDataChannel(oldChannel) }
        let firstFresh = try await newRemote.openLogicalDataChannel(), secondFresh = try await newRemote.openLogicalDataChannel()
        let freshDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < freshDeadline {
            if await remoteChannels.status(channel: firstFresh) == .open, await remoteChannels.status(channel: secondFresh) == .open { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await remoteChannels.status(channel: firstFresh) == .open)
        try #require(await remoteChannels.status(channel: secondFresh) == .open)
        try await newRemote.sendLogicalData(Data("fresh one".utf8), channel: firstFresh)
        try await newRemote.sendLogicalData(Data("fresh two".utf8), channel: secondFresh)
        try await newLocal.sendLogicalData(Data("reply one".utf8), channel: firstFresh)
        try await newLocal.sendLogicalData(Data("reply two".utf8), channel: secondFresh)
        let dataDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < dataDeadline {
            if try await store.snapshot().count == 2, try await remoteStore.snapshot().count == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let received = try await store.snapshot()
        let replies = try await remoteStore.snapshot()
        #expect(received.count == 2)
        #expect(received.contains { $0.channelID == firstFresh && $0.body == Data("fresh one".utf8) })
        #expect(received.contains { $0.channelID == secondFresh && $0.body == Data("fresh two".utf8) })
        #expect(received.allSatisfy { $0.networkID == reference.networkID && $0.sourceNodeID == reference.destinationNodeID && $0.channelID != oldChannel })
        #expect(replies.count == 2)
        #expect(replies.contains { $0.channelID == firstFresh && $0.body == Data("reply one".utf8) })
        #expect(replies.contains { $0.channelID == secondFresh && $0.body == Data("reply two".utf8) })
        #expect(replies.allSatisfy { $0.networkID == reference.networkID && $0.sourceNodeID == reference.sourceNodeID && $0.channelID != oldChannel })
        #expect(await localChannels.status(channel: oldChannel) == nil)
        await newLocal.setPermitted(false); await newRemote.setPermitted(false)
        await second.client.close(); await second.server.close()
        await writer.retire()
        await remoteWriter.retire()
        let reopened = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile, networkID: reference.networkID)
        #expect(try await reopened.snapshot() == received)
        await reopened.retire()
        let reopenedRemote = try ContextChannelStore.open(fileURL: remoteURL, context: remoteContext, profileID: remoteProfile, networkID: reference.networkID)
        #expect(try await reopenedRemote.snapshot() == replies)
        await reopenedRemote.retire()
    }

    @Test("Early channel open while a LAN confirmation return is delayed", .timeLimit(.minutes(1)), arguments: [false, true])
    func earlyOpenWithDelayedLANConfirmation(holdPastDeadline: Bool) async throws {
        let fixture = try Fixture(loopbackOnly: true)
        defer { fixture.cancel() }
        let connections = try await fixture.connectLoopback()
        defer { connections.client.cancel(); connections.server.cancel() }
        let transports = try await fixture.authenticate(connections)
        let reference = fixture.envelope(), network = reference.networkID, session = reference.sessionID
        let left = reference.sourceNodeID, right = reference.destinationNodeID
        let leftSession = BeakrNetSession(id: session, networkID: network, localNodeID: left, remoteNodeID: right, state: .active)
        let rightSession = BeakrNetSession(id: session, networkID: network, localNodeID: right, remoteNodeID: left, state: .active)
        let leftRoutes = PeerRouteCoordinator(networkID: network, remoteNodeID: right), rightRoutes = PeerRouteCoordinator(networkID: network, remoteNodeID: left)
        let leftState = LogicalDataChannelState(networkID: network, localNodeID: left, peerNodeID: right)
        let rightState = LogicalDataChannelState(networkID: network, localNodeID: right, peerNodeID: left)
        await leftState.setGranted(true); await rightState.setGranted(true)
        let gate = LoopbackConfirmationGate(), inbox = CapabilityLoopbackInbox()
        defer { Task { await gate.release() } }
        let gated = CompletionGatedTransport(base: transports.client, gate: gate)
        let leftOwner = await AuthenticatedTransportRouteOwner(transport: gated, coordinator: leftRoutes,
            driver: SessionDeliveryDriver(session: leftSession, coordinator: leftRoutes), incomingEnvelopeSink: { await inbox.record($0) },
            capabilitySession: leftSession, logicalChannelState: leftState)
        let capture = ChannelFrameCapture(base: transports.server)
        let rightOwner = await AuthenticatedTransportRouteOwner(transport: capture, coordinator: rightRoutes,
            driver: SessionDeliveryDriver(session: rightSession, coordinator: rightRoutes), capabilitySession: rightSession, logicalChannelState: rightState)
        await leftOwner.setPermitted(true); await rightOwner.setPermitted(true)
        let readyDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < readyDeadline {
            if await gate.entered, await rightOwner.logicalChannelCapabilityStatus() == .available(2) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard await gate.entered, await rightOwner.logicalChannelCapabilityStatus() == .available(2) else {
            Issue.record("Confirmation did not reach the expected gated state")
            await gate.release(); await leftOwner.setPermitted(false); await rightOwner.setPermitted(false); return
        }
        #expect(await leftOwner.logicalChannelCapabilityStatus() == .negotiating)
        let channel = try await rightOwner.openLogicalDataChannel()
        #expect(await rightState.status(channel: channel) == .opening)
        if holdPastDeadline {
            let deadline = ContinuousClock.now.advanced(by: .seconds(7))
            while ContinuousClock.now < deadline {
                if await leftOwner.logicalChannelCapabilityStatus() == .unavailable, await rightState.status(channel: channel) == .closedUnconfirmed { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(await leftOwner.logicalChannelCapabilityStatus() == .unavailable)
            #expect(await rightState.status(channel: channel) == .closedUnconfirmed)
        }
        await gate.release()
        let marker = BeakrNetEnvelope(networkID: network, sessionID: session, sourceNodeID: right, destinationNodeID: left,
            sequenceNumber: 99, channel: .data, deliveryPolicy: .init(durability: .ephemeral),
            payloadType: "integration.ordinary", payload: Data("marker".utf8), createdAt: reference.createdAt)
        try await transports.server.send(marker)
        let markerDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await inbox.ordinaryCount < 1, ContinuousClock.now < markerDeadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await inbox.ordinaryIDs == [marker.messageID])
        if holdPastDeadline {
            #expect(await leftState.status(channel: channel) == nil)
            #expect(await rightState.status(channel: channel) == .closedUnconfirmed)
            #expect(await rightOwner.logicalChannelCapabilityStatus() == .available(2))
        } else {
            let openDeadline = ContinuousClock.now.advanced(by: .seconds(3))
            while await rightState.status(channel: channel) != .open, ContinuousClock.now < openDeadline { try await Task.sleep(for: .milliseconds(10)) }
            #expect(await leftState.status(channel: channel) == .open)
            #expect(await rightState.status(channel: channel) == .open)
        }
        await leftOwner.setPermitted(false); await rightOwner.setPermitted(false)
        await transports.client.close(); await transports.server.close()
        if holdPastDeadline {
            let oldOpen = try #require(await capture.openEnvelope)
            let newConnections = try await fixture.connectLoopback()
            defer { newConnections.client.cancel(); newConnections.server.cancel() }
            let replacement = try await fixture.authenticate(newConnections)
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: root) }
            let profile = NetworkProfileID()
            let context = ContextRecord(displayName: "Timeout recovery", knownNetworkIDs: [network], attachedProfileIDs: [profile])
            let url = root.appendingPathComponent("channels.json")
            let store = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile, networkID: network)
            let writer = LogicalChannelStoreWriter(state: leftState, store: store)
            let newLeft = await AuthenticatedTransportRouteOwner(transport: replacement.client, coordinator: leftRoutes,
                driver: SessionDeliveryDriver(session: leftSession, coordinator: leftRoutes), incomingEnvelopeSink: { await inbox.record($0) },
                capabilitySession: leftSession, logicalChannelState: leftState, logicalChannelDataSink: { _, _ in _ = await writer.drain() })
            let newRight = await AuthenticatedTransportRouteOwner(transport: replacement.server, coordinator: rightRoutes,
                driver: SessionDeliveryDriver(session: rightSession, coordinator: rightRoutes), capabilitySession: rightSession, logicalChannelState: rightState)
            await newLeft.setPermitted(true); await newRight.setPermitted(true)
            let replacementDeadline = ContinuousClock.now.advanced(by: .seconds(3))
            while ContinuousClock.now < replacementDeadline {
                if await newLeft.logicalChannelCapabilityStatus() == .available(2), await newRight.logicalChannelCapabilityStatus() == .available(2) { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(await newLeft.logicalChannelCapabilityStatus() == .available(2))
            try #require(await newRight.logicalChannelCapabilityStatus() == .available(2))
            await #expect(throws: LogicalDataChannelState.Failure.invalidState) { try await newRight.reconcileLogicalDataChannel(channel) }
            let staleID = MessageID()
            try await replacement.server.send(BeakrNetEnvelope(messageID: staleID, networkID: network, sessionID: session,
                sourceNodeID: right, destinationNodeID: left, sequenceNumber: 100, channel: .data,
                deliveryPolicy: .init(durability: .ephemeral), payloadType: oldOpen.payloadType, payload: oldOpen.payload, createdAt: reference.createdAt))
            let nextMarker = BeakrNetEnvelope(networkID: network, sessionID: session, sourceNodeID: right, destinationNodeID: left,
                sequenceNumber: 101, channel: .data, deliveryPolicy: .init(durability: .ephemeral),
                payloadType: "integration.ordinary", payload: Data("replacement marker".utf8), createdAt: reference.createdAt)
            try await replacement.server.send(nextMarker)
            let replayDeadline = ContinuousClock.now.advanced(by: .seconds(3))
            while await inbox.ordinaryCount < 2, ContinuousClock.now < replayDeadline { try await Task.sleep(for: .milliseconds(10)) }
            #expect(await inbox.ordinaryIDs == [marker.messageID, nextMarker.messageID])
            #expect(await leftSession.diagnosticHistory.contains { if case .envelopeAccepted(let id, _) = $0 { id == staleID } else { false } })
            #expect(await leftState.status(channel: channel) == nil)
            let first = try await newRight.openLogicalDataChannel(), second = try await newRight.openLogicalDataChannel()
            let freshDeadline = ContinuousClock.now.advanced(by: .seconds(3))
            while ContinuousClock.now < freshDeadline {
                if await rightState.status(channel: first) == .open, await rightState.status(channel: second) == .open { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(await rightState.status(channel: first) == .open)
            try #require(await rightState.status(channel: second) == .open)
            #expect(await rightState.status(channel: channel) == .closedUnconfirmed)
            try await newRight.sendLogicalData(Data("first after timeout".utf8), channel: first)
            try await newRight.sendLogicalData(Data("second after timeout".utf8), channel: second)
            let saveDeadline = ContinuousClock.now.advanced(by: .seconds(3))
            while try await store.snapshot().count < 2, ContinuousClock.now < saveDeadline { try await Task.sleep(for: .milliseconds(10)) }
            let records = try await store.snapshot()
            #expect(records.count == 2)
            #expect(records.contains { $0.channelID == first && $0.body == Data("first after timeout".utf8) })
            #expect(records.contains { $0.channelID == second && $0.body == Data("second after timeout".utf8) })
            await newLeft.setPermitted(false); await newRight.setPermitted(false)
            await replacement.client.close(); await replacement.server.close()
            await writer.retire()
            let reopened = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile, networkID: network)
            #expect(try await reopened.snapshot() == records)
            await reopened.retire()
        }
    }

    @Test("Authenticated LAN capability exchange preserves ordinary delivery", .timeLimit(.minutes(1)), arguments: [false, true])
    func capabilityNegotiationOnLoopback(silentPeer: Bool) async throws {
        let fixture = try Fixture(loopbackOnly: true)
        defer { fixture.cancel() }
        let connections = try await fixture.connectLoopback()
        defer { connections.client.cancel(); connections.server.cancel() }
        let transports = try await fixture.authenticate(connections)
        let reference = fixture.envelope()
        let localSession = BeakrNetSession(id: reference.sessionID, networkID: reference.networkID,
            localNodeID: reference.sourceNodeID, remoteNodeID: reference.destinationNodeID, state: .active)
        let remoteSession = BeakrNetSession(id: reference.sessionID, networkID: reference.networkID,
            localNodeID: reference.destinationNodeID, remoteNodeID: reference.sourceNodeID, state: .active)
        let localRoutes = PeerRouteCoordinator(networkID: reference.networkID, remoteNodeID: reference.destinationNodeID)
        let remoteRoutes = PeerRouteCoordinator(networkID: reference.networkID, remoteNodeID: reference.sourceNodeID)
        let received = CapabilityLoopbackInbox()
        let localOwner = await AuthenticatedTransportRouteOwner(transport: transports.client, coordinator: localRoutes,
            driver: SessionDeliveryDriver(session: localSession, coordinator: localRoutes), capabilitySession: localSession)
        let remoteOwner = await AuthenticatedTransportRouteOwner(transport: transports.server, coordinator: remoteRoutes,
            driver: SessionDeliveryDriver(session: remoteSession, coordinator: remoteRoutes),
            incomingEnvelopeSink: { await received.record($0) }, capabilitySession: silentPeer ? nil : remoteSession)
        await localOwner.setPermitted(true)
        await remoteOwner.setPermitted(true)
        let first = BeakrNetEnvelope(networkID: reference.networkID, sessionID: reference.sessionID,
            sourceNodeID: reference.sourceNodeID, destinationNodeID: reference.destinationNodeID,
            sequenceNumber: 1, channel: .data, deliveryPolicy: .init(durability: .ephemeral),
            payloadType: "integration.ordinary", payload: Data("before".utf8), createdAt: reference.createdAt)
        try await transports.client.send(first)
        let deadline = ContinuousClock.now.advanced(by: .seconds(7))
        while ContinuousClock.now < deadline {
            let status = await localOwner.logicalChannelCapabilityStatus()
            if (silentPeer && status == .unavailable) || (!silentPeer && status == .available(2)) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await localOwner.logicalChannelCapabilityStatus() == (silentPeer ? .unavailable : .available(2)))
        if !silentPeer { #expect(await remoteOwner.logicalChannelCapabilityStatus() == .available(2)) }
        let second = BeakrNetEnvelope(networkID: reference.networkID, sessionID: reference.sessionID,
            sourceNodeID: reference.sourceNodeID, destinationNodeID: reference.destinationNodeID,
            sequenceNumber: 2, channel: .data, deliveryPolicy: .init(durability: .ephemeral),
            payloadType: "integration.ordinary", payload: Data("after".utf8), createdAt: reference.createdAt)
        try await transports.client.send(second)
        let deliveryDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await received.ordinaryCount < 2, ContinuousClock.now < deliveryDeadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await received.ordinaryIDs == [first.messageID, second.messageID])
        await localOwner.setPermitted(false)
        await remoteOwner.setPermitted(false)
        await transports.client.close()
        await transports.server.close()
    }

    @Test("Loopback TLS refuses invalid client credentials before admitting a message",
          .timeLimit(.minutes(1)), arguments: InvalidClientCredential.allCases)
    func rejectsInvalidCredentialOnLoopback(_ scenario: InvalidClientCredential) async throws {
        let fixture = try Fixture(loopbackOnly: true, invalidClient: scenario)
        defer { fixture.cancel() }
        let connections = try await fixture.connectLoopback()
        defer { connections.client.cancel(); connections.server.cancel() }
        try await fixture.verifyRejectedClient(connections, expected: scenario.expectedError)
    }

    @Test("Loopback TLS reconnect retries an accepted message once after its acknowledgement is lost",
          .timeLimit(.minutes(1)))
    func lostAcknowledgementOnLoopback() async throws {
        let fixture = try Fixture(loopbackOnly: true)
        defer { fixture.cancel() }
        let firstConnections = try await fixture.connectLoopback()
        defer { firstConnections.client.cancel(); firstConnections.server.cancel() }
        let first = try await fixture.authenticate(firstConnections)
        let envelope = fixture.envelope()
        let sender = BeakrNetSession(id: envelope.sessionID, networkID: envelope.networkID,
                                    localNodeID: envelope.sourceNodeID, remoteNodeID: envelope.destinationNodeID,
                                    state: .active, now: envelope.createdAt)
        let receiver = BeakrNetSession(id: envelope.sessionID, networkID: envelope.networkID,
                                      localNodeID: envelope.destinationNodeID, remoteNodeID: envelope.sourceNodeID,
                                      state: .active, now: envelope.createdAt)
        let routes = PeerRouteCoordinator(networkID: envelope.networkID, remoteNodeID: envelope.destinationNodeID)
        let driver = SessionDeliveryDriver(session: sender, coordinator: routes, clock: { envelope.createdAt })
        let receiverRoutes = PeerRouteCoordinator(networkID: envelope.networkID, remoteNodeID: envelope.sourceNodeID)
        let receiverDriver = SessionDeliveryDriver(session: receiver, coordinator: receiverRoutes, clock: { envelope.createdAt })
        let firstGeneration = await register(first.client, routes: routes, driver: driver)
        let firstReceiverGeneration = await register(first.server, routes: receiverRoutes, driver: receiverDriver)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("outgoing.json")
        let store = try await PersistentDataState.open(fileURL: file, now: envelope.createdAt)
        try await store.enqueue(envelope, now: envelope.createdAt)

        guard case .sent(_, let attempts) = try await driver.deliver(envelope) else {
            Issue.record("Initial TLS send failed"); return
        }
        #expect(attempts == 1)
        let received = try await receive(first.server)
        #expect(received == envelope)
        let accepted = try #require(try await receiverDriver.receive(
            received, receivedOn: first.server.id, generation: firstReceiverGeneration
        ))
        #expect(accepted.acceptance == .accepted)
        #expect(accepted.acknowledgement != nil)
        // Deterministically lose the acknowledgement after acceptance: close the
        // real connection before writing its acknowledgement frame.
        firstConnections.server.cancel()
        let lost = try await receiveOrEnd(first.client)
        #expect(lost == nil)
        #expect(await sender.pendingDelivery(for: envelope.messageID)?.attemptCount == 1)
        let reopened = try await PersistentDataState.open(fileURL: file, now: envelope.createdAt)
        let pending = try await reopened.pending(now: envelope.createdAt)
        #expect(pending == [envelope])
        let retry = try #require(pending.first)
        await driver.unregister(transportID: first.client.id, generation: firstGeneration)
        await receiverDriver.unregister(transportID: first.server.id, generation: firstReceiverGeneration)
        _ = await routes.removeCandidate(transportID: first.client.id, generation: firstGeneration, reason: .connectionFailed)
        _ = await receiverRoutes.removeCandidate(transportID: first.server.id, generation: firstReceiverGeneration, reason: .connectionFailed)
        await first.client.close()
        await first.server.close()

        let secondConnections = try await fixture.connectLoopback()
        defer { secondConnections.client.cancel(); secondConnections.server.cancel() }
        let second = try await fixture.authenticate(secondConnections)
        let secondGeneration = await register(second.client, routes: routes, driver: driver)
        let secondReceiverGeneration = await register(second.server, routes: receiverRoutes, driver: receiverDriver)
        guard case .sent(_, let retryAttempts) = try await driver.deliver(retry) else {
            Issue.record("Reconnected TLS send failed"); return
        }
        #expect(retryAttempts == 2)
        let duplicateEnvelope = try await receive(second.server)
        #expect(duplicateEnvelope == envelope)
        let duplicate = try #require(try await receiverDriver.receive(
            duplicateEnvelope, receivedOn: second.server.id, generation: secondReceiverGeneration
        ))
        #expect(duplicate.acceptance == .duplicate)
        let acknowledgement = try #require(duplicate.acknowledgement)
        let acknowledgementEnvelope = BeakrNetEnvelope(
            networkID: envelope.networkID, sessionID: envelope.sessionID,
            sourceNodeID: envelope.destinationNodeID, destinationNodeID: envelope.sourceNodeID,
            sequenceNumber: 1, channel: .control,
            deliveryPolicy: .init(durability: .ephemeral),
            payloadType: DeliveryAcknowledgement.payloadType,
            payload: try JSONEncoder().encode(acknowledgement), createdAt: envelope.createdAt
        )
        try await second.server.send(acknowledgementEnvelope)
        let acknowledgementReceived = try await receive(second.client)
        #expect(acknowledgementReceived == acknowledgementEnvelope)
        let decoded = try JSONDecoder().decode(DeliveryAcknowledgement.self, from: acknowledgementReceived.payload)
        #expect(!(await driver.acknowledge(decoded, receivedOn: first.client.id, generation: firstGeneration)))
        let cleared = await driver.acknowledge(decoded, receivedOn: second.client.id, generation: secondGeneration)
        try #require(cleared)
        // Test-host bridge to disk; product app acknowledgement wiring is separate.
        #expect(try await reopened.acknowledge(decoded.messageID))
        #expect(await sender.pendingDelivery(for: envelope.messageID) == nil)
        let finalStore = try await PersistentDataState.open(fileURL: file, now: envelope.createdAt)
        #expect(try await finalStore.pending(now: envelope.createdAt).isEmpty)
        let history = await receiver.diagnosticHistory
        #expect(history.filter { if case .envelopeAccepted = $0 { true } else { false } }.count == 1)
        #expect(history.filter { if case .duplicateRejected = $0 { true } else { false } }.count == 1)
        await second.client.close()
        await second.server.close()
        print("E11 message TLS: two connections, two sends with identical envelope, one acceptance, one duplicate, acknowledgement returned over TLS, durable queue empty")
    }

    private func register(_ transport: LANTransport, routes: PeerRouteCoordinator,
                          driver: SessionDeliveryDriver) async -> UInt64 {
        let generation = await routes.beginCandidate(transportID: transport.id, kind: .local,
                                                     capabilities: transport.capabilities)
        #expect(await routes.candidateAuthenticated(transportID: transport.id, generation: generation))
        #expect(await routes.candidateReady(transportID: transport.id, generation: generation))
        await driver.register(transport, generation: generation)
        return generation
    }

    private func receive(_ transport: LANTransport) async throws -> BeakrNetEnvelope {
        let envelope = try await receiveOrEnd(transport)
        return try #require(envelope)
    }

    private func receiveOrEnd(_ transport: LANTransport) async throws -> BeakrNetEnvelope? {
        try await withThrowingTaskGroup(of: BeakrNetEnvelope?.self) { group in
            group.addTask { await transport.receive() }
            group.addTask {
                try await Task.sleep(for: .seconds(5))
                await transport.close()
                throw IntegrationError.timedOut
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw IntegrationError.streamEnded }
            return result
        }
    }

    @Test("Bonjour, TLS, authenticated handshake, framing, and path-loss diagnostics")
    func loopbackLifecycle() async throws {
        let fixture = try Fixture()
        defer { fixture.cancel() }
        let connections = try await fixture.connect()
        defer {
            connections.client.cancel()
            connections.server.cancel()
        }
        let transports = try await fixture.authenticate(connections)
        let envelope = fixture.envelope()

        try await transports.client.send(envelope)
        #expect(await transports.server.receive() == envelope)

        connections.server.cancel()
        #expect(await transports.client.receive() == nil)
        let diagnostic = try await fixture.diagnostics.next(
            where: { if case .pathLost = $0 { true } else { false } },
            timeout: .seconds(5)
        )
        if case .pathLost = diagnostic {} else {
            Issue.record("Expected path-loss diagnostic")
        }

        await transports.client.close()
        await transports.server.close()
    }
}

private actor CapabilityLoopbackInbox {
    private(set) var ordinaryIDs: [MessageID] = []
    var ordinaryCount: Int { ordinaryIDs.count }
    func record(_ envelope: BeakrNetEnvelope) -> Bool {
        guard envelope.payloadType == "integration.ordinary" else { return false }
        ordinaryIDs.append(envelope.messageID)
        return true
    }
}

private actor LoopbackChannelData {
    private(set) var values: [UUID: [Data]] = [:]
    func record(_ channel: UUID, _ body: Data) { values[channel, default: []].append(body) }
}

private struct MixedPeerInput: Codable {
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

private struct RestartPeerInput: Codable {
    let peer: MixedPeerInput
    let previousChannel: UUID?
    let replayIDs: [MessageID]?
    let pidPath: String
    let storePath: String
    let context: ContextRecord
    let profileID: NetworkProfileID
}

/// Fixture-only queue drain; notification and retry lifecycle are not production wiring.
private actor ProofChannelPersistence {
    let store: ContextChannelStore
    let network: NetworkID
    let peer: NodeID
    private(set) var failed = false

    init(store: ContextChannelStore, network: NetworkID, peer: NodeID) {
        self.store = store; self.network = network; self.peer = peer
    }

    func drain(_ state: LogicalDataChannelState) async {
        for item in await state.committedData() {
            do {
                let value = ContextChannelRecord(networkID: network, sourceNodeID: peer, channelID: item.channelID,
                    messageID: item.messageID, body: item.body, receivedAt: Date())
                _ = try await store.record(value, authenticatedPeer: peer)
                await state.removeCommittedData(channel: item.channelID, message: item.messageID)
            } catch { failed = true; return }
        }
    }
}

private actor ChannelFrameCapture: BeakrNetTransport, RevocationSnapshotConsumer {
    nonisolated var revocationConsumerID: TransportID { id }
    nonisolated let id: TransportID
    nonisolated let kind: TransportKind
    nonisolated let capabilities: TransportCapabilities
    private let base: LANTransport
    private(set) var openEnvelope: BeakrNetEnvelope?
    private(set) var dataEnvelope: BeakrNetEnvelope?
    private(set) var reconcileEnvelope: BeakrNetEnvelope?

    init(base: LANTransport) {
        self.base = base
        id = base.id; kind = base.kind; capabilities = base.capabilities
    }
    func send(_ envelope: BeakrNetEnvelope) async throws {
        if openEnvelope == nil, let frame = try? LogicalDataChannelCodec().decode(envelope: envelope), case .open = frame.message {
            openEnvelope = envelope
        }
        if dataEnvelope == nil, let frame = try? LogicalDataChannelCodec().decode(envelope: envelope), case .data = frame.message {
            dataEnvelope = envelope
        }
        if reconcileEnvelope == nil, let frame = try? LogicalDataChannelCodec().decode(envelope: envelope), case .reconcile = frame.message {
            reconcileEnvelope = envelope
        }
        try await base.send(envelope)
    }
    func receive() async -> BeakrNetEnvelope? { await base.receive() }
    func installRevocationSnapshot(_ snapshot: CredentialRevocationSnapshot) async throws { try await base.installRevocationSnapshot(snapshot) }
    func close() async { await base.close() }
}

@Suite("Channel restart subprocess", .enabled(if: ProcessInfo.processInfo.environment["BEAKR_CHANNEL_RESTART_INPUT"] != nil))
private struct ChannelRestartPeer {
    @Test("Receive channel after process start", .timeLimit(.minutes(1)))
    func receiveAfterStart() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["BEAKR_CHANNEL_RESTART_INPUT"])
        let input = try JSONDecoder().decode(RestartPeerInput.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        try Data(String(ProcessInfo.processInfo.processIdentifier).utf8).write(to: URL(fileURLWithPath: input.pidPath), options: .atomic)
        let peer = input.peer
        let identity = try NodeIdentity(privateKeyRepresentation: peer.privateKey)
        let port = try #require(NWEndpoint.Port(rawValue: peer.port))
        let connection = NetworkBonjourConnection(connection: NWConnection(host: "127.0.0.1", port: port,
            using: try RelayTLSConfiguration.parameters(preSharedKey: Data(repeating: 0x42, count: 32))))
        defer { connection.cancel() }
        let events = Events<BonjourConnectionState>()
        connection.start { events.record($0) }
        _ = try await events.next(where: { $0 == .ready }, timeout: .seconds(5))
        let certificate = BonjourPeerCertificate(derRepresentation: peer.peerDER, publicKeyRepresentation: peer.peerKey)
        let config = LANTransportConfiguration(identity: identity, credential: peer.credential,
            trustedAuthorityPublicKey: peer.authorityKey, networkID: peer.network, environment: "integration",
            revocationSnapshot: peer.snapshot, localCertificateDER: peer.localDER,
            localCertificatePublicKey: identity.publicKeyRepresentation,
            capabilities: TransportCapabilities(maximumEnvelopeBytes: 512_000, preservesOrder: true,
                supportsImmediateDelivery: true, supportsQueuedDelivery: true, supportsBackgroundDelivery: false),
            now: { Date(timeIntervalSince1970: 2_000_000_000) })
        let transport = try await LANTransport.authenticate(connection: TestCertificateConnection(base: connection, certificate: certificate),
            role: .initiator, expectedPeerNodeID: peer.peerID, advertisementNonce: Data(repeating: 0xa5, count: 32), configuration: config)
        let session = BeakrNetSession(id: peer.session, networkID: peer.network, localNodeID: identity.nodeID, remoteNodeID: peer.peerID, state: .active)
        let routes = PeerRouteCoordinator(networkID: peer.network, remoteNodeID: peer.peerID)
        let state = LogicalDataChannelState(networkID: peer.network, localNodeID: identity.nodeID, peerNodeID: peer.peerID)
        await state.setGranted(true)
        let store = try ContextChannelStore.open(fileURL: URL(fileURLWithPath: input.storePath), context: input.context,
            profileID: input.profileID, networkID: peer.network)
        let persistence = ProofChannelPersistence(store: store, network: peer.network, peer: peer.peerID)
        if input.previousChannel != nil {
            let earlier = try await store.snapshot()
            #expect(Set(earlier.map(\.body)) == Set([Data("first one".utf8), Data("first two".utf8)]))
        }
        let received = LoopbackChannelData()
        let owner = await AuthenticatedTransportRouteOwner(transport: transport, coordinator: routes,
            driver: SessionDeliveryDriver(session: session, coordinator: routes), capabilitySession: session,
            logicalChannelState: state, logicalChannelDataSink: { channel, body in
                await persistence.drain(state)
                await received.record(channel, body)
            })
        await owner.setPermitted(true)
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while await received.values.count < 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let values = await received.values
        #expect(values.count == 2)
        let prefix = input.previousChannel == nil ? "first" : "fresh"
        #expect(Set(values.values.flatMap { $0 }) == Set([Data("\(prefix) one".utf8), Data("\(prefix) two".utf8)]))
        #expect(await persistence.failed == false)
        #expect(await state.committedData().isEmpty)
        if let old = input.previousChannel { #expect(await state.status(channel: old) == nil) }
        if let replayIDs = input.replayIDs {
            let history = await session.diagnosticHistory
            for replayID in replayIDs {
                #expect(history.contains { if case .envelopeAccepted(let id, _) = $0 { id == replayID } else { false } })
            }
        }
        await owner.setPermitted(false)
        await transport.close()
    }
}

private actor MixedCurrentInbox {
    private(set) var bodies: [String] = []
    func record(_ envelope: BeakrNetEnvelope) -> Bool {
        guard let message = try? DataCodec().decode(envelope: envelope),
              let body = String(data: message.body, encoding: .utf8) else { return false }
        bodies.append(body)
        return true
    }
}

private actor MixedPersistentInbox {
    private let state: PersistentDataState
    private(set) var bodies: [String] = []
    init(state: PersistentDataState) { self.state = state }
    func record(_ envelope: BeakrNetEnvelope) async -> Bool {
        guard let message = try? DataCodec().decode(envelope: envelope),
              message.operation.namespace == "beakr", message.operation.name == "text-message",
              let body = String(data: message.body, encoding: .utf8) else { return false }
        do {
            try await state.record(StoredDataResult(messageID: envelope.messageID, idempotencyKey: message.idempotencyKey,
                                                    response: message, completedAt: Date(timeIntervalSince1970: 2_000_000_000)))
        } catch { return false }
        bodies.append(body)
        return true
    }
}

private actor LoopbackConfirmationGate {
    private(set) var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async {
        entered = true
        await withCheckedContinuation { continuation = $0 }
    }
    func release() { continuation?.resume(); continuation = nil }
}

private actor CompletionGatedTransport: BeakrNetTransport {
    nonisolated let id: TransportID
    nonisolated let kind: TransportKind
    nonisolated let capabilities: TransportCapabilities
    private let base: LANTransport
    private let gate: LoopbackConfirmationGate

    init(base: LANTransport, gate: LoopbackConfirmationGate) {
        self.base = base
        self.gate = gate
        id = base.id
        kind = base.kind
        capabilities = base.capabilities
    }

    func send(_ envelope: BeakrNetEnvelope) async throws {
        try await base.send(envelope)
        if case .confirmation = try? LogicalChannelCapabilityCodec().decode(envelope: envelope) {
            await gate.wait()
        }
    }
    func receive() async -> BeakrNetEnvelope? { await base.receive() }
    func close() async { await base.close() }
}

enum InvalidClientCredential: CaseIterable, Sendable {
    case expired, revoked, wrongAuthority

    var expectedError: LANHandshakeError {
        switch self {
        case .expired: .expiredCredential
        case .revoked: .revokedCredential
        case .wrongAuthority: .invalidCredential
        }
    }
}

private final class Fixture: @unchecked Sendable {
    struct Connections: Sendable {
        let client: NetworkBonjourConnection
        let server: NetworkBonjourConnection
    }

    struct Transports: Sendable {
        let client: LANTransport
        let server: LANTransport
    }

    let diagnostics = Events<LANTransportDiagnostic>()
    private let browserEvents = Events<BonjourBrowserEvent>()
    private let listenerEvents = Events<BonjourListenerEvent>()
    private let registry = NetworkBonjourEndpointRegistry()
    private let authority = CredentialAuthority()
    private let networkID = NetworkID(
        rawValue: UUID(uuidString: "A1100000-0000-4000-8000-000000000001")!
    )
    private let clientIdentity = NodeIdentity()
    private let serverIdentity = NodeIdentity()
    private let now = Date(timeIntervalSince1970: 2_000_000_000)
    private let nonce = Data(repeating: 0xa5, count: 32)
    private let psk = Data(repeating: 0x42, count: 32)
    private let browser: NetworkBonjourBrowser
    private let listener: NetworkBonjourListener
    private let factory: NetworkBonjourConnectionFactory
    private let clientConfiguration: LANTransportConfiguration
    private let serverConfiguration: LANTransportConfiguration
    private let clientCertificate: BonjourPeerCertificate
    private let serverCertificate: BonjourPeerCertificate
    private var loopbackPort: UInt16?

    func revocationDistributor() async throws -> RevocationSnapshotDistributor {
        let fixedNow = now
        let distributor = RevocationSnapshotDistributor(trustedAuthorityPublicKey: authority.publicKeyRepresentation, now: { fixedNow })
        _ = try await distributor.publish(clientConfiguration.revocationSnapshot)
        return distributor
    }

    init(loopbackOnly: Bool = false, invalidClient: InvalidClientCredential? = nil) throws {
        let clientAuthority = invalidClient == .wrongAuthority ? CredentialAuthority() : authority
        let clientCredential = try clientAuthority.issue(
            nodeID: clientIdentity.nodeID,
            nodePublicKey: clientIdentity.publicKeyRepresentation,
            networkID: networkID,
            environment: "integration",
            validity: 3_600,
            serviceScopes: ["lan"],
            now: invalidClient == .expired ? now.addingTimeInterval(-7_200) : now
        )
        let serverCredential = try authority.issue(
            nodeID: serverIdentity.nodeID,
            nodePublicKey: serverIdentity.publicKeyRepresentation,
            networkID: networkID,
            environment: "integration",
            validity: 3_600,
            serviceScopes: ["lan"],
            now: now
        )
        let revocations = invalidClient == .revoked ? [CredentialRevocation(
            credentialID: clientCredential.claims.credentialID,
            revokedAtMilliseconds: Int64(now.timeIntervalSince1970 * 1_000),
            reason: "Disposable loopback rejection test"
        )] : []
        let snapshot = try authority.issueRevocationSnapshot(revocations: revocations, now: now)
        let clientDER = Data("integration-client-certificate".utf8)
        let serverDER = Data("integration-server-certificate".utf8)
        clientCertificate = BonjourPeerCertificate(
            derRepresentation: clientDER,
            publicKeyRepresentation: clientIdentity.publicKeyRepresentation
        )
        serverCertificate = BonjourPeerCertificate(
            derRepresentation: serverDER,
            publicKeyRepresentation: serverIdentity.publicKeyRepresentation
        )
        let capabilities = TransportCapabilities(
            maximumEnvelopeBytes: 512_000,
            preservesOrder: true,
            supportsImmediateDelivery: true,
            supportsQueuedDelivery: true,
            supportsBackgroundDelivery: false
        )
        clientConfiguration = LANTransportConfiguration(
            identity: clientIdentity,
            credential: clientCredential,
            trustedAuthorityPublicKey: authority.publicKeyRepresentation,
            networkID: networkID,
            environment: "integration",
            revocationSnapshot: snapshot,
            localCertificateDER: clientDER,
            localCertificatePublicKey: clientIdentity.publicKeyRepresentation,
            capabilities: capabilities,
            now: { [now] in now }
        )
        serverConfiguration = LANTransportConfiguration(
            identity: serverIdentity,
            credential: serverCredential,
            trustedAuthorityPublicKey: authority.publicKeyRepresentation,
            networkID: networkID,
            environment: "integration",
            revocationSnapshot: snapshot,
            localCertificateDER: serverDER,
            localCertificatePublicKey: serverIdentity.publicKeyRepresentation,
            capabilities: capabilities,
            now: { [now] in now }
        )

        let serviceType = "_beakrtest._tcp"
        if loopbackOnly {
            let parameters = try RelayTLSConfiguration.parameters(preSharedKey: psk)
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            listener = NetworkBonjourListener(listener: try NWListener(using: parameters))
        } else {
            listener = try NetworkBonjourListener(
                parameters: RelayTLSConfiguration.parameters(preSharedKey: psk),
                serviceName: "beakr-\(UUID().uuidString)",
                serviceType: serviceType,
                metadata: BonjourDiscoveryMetadata(
                    protocolMajorVersion: TransportCapabilities.currentProtocolVersion,
                    nodeIDHint: serverIdentity.nodeID,
                    advertisementNonce: nonce
                )
            )
        }
        browser = NetworkBonjourBrowser(
            serviceType: serviceType,
            parameters: .tcp,
            registry: registry
        )
        factory = NetworkBonjourConnectionFactory(registry: registry) { [psk] in
            try! RelayTLSConfiguration.parameters(preSharedKey: psk)
        }
    }

    func connect() async throws -> Connections {
        listener.start { [listenerEvents] in listenerEvents.record($0) }
        browser.start { [browserEvents] in browserEvents.record($0) }
        _ = try await listenerEvents.next(
            where: { if case .state(.ready) = $0 { true } else { false } },
            timeout: .seconds(10)
        )
        let expectedNodeID = serverIdentity.nodeID
        let discovered = try await browserEvents.next(
            where: { event in
                guard case .added(let advertisement) = event,
                      let metadata = try? BonjourMetadataParser.parse(advertisement.txtRecord) else { return false }
                return metadata.nodeIDHint == expectedNodeID
            },
            timeout: .seconds(15)
        )
        guard case .added(let advertisement) = discovered,
              let client = try factory.makeConnection(to: advertisement.endpointID)
                as? NetworkBonjourConnection else {
            throw IntegrationError.unexpectedEvent
        }
        let clientStates = Events<BonjourConnectionState>()
        client.start { clientStates.record($0) }
        let accepted = try await listenerEvents.next(
            where: { if case .connection = $0 { true } else { false } },
            timeout: .seconds(10)
        )
        guard case .connection(let connection) = accepted,
              let server = connection as? NetworkBonjourConnection else {
            throw IntegrationError.unexpectedEvent
        }
        let serverStates = Events<BonjourConnectionState>()
        server.start { serverStates.record($0) }
        _ = try await clientStates.next(where: { $0 == .ready }, timeout: .seconds(10))
        _ = try await serverStates.next(where: { $0 == .ready }, timeout: .seconds(10))
        return Connections(client: client, server: server)
    }

    func externalPeerInput(session: SessionID, reverseRoles: Bool) async throws -> MixedPeerInput {
        if loopbackPort == nil {
            listener.start { [listenerEvents] in listenerEvents.record($0) }
            let ready = try await listenerEvents.next(where: { if case .state(.ready) = $0 { true } else { false } }, timeout: .seconds(5))
            guard case .state(.ready(let candidatePort)) = ready, let port = candidatePort else { throw IntegrationError.unexpectedEvent }
            loopbackPort = port
        }
        let port = try #require(loopbackPort)
        return MixedPeerInput(reverseRoles: reverseRoles, port: port, privateKey: clientIdentity.privateKeyRepresentation,
            credential: clientConfiguration.credential, authorityKey: authority.publicKeyRepresentation,
            network: networkID, snapshot: clientConfiguration.revocationSnapshot,
            localDER: clientCertificate.derRepresentation, peerDER: serverCertificate.derRepresentation,
            peerKey: serverIdentity.publicKeyRepresentation, peerID: serverIdentity.nodeID, session: session)
    }

    func acceptExternalPeer() async throws -> NetworkBonjourConnection {
        let accepted = try await listenerEvents.next(where: { if case .connection = $0 { true } else { false } }, timeout: .seconds(10))
        guard case .connection(let connection) = accepted, let server = connection as? NetworkBonjourConnection else { throw IntegrationError.unexpectedEvent }
        let states = Events<BonjourConnectionState>()
        server.start { states.record($0) }
        _ = try await states.next(where: { $0 == .ready }, timeout: .seconds(5))
        return server
    }

    func authenticateExternalPeer(_ connection: NetworkBonjourConnection, reverseRoles: Bool) async throws -> LANTransport {
        try await LANTransport.authenticate(connection: TestCertificateConnection(base: connection, certificate: clientCertificate),
            role: reverseRoles ? .initiator : .acceptor, expectedPeerNodeID: clientIdentity.nodeID, advertisementNonce: nonce, configuration: serverConfiguration)
    }

    func connectLoopback() async throws -> Connections {
        if loopbackPort == nil {
            listener.start { [listenerEvents] in listenerEvents.record($0) }
            let ready = try await listenerEvents.next(
                where: { if case .state(.ready) = $0 { true } else { false } }, timeout: .seconds(5)
            )
            guard case .state(.ready(let port)) = ready else { throw IntegrationError.unexpectedEvent }
            loopbackPort = port
        }
        let port = try #require(loopbackPort)
        let endpointPort = try #require(NWEndpoint.Port(rawValue: port))
        let client = NetworkBonjourConnection(connection: NWConnection(
            host: "127.0.0.1", port: endpointPort,
            using: try RelayTLSConfiguration.parameters(preSharedKey: psk)
        ))
        let clientStates = Events<BonjourConnectionState>()
        client.start { clientStates.record($0) }
        do {
            let accepted = try await listenerEvents.next(
                where: { if case .connection = $0 { true } else { false } }, timeout: .seconds(5)
            )
            guard case .connection(let connection) = accepted,
                  let server = connection as? NetworkBonjourConnection else { throw IntegrationError.unexpectedEvent }
            let serverStates = Events<BonjourConnectionState>()
            server.start { serverStates.record($0) }
            do {
                _ = try await clientStates.next(where: { $0 == .ready }, timeout: .seconds(5))
                _ = try await serverStates.next(where: { $0 == .ready }, timeout: .seconds(5))
                return Connections(client: client, server: server)
            } catch { server.cancel(); throw error }
        } catch { client.cancel(); throw error }
    }

    func authenticate(_ pair: Connections) async throws -> Transports {
        let client = TestCertificateConnection(base: pair.client, certificate: serverCertificate)
        let server = TestCertificateConnection(base: pair.server, certificate: clientCertificate)
        async let clientTransport = LANTransport.authenticate(
            connection: client,
            role: .initiator,
            expectedPeerNodeID: serverIdentity.nodeID,
            advertisementNonce: nonce,
            configuration: clientConfiguration,
            diagnosticSink: { [diagnostics] in diagnostics.record($0) }
        )
        async let serverTransport = LANTransport.authenticate(
            connection: server,
            role: .acceptor,
            expectedPeerNodeID: clientIdentity.nodeID,
            advertisementNonce: nonce,
            configuration: serverConfiguration,
            diagnosticSink: { [diagnostics] in diagnostics.record($0) }
        )
        return try await Transports(client: clientTransport, server: serverTransport)
    }

    func verifyRejectedClient(_ pair: Connections, expected: LANHandshakeError) async throws {
        // Queue an application frame directly behind the proof, before the peer's
        // admission decision. TLS is real; certificate metadata is a fixture seam.
        let client = TestCertificateConnection(base: pair.client, certificate: serverCertificate,
                                              frameAfterProof: try JSONEncoder().encode(envelope()))
        let server = TestCertificateConnection(base: pair.server, certificate: clientCertificate)
        let deadline = Task {
            do { try await Task.sleep(for: .seconds(5)) }
            catch { return }
            pair.client.cancel()
            pair.server.cancel()
        }
        defer { deadline.cancel() }
        let clientTask = Task {
            do {
                let transport = try await LANTransport.authenticate(
                    connection: client, role: .initiator, expectedPeerNodeID: serverIdentity.nodeID,
                    advertisementNonce: nonce, configuration: clientConfiguration)
                await transport.close()
            } catch {
                // Only the receiver's precise rejection is acceptance evidence.
            }
        }
        do {
            let transport = try await LANTransport.authenticate(
                connection: server, role: .acceptor, expectedPeerNodeID: clientIdentity.nodeID,
                advertisementNonce: nonce, configuration: serverConfiguration,
                diagnosticSink: { [diagnostics] in diagnostics.record($0) })
            Issue.record("Receiver admitted an invalid credential")
            await transport.close()
        } catch {
            #expect(error as? LANHandshakeError == expected)
        }
        await clientTask.value
        let failure = try await diagnostics.next(where: {
            if case .authenticationFailed(let id, _) = $0 { id == pair.server.id } else { false }
        }, timeout: .seconds(2))
        if case .authenticationFailed(_, let reason) = failure {
            #expect(reason == String(describing: expected))
        }
        #expect(server.receivedFrameCount == 2)
        #expect(client.attemptedPayload)
        print("Negative trust loopback: \(expected), receiver read hello/proof only, no admitted transport")
    }

    func envelope() -> BeakrNetEnvelope {
        BeakrNetEnvelope(
            networkID: networkID,
            sessionID: SessionID(),
            sourceNodeID: clientIdentity.nodeID,
            destinationNodeID: serverIdentity.nodeID,
            sequenceNumber: 1,
            deliveryPolicy: .init(durability: .durable, expiresAt: now.addingTimeInterval(60)),
            payloadType: "integration.message",
            payload: Data("real-network-frame".utf8),
            createdAt: now
        )
    }

    func cancel() {
        browser.cancel()
        listener.cancel()
        registry.removeAll()
    }
}

private final class TestCertificateConnection: BonjourConnection, @unchecked Sendable {
    let id: UUID
    private let base: NetworkBonjourConnection
    private let certificate: BonjourPeerCertificate
    private let frameAfterProof: Data?
    private let lock = NSLock()
    private var frameCount = 0
    private var payloadAttempt = false
    var receivedFrameCount: Int { lock.withLock { frameCount } }
    var attemptedPayload: Bool { lock.withLock { payloadAttempt } }

    init(base: NetworkBonjourConnection, certificate: BonjourPeerCertificate, frameAfterProof: Data? = nil) {
        self.base = base
        self.certificate = certificate
        self.frameAfterProof = frameAfterProof
        id = base.id
    }

    func start(stateHandler: @escaping @Sendable (BonjourConnectionState) -> Void) {
        base.start(stateHandler: stateHandler)
    }
    func sendFrame(_ data: Data) async throws {
        try await base.sendFrame(data)
        if let frameAfterProof, case .proof = try LANHandshakeWireCodec.decode(data) {
            lock.withLock { payloadAttempt = true }
            // A peer closing immediately after rejection can fail this write.
            try? await base.sendFrame(frameAfterProof)
        }
    }
    func receiveFrame(maximumBytes: Int) async throws -> Data {
        let frame = try await base.receiveFrame(maximumBytes: maximumBytes)
        lock.withLock { frameCount += 1 }
        return frame
    }
    func peerCertificate() throws -> BonjourPeerCertificate { certificate }
    func cancel() { base.cancel() }
}

private final class Events<Element: Sendable>: @unchecked Sendable {
    private let stream: AsyncStream<Element>
    private let continuation: AsyncStream<Element>.Continuation

    init() {
        (stream, continuation) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
    }

    func record(_ element: Element) {
        continuation.yield(element)
    }

    func next(
        where predicate: @escaping @Sendable (Element) -> Bool,
        timeout: Duration
    ) async throws -> Element {
        try await withThrowingTaskGroup(of: Element.self) { group in
            group.addTask { [stream] in
                for await element in stream where predicate(element) { return element }
                throw IntegrationError.streamEnded
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw IntegrationError.timedOut
            }
            let result = try await group.next()!
            group.cancelAll()
            return result
        }
    }
}

private enum IntegrationError: Error {
    case streamEnded
    case timedOut
    case unexpectedEvent
}
#endif
