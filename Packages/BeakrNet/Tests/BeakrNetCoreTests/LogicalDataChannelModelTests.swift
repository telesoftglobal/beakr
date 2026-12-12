import Foundation
import Testing
@testable import BeakrNetCore

/// Test-only lifecycle model. It does not send envelopes or authenticate peers.
private actor LogicalDataChannelModel {
    enum Failure: Error, Equatable {
        case wrongNetwork, unauthorized, capacity, unknownOrClosed, payloadTooLarge
    }
    struct Channel: Sendable {
        let network: NetworkID
        let creator: NodeID
        let peer: NodeID
        var open = true
        var messages: [Data] = []
    }
    private let network: NetworkID
    private let allowed: Set<NodeID>
    private var channels: [UUID: Channel] = [:]
    private let maximumChannels = 2
    private let maximumMessages = 2
    private let maximumBytes = 32

    init(network: NetworkID, allowed: Set<NodeID>) {
        self.network = network
        self.allowed = allowed
    }

    func create(id: UUID, network: NetworkID, creator: NodeID, peer: NodeID) throws {
        guard network == self.network else { throw Failure.wrongNetwork }
        guard creator != peer, allowed.contains(creator), allowed.contains(peer) else { throw Failure.unauthorized }
        if let existing = channels[id] {
            guard existing.open, existing.network == network, existing.creator == creator, existing.peer == peer else {
                throw Failure.unknownOrClosed
            }
            return
        }
        guard channels.count < maximumChannels else { throw Failure.capacity }
        channels[id] = Channel(network: network, creator: creator, peer: peer)
    }

    func send(_ payload: Data, channel id: UUID, network: NetworkID, sender: NodeID) throws {
        guard network == self.network else { throw Failure.wrongNetwork }
        guard var channel = channels[id], channel.open else { throw Failure.unknownOrClosed }
        guard allowed.contains(sender), sender == channel.creator || sender == channel.peer else { throw Failure.unauthorized }
        guard payload.count <= maximumBytes else { throw Failure.payloadTooLarge }
        guard channel.messages.count < maximumMessages else { throw Failure.capacity }
        channel.messages.append(payload)
        channels[id] = channel
    }

    func close(_ id: UUID, requester: NodeID) throws {
        guard var channel = channels[id], channel.open else { throw Failure.unknownOrClosed }
        guard requester == channel.creator, allowed.contains(requester) else { throw Failure.unauthorized }
        channel.open = false
        channels[id] = channel
    }

    func messages(_ id: UUID) -> [Data]? { channels[id]?.messages }
}

@Suite("Proposed ephemeral logical Data channel model")
struct LogicalDataChannelModelTests {
    @Test("Two bounded channels remain isolated and restart closed")
    func twoChannels() async throws {
        let network = NetworkID(), first = NodeID(), second = NodeID(), outsider = NodeID()
        let a = UUID(), b = UUID()
        let model = LogicalDataChannelModel(network: network, allowed: [first, second])
        try await model.create(id: a, network: network, creator: first, peer: second)
        try await model.create(id: a, network: network, creator: first, peer: second)
        try await model.create(id: b, network: network, creator: first, peer: second)
        await #expect(throws: LogicalDataChannelModel.Failure.capacity) {
            try await model.create(id: UUID(), network: network, creator: first, peer: second)
        }
        try await model.send(Data("one".utf8), channel: a, network: network, sender: first)
        try await model.send(Data("two".utf8), channel: b, network: network, sender: second)
        await #expect(throws: LogicalDataChannelModel.Failure.unauthorized) {
            try await model.send(Data(), channel: a, network: network, sender: outsider)
        }
        await #expect(throws: LogicalDataChannelModel.Failure.wrongNetwork) {
            try await model.send(Data(), channel: a, network: NetworkID(), sender: first)
        }
        await #expect(throws: LogicalDataChannelModel.Failure.payloadTooLarge) {
            try await model.send(Data(count: 33), channel: a, network: network, sender: first)
        }
        await #expect(throws: LogicalDataChannelModel.Failure.unauthorized) { try await model.close(a, requester: second) }
        try await model.close(a, requester: first)
        await #expect(throws: LogicalDataChannelModel.Failure.unknownOrClosed) {
            try await model.send(Data(), channel: a, network: network, sender: first)
        }
        try await model.send(Data("three".utf8), channel: b, network: network, sender: first)
        #expect(await model.messages(a) == [Data("one".utf8)])
        #expect(await model.messages(b) == [Data("two".utf8), Data("three".utf8)])
        let restarted = LogicalDataChannelModel(network: network, allowed: [first, second])
        await #expect(throws: LogicalDataChannelModel.Failure.unknownOrClosed) {
            try await restarted.send(Data(), channel: b, network: network, sender: first)
        }
        try await restarted.create(id: UUID(), network: network, creator: first, peer: second)
    }
}
