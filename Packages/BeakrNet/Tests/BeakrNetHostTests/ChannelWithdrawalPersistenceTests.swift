import Foundation
import Testing
import BeakrNetCore
import BeakrNetData
import BeakrNetHost

@Suite("Channel withdrawal persistence")
struct ChannelWithdrawalPersistenceTests {
    @Test("Suspended channel snapshot follows reconciliation and withdrawal")
    func suspendedChannelSnapshot() async throws {
        let network = NetworkID(), peer = NodeID(), route = UUID(), replacement = UUID()
        let first = UUID(), second = UUID()
        let state = LogicalDataChannelState(networkID: network, localNodeID: NodeID(), peerNodeID: peer)
        await state.setGranted(true)
        try await state.attach(route: route)
        for channel in [first, second] {
            _ = try await state.receive(.open(channel: channel, request: UUID()), network: network, peer: peer, route: route)
        }
        #expect(await state.channelStatuses() == [first: .open, second: .open])
        #expect(await state.suspendedChannels().isEmpty)
        try await state.disconnect(route: route)
        #expect(await state.channelStatuses() == [first: .suspended, second: .suspended])
        #expect(await state.suspendedChannels() == Set([first, second]))
        try await state.attach(route: replacement)
        _ = try await state.reconcile(channel: first, route: replacement)
        #expect(await state.channelStatuses() == [first: .reconciling, second: .suspended])
        #expect(await state.suspendedChannels() == Set([second]))
        await state.setGranted(false)
        #expect(await state.suspendedChannels().isEmpty)
        #expect(await state.channelStatuses() == [first: .closedUnconfirmed, second: .closedUnconfirmed])
        #expect(await state.status(channel: first) == .closedUnconfirmed)
        #expect(await state.status(channel: second) == .closedUnconfirmed)
    }

    @Test("A renewed grant requires a fresh channel")
    func renewedGrantRequiresFreshChannel() async throws {
        let network = NetworkID()
        let peer = NodeID()
        let route = UUID()
        let oldChannel = UUID()
        let oldRequest = UUID()
        let state = LogicalDataChannelState(networkID: network, localNodeID: NodeID(), peerNodeID: peer)
        await state.setGranted(true)
        try await state.attach(route: route)
        _ = try await state.receive(.open(channel: oldChannel, request: oldRequest), network: network, peer: peer, route: route)

        await state.setGranted(false)
        await state.setGranted(true)
        #expect(await state.status(channel: oldChannel) == .closedUnconfirmed)
        await #expect(throws: LogicalDataChannelState.Failure.invalidState) {
            try await state.receive(.data(channel: oldChannel, message: UUID(), body: Data("old".utf8)),
                                    network: network, peer: peer, route: route)
        }
        let replay = try await state.receive(.open(channel: oldChannel, request: oldRequest),
                                             network: network, peer: peer, route: route)
        #expect(replay.response == .rejected(channel: oldChannel, request: oldRequest, reason: .conflict))

        let freshChannel = UUID()
        let freshRequest = UUID()
        let opened = try await state.receive(.open(channel: freshChannel, request: freshRequest),
                                             network: network, peer: peer, route: route)
        #expect(opened.response == .opened(channel: freshChannel, request: freshRequest))
        let received = try await state.receive(.data(channel: freshChannel, message: UUID(), body: Data("fresh".utf8)),
                                               network: network, peer: peer, route: route)
        #expect(received.data == Data("fresh".utf8))
        #expect(await state.committedData().map(\.body) == [Data("fresh".utf8)])
    }

    @Test("Withdrawal rejects later data while committed data remains available to store")
    func withdrawalPreservesCommittedData() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        let network = NetworkID()
        let profile = NetworkProfileID()
        let peer = NodeID()
        let route = UUID()
        let channel = UUID()
        let message = UUID()
        let context = ContextRecord(displayName: "Fixture", knownNetworkIDs: [network], attachedProfileIDs: [profile])
        let state = LogicalDataChannelState(networkID: network, localNodeID: NodeID(), peerNodeID: peer)
        await state.setGranted(true)
        try await state.attach(route: route)
        _ = try await state.receive(.open(channel: channel, request: UUID()), network: network, peer: peer, route: route)
        _ = try await state.receive(.data(channel: channel, message: message, body: Data("committed".utf8)),
                                    network: network, peer: peer, route: route)

        await state.setGranted(false)
        await #expect(throws: LogicalDataChannelState.Failure.unauthorized) {
            try await state.receive(.data(channel: channel, message: UUID(), body: Data("rejected".utf8)),
                                    network: network, peer: peer, route: route)
        }

        let url = root.appendingPathComponent("records.json")
        let store = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile, networkID: network)
        let writer = LogicalChannelStoreWriter(state: state, store: store)
        #expect(await writer.drain() == .saved(1))
        #expect(await state.committedData().isEmpty)
        await writer.retire()

        let reopened = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile, networkID: network)
        let records = try await reopened.snapshot()
        #expect(records.count == 1)
        #expect(records.first?.messageID == message)
        #expect(records.first?.body == Data("committed".utf8))
        await reopened.retire()
    }
}
