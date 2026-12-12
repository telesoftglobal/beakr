import Foundation
import Testing
import BeakrNetCore
@testable import BeakrNetHost

private actor StateDeliveryGate {
    private(set) var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async { entered = true; await withCheckedContinuation { continuation = $0 } }
    func release() { continuation?.resume(); continuation = nil }
}

@Suite("Network-scoped ephemeral Data channel state")
struct LogicalDataChannelStateTests {
    @Test("Prepared requests cannot be admitted after their channel state changes")
    func staleOperationAdmission() async throws {
        let network = NetworkID(), local = NodeID(), peer = NodeID(), route = UUID()
        let state = LogicalDataChannelState(networkID: network, localNodeID: local, peerNodeID: peer)
        await state.setGranted(true); try await state.attach(route: route)
        let (expiredID, expiredOpen) = try await state.open(route: route)
        guard case .open(_, let expiredRequest) = expiredOpen else { Issue.record("Expected open"); return }
        try await state.submissionFailed(channel: expiredID, request: expiredRequest, route: route)
        await #expect(throws: LogicalDataChannelState.Failure.invalidState) { try await state.admitSubmission(route: route, message: expiredOpen) }
        let (channel, open) = try await state.open(route: route)
        guard case .open(_, let request) = open else { Issue.record("Expected open"); return }
        let admitted = try await state.admitSubmission(route: route, message: open)
        await state.finishSubmission(admitted)
        _ = try await state.receive(.opened(channel: channel, request: request), network: network, peer: peer, route: route)
        let data = try await state.send(Data("pending".utf8), channel: channel, route: route)
        let close = try await state.close(channel: channel, route: route)
        await #expect(throws: LogicalDataChannelState.Failure.invalidState) { try await state.admitSubmission(route: route, message: data) }
        let closeToken = try await state.admitSubmission(route: route, message: close)
        await state.finishSubmission(closeToken)
        guard case .close(_, let closeRequest) = close else { Issue.record("Expected close"); return }
        _ = try await state.receive(.closed(channel: channel, request: closeRequest), network: network, peer: peer, route: route)
        await #expect(throws: LogicalDataChannelState.Failure.invalidState) { try await state.admitSubmission(route: route, message: close) }
        let (reconnectID, reconnectOpen) = try await state.open(route: route)
        guard case .open(_, let reconnectRequest) = reconnectOpen else { Issue.record("Expected open"); return }
        _ = try await state.receive(.opened(channel: reconnectID, request: reconnectRequest), network: network, peer: peer, route: route)
        try await state.disconnect(route: route)
        let newRoute = UUID()
        try await state.attach(route: newRoute)
        let reconcile = try await state.reconcile(channel: reconnectID, route: newRoute)
        try await state.reconciliationFailed(channel: reconnectID, route: newRoute)
        await #expect(throws: LogicalDataChannelState.Failure.invalidState) { try await state.admitSubmission(route: newRoute, message: reconcile) }
    }
    @Test("Outbound admission is ordered with withdrawal and disconnect", arguments: [false, true])
    func outboundAdmission(disconnect: Bool) async throws {
        let state = LogicalDataChannelState(networkID: NetworkID(), localNodeID: NodeID(), peerNodeID: NodeID())
        let route = UUID()
        await state.setGranted(true)
        try await state.attach(route: route)
        let admitted = try await state.admitSubmission(route: route)
        if disconnect { try await state.disconnect(route: route) } else { await state.setGranted(false) }
        if disconnect {
            await #expect(throws: LogicalDataChannelState.Failure.unavailable) { try await state.admitSubmission(route: route) }
        } else {
            await #expect(throws: LogicalDataChannelState.Failure.unauthorized) { try await state.admitSubmission(route: route) }
        }
        // Completion remains valid after withdrawal; it says nothing about remote receipt.
        await state.finishSubmission(admitted)
        if disconnect {
            let replacement = UUID()
            try await state.attach(route: replacement)
            await #expect(throws: LogicalDataChannelState.Failure.staleRoute) { try await state.admitSubmission(route: route) }
            let next = try await state.admitSubmission(route: replacement)
            await state.finishSubmission(next)
        }
    }

    @Test("In-flight outbound admissions remain bounded across route replacement")
    func boundedOutboundAdmissions() async throws {
        let state = LogicalDataChannelState(networkID: NetworkID(), localNodeID: NodeID(), peerNodeID: NodeID())
        let route = UUID(), replacement = UUID()
        await state.setGranted(true)
        try await state.attach(route: route)
        var tokens: [UUID] = []
        for _ in 0..<64 { tokens.append(try await state.admitSubmission(route: route)) }
        try await state.disconnect(route: route)
        try await state.attach(route: replacement)
        await #expect(throws: LogicalDataChannelState.Failure.capacity) { try await state.admitSubmission(route: replacement) }
        await state.finishSubmission(try #require(tokens.first))
        let next = try await state.admitSubmission(route: replacement)
        await state.finishSubmission(next)
    }

    @Test("Paused outbound admission observes withdrawal and disconnect", arguments: [false, true], [false, true])
    func pausedOutboundAdmission(disconnect: Bool, admitFirst: Bool) async throws {
        let state = LogicalDataChannelState(networkID: NetworkID(), localNodeID: NodeID(), peerNodeID: NodeID())
        let route = UUID(), gate = StateDeliveryGate()
        await state.setGranted(true)
        try await state.attach(route: route)
        let task = Task {
            if admitFirst {
                let token = try await state.admitSubmission(route: route)
                await gate.wait()
                await state.finishSubmission(token)
            } else {
                await gate.wait()
                let token = try await state.admitSubmission(route: route)
                await state.finishSubmission(token)
            }
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !(await gate.entered), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        guard await gate.entered else { Issue.record("Submission did not reach gate"); await gate.release(); _ = try? await task.value; return }
        if disconnect { try await state.disconnect(route: route) } else { await state.setGranted(false) }
        await gate.release()
        if admitFirst { try await task.value }
        else if disconnect { await #expect(throws: LogicalDataChannelState.Failure.unavailable) { try await task.value } }
        else { await #expect(throws: LogicalDataChannelState.Failure.unauthorized) { try await task.value } }
    }

    @Test("Withdrawal or disconnect before admission prevents commitment", arguments: [false, true])
    func stoppedBeforeCommit(disconnect: Bool) async throws {
        let network = NetworkID(), a = NodeID(), b = NodeID(), route = UUID(), channel = UUID()
        let receiver = LogicalDataChannelState(networkID: network, localNodeID: b, peerNodeID: a)
        await receiver.setGranted(true); try await receiver.attach(route: route)
        _ = try await receiver.receive(.open(channel: channel, request: UUID()), network: network, peer: a, route: route)
        let gate = StateDeliveryGate()
        let incoming = Task {
            await gate.wait()
            return try await receiver.receive(.data(channel: channel, message: UUID(), body: Data("late".utf8)),
                                              network: network, peer: a, route: route)
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !(await gate.entered), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        guard await gate.entered else { Issue.record("Delivery did not reach gate"); await gate.release(); _ = try? await incoming.value; return }
        if disconnect { try await receiver.disconnect(route: route) } else { await receiver.setGranted(false) }
        await gate.release()
        if disconnect {
            await #expect(throws: LogicalDataChannelState.Failure.unavailable) { try await incoming.value }
        } else {
            await #expect(throws: LogicalDataChannelState.Failure.unauthorized) { try await incoming.value }
        }
        #expect(await receiver.committedData().isEmpty)
    }

    @Test("Commit is serialized with grant withdrawal and disconnect", arguments: [false, true])
    func commitmentBoundary(disconnect: Bool) async throws {
        let network = NetworkID(), a = NodeID(), b = NodeID(), route = UUID()
        let receiver = LogicalDataChannelState(networkID: network, localNodeID: b, peerNodeID: a)
        await receiver.setGranted(true)
        try await receiver.attach(route: route)
        let channel = UUID(), request = UUID(), firstID = UUID(), laterID = UUID()
        _ = try await receiver.receive(.open(channel: channel, request: request), network: network, peer: a, route: route)
        let first = LogicalDataChannelMessage.data(channel: channel, message: firstID, body: Data("committed".utf8))
        #expect(try await receiver.receive(first, network: network, peer: a, route: route).data == Data("committed".utf8))
        if disconnect { try await receiver.disconnect(route: route) } else { await receiver.setGranted(false) }
        let later = LogicalDataChannelMessage.data(channel: channel, message: laterID, body: Data("late".utf8))
        if disconnect {
            await #expect(throws: LogicalDataChannelState.Failure.unavailable) { try await receiver.receive(later, network: network, peer: a, route: route) }
        } else {
            await #expect(throws: LogicalDataChannelState.Failure.unauthorized) { try await receiver.receive(later, network: network, peer: a, route: route) }
        }
        let committed = await receiver.committedData()
        #expect(committed.count == 1)
        #expect(committed.first?.messageID == firstID)
        #expect(committed.first?.body == Data("committed".utf8))
        #expect(await receiver.removeCommittedData(channel: channel, message: firstID))
        #expect(!(await receiver.removeCommittedData(channel: channel, message: firstID)))
    }

    @Test("Full committed queue rejects without marking a message seen")
    func boundedCommit() async throws {
        let network = NetworkID(), a = NodeID(), b = NodeID(), route = UUID(), channel = UUID()
        let receiver = LogicalDataChannelState(networkID: network, localNodeID: b, peerNodeID: a)
        await receiver.setGranted(true); try await receiver.attach(route: route)
        _ = try await receiver.receive(.open(channel: channel, request: UUID()), network: network, peer: a, route: route)
        let body = Data(count: LogicalDataChannelCodec.maximumBodyBytes)
        var firstID: UUID?
        for _ in 0..<16 {
            let id = UUID()
            if firstID == nil { firstID = id }
            _ = try await receiver.receive(.data(channel: channel, message: id, body: body), network: network, peer: a, route: route)
        }
        let pending = UUID()
        let message = LogicalDataChannelMessage.data(channel: channel, message: pending, body: body)
        await #expect(throws: LogicalDataChannelState.Failure.capacity) { try await receiver.receive(message, network: network, peer: a, route: route) }
        #expect(await receiver.committedData().count == 16)
        let storedFirst = try #require(firstID)
        #expect(await receiver.removeCommittedData(channel: channel, message: storedFirst))
        #expect(try await receiver.receive(message, network: network, peer: a, route: route).data == body)
        #expect(await receiver.committedData().count == 16)
    }

    @Test("Two channels exchange isolated data, reconnect and close independently")
    func twoChannels() async throws {
        let network = NetworkID(), a = NodeID(), b = NodeID(), routeA = UUID(), routeB = UUID()
        let left = LogicalDataChannelState(networkID: network, localNodeID: a, peerNodeID: b)
        let right = LogicalDataChannelState(networkID: network, localNodeID: b, peerNodeID: a)
        await #expect(throws: LogicalDataChannelState.Failure.unauthorized) { try await left.attach(route: routeA) }
        await left.setGranted(true); await right.setGranted(true)
        try await left.attach(route: routeA); try await right.attach(route: routeB)
        let (first, firstOpen) = try await left.open(route: routeA)
        let (second, secondOpen) = try await left.open(route: routeA)
        await #expect(throws: LogicalDataChannelState.Failure.capacity) { try await left.open(route: routeA) }
        for request in [firstOpen, secondOpen] {
            let received = try await right.receive(request, network: network, peer: a, route: routeB)
            let response = try #require(received.response)
            _ = try await left.receive(response, network: network, peer: b, route: routeA)
        }
        let firstData = try await left.send(Data("first".utf8), channel: first, route: routeA)
        #expect(try await right.receive(firstData, network: network, peer: a, route: routeB).data == Data("first".utf8))
        #expect(try await right.receive(firstData, network: network, peer: a, route: routeB).data == nil)
        let secondData = try await right.send(Data("second".utf8), channel: second, route: routeB)
        #expect(try await left.receive(secondData, network: network, peer: b, route: routeA).data == Data("second".utf8))
        await #expect(throws: LogicalDataChannelState.Failure.wrongNetwork) { try await right.receive(firstData, network: NetworkID(), peer: a, route: routeB) }
        await #expect(throws: LogicalDataChannelState.Failure.wrongPeer) { try await right.receive(firstData, network: network, peer: NodeID(), route: routeB) }
        try await left.disconnect(route: routeA); try await right.disconnect(route: routeB)
        let nextA = UUID(), nextB = UUID()
        try await left.attach(route: nextA); try await right.attach(route: nextB)
        await #expect(throws: LogicalDataChannelState.Failure.staleRoute) { try await left.send(Data(), channel: first, route: routeA) }
        await #expect(throws: LogicalDataChannelState.Failure.invalidState) { try await left.send(Data(), channel: first, route: nextA) }
        for channel in [first, second] {
            let request = try await left.reconcile(channel: channel, route: nextA)
            let received = try await right.receive(request, network: network, peer: a, route: nextB)
            _ = try await left.receive(try #require(received.response), network: network, peer: b, route: nextA)
        }
        let close = try await left.close(channel: first, route: nextA)
        guard case .open(_, let oldRequest) = firstOpen else { Issue.record("Expected open"); return }
        await #expect(throws: LogicalDataChannelState.Failure.invalidState) {
            try await left.submissionFailed(channel: first, request: oldRequest, route: nextA)
        }
        #expect(await left.status(channel: first) == .closing)
        let closeResult = try await right.receive(close, network: network, peer: a, route: nextB)
        _ = try await left.receive(try #require(closeResult.response), network: network, peer: b, route: nextA)
        #expect(await left.status(channel: first) == .closed)
        #expect(await right.status(channel: first) == .closed)
        #expect(await left.status(channel: second) == .open)
        _ = try await left.send(Data("still open".utf8), channel: second, route: nextA)
        await right.setGranted(false)
        #expect(await right.status(channel: second) == .closedUnconfirmed)
    }

    @Test("Missing remote state closes locally after reconciliation rejection")
    func remoteRestart() async throws {
        let network = NetworkID(), a = NodeID(), b = NodeID(), routeA = UUID(), routeB = UUID()
        let left = LogicalDataChannelState(networkID: network, localNodeID: a, peerNodeID: b)
        let right = LogicalDataChannelState(networkID: network, localNodeID: b, peerNodeID: a)
        await left.setGranted(true); await right.setGranted(true)
        try await left.attach(route: routeA); try await right.attach(route: routeB)
        let (id, request) = try await left.open(route: routeA)
        let opened = try await right.receive(request, network: network, peer: a, route: routeB)
        _ = try await left.receive(try #require(opened.response), network: network, peer: b, route: routeA)
        try await left.disconnect(route: routeA)
        let newA = UUID(), newB = UUID()
        try await left.attach(route: newA)
        let restarted = LogicalDataChannelState(networkID: network, localNodeID: b, peerNodeID: a)
        await restarted.setGranted(true); try await restarted.attach(route: newB)
        let reconciliation = try await left.reconcile(channel: id, route: newA)
        let result = try await restarted.receive(reconciliation, network: network, peer: a, route: newB)
        _ = try await left.receive(try #require(result.response), network: network, peer: b, route: newA)
        #expect(await left.status(channel: id) == .closedUnconfirmed)
        await #expect(throws: LogicalDataChannelState.Failure.invalidState) { try await left.send(Data(), channel: id, route: newA) }
    }
}
