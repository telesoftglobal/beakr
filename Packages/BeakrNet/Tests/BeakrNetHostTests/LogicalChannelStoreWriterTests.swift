import Foundation
import Testing
import BeakrNetCore
import BeakrNetData
@testable import BeakrNetHost

private actor WriterGate {
    private(set) var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async { entered = true; await withCheckedContinuation { continuation = $0 } }
    func waitOnce() async { if !entered { await wait() } }
    func release() { continuation?.resume(); continuation = nil }
}

@Suite("Logical channel store writer")
struct LogicalChannelStoreWriterTests {
    @Test("Saved records use the owned store and remain scoped to the writer peer")
    func savedRecordsArePeerScopedAcrossReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = NetworkID(), profile = NetworkProfileID(), peer = NodeID(), other = NodeID()
        let context = ContextRecord(displayName: "Test", knownNetworkIDs: [network], attachedProfileIDs: [profile])
        let url = root.appendingPathComponent("records.json")
        let store = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile, networkID: network)
        let first = ContextChannelRecord(networkID: network, sourceNodeID: peer, channelID: UUID(), messageID: UUID(), body: Data("visible".utf8), receivedAt: Date())
        let second = ContextChannelRecord(networkID: network, sourceNodeID: other, channelID: UUID(), messageID: UUID(), body: Data("other".utf8), receivedAt: Date())
        _ = try await store.record(first, authenticatedPeer: peer)
        _ = try await store.record(second, authenticatedPeer: other)
        let state = LogicalDataChannelState(networkID: network, localNodeID: NodeID(), peerNodeID: peer)
        let writer = LogicalChannelStoreWriter(state: state, store: store)
        #expect(try await writer.savedRecords() == [first])
        await writer.retire()
        await #expect(throws: ContextChannelStoreError.retired) { _ = try await writer.savedRecords() }
        let reopened = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile, networkID: network)
        let replacement = LogicalChannelStoreWriter(state: state, store: reopened)
        #expect(try await replacement.savedRecords() == [first])
        await replacement.retire()
    }

    @Test("Concurrent notifications rescan items committed after the first snapshot")
    func coalescedDrain() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = NetworkID(), profile = NetworkProfileID(), peer = NodeID(), route = UUID(), channel = UUID()
        let context = ContextRecord(displayName: "Test", knownNetworkIDs: [network], attachedProfileIDs: [profile])
        let state = LogicalDataChannelState(networkID: network, localNodeID: NodeID(), peerNodeID: peer)
        await state.setGranted(true); try await state.attach(route: route)
        _ = try await state.receive(.open(channel: channel, request: UUID()), network: network, peer: peer, route: route)
        _ = try await state.receive(.data(channel: channel, message: UUID(), body: Data("first".utf8)), network: network, peer: peer, route: route)
        let store = try ContextChannelStore.open(fileURL: root.appendingPathComponent("records.json"), context: context, profileID: profile, networkID: network)
        let gate = WriterGate()
        let writer = LogicalChannelStoreWriter(state: state, store: store, afterSnapshot: { await gate.waitOnce() })
        let draining = Task { await writer.drain() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !(await gate.entered), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        guard await gate.entered else { Issue.record("Drain did not reach gate"); await gate.release(); _ = await draining.value; return }
        _ = try await state.receive(.data(channel: channel, message: UUID(), body: Data("second".utf8)), network: network, peer: peer, route: route)
        #expect(await writer.drain() == .busy)
        #expect(await writer.drain() == .busy)
        await gate.release()
        #expect(await draining.value == .saved(2))
        #expect(await state.committedData().isEmpty)
        #expect(try await store.snapshot().map(\.body) == [Data("first".utf8), Data("second".utf8)])
        await writer.retire()
    }

    @Test("Retirement overtakes a drain paused after its snapshot")
    func retirementDuringDrain() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = NetworkID(), profile = NetworkProfileID(), peer = NodeID(), route = UUID(), channel = UUID()
        let context = ContextRecord(displayName: "Test", knownNetworkIDs: [network], attachedProfileIDs: [profile])
        let state = LogicalDataChannelState(networkID: network, localNodeID: NodeID(), peerNodeID: peer)
        await state.setGranted(true); try await state.attach(route: route)
        _ = try await state.receive(.open(channel: channel, request: UUID()), network: network, peer: peer, route: route)
        _ = try await state.receive(.data(channel: channel, message: UUID(), body: Data("retained".utf8)), network: network, peer: peer, route: route)
        let url = root.appendingPathComponent("records.json")
        let store = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile, networkID: network)
        let gate = WriterGate()
        let writer = LogicalChannelStoreWriter(state: state, store: store, afterSnapshot: { await gate.waitOnce() })
        let draining = Task { await writer.drain() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !(await gate.entered), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        guard await gate.entered else { Issue.record("Drain did not reach gate"); await gate.release(); _ = await draining.value; return }
        await writer.retire()
        let replacement = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile, networkID: network)
        await gate.release()
        #expect(await draining.value == .retired)
        #expect(try await replacement.snapshot().isEmpty)
        #expect(await state.committedData().map(\.body) == [Data("retained".utf8)])
        await replacement.retire()
    }

    @Test("Retirement rejects a delayed callback and protects replacement store", arguments: [false, true])
    func retirement(writeFirst: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = NetworkID(), profile = NetworkProfileID(), local = NodeID(), peer = NodeID(), route = UUID(), channel = UUID()
        let context = ContextRecord(displayName: "Test", knownNetworkIDs: [network], attachedProfileIDs: [profile])
        let url = root.appendingPathComponent("records.json")
        let state = LogicalDataChannelState(networkID: network, localNodeID: local, peerNodeID: peer)
        await state.setGranted(true); try await state.attach(route: route)
        _ = try await state.receive(.open(channel: channel, request: UUID()), network: network, peer: peer, route: route)
        _ = try await state.receive(.data(channel: channel, message: UUID(), body: Data("value".utf8)), network: network, peer: peer, route: route)
        let store = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile, networkID: network)
        let writer = LogicalChannelStoreWriter(state: state, store: store), gate = WriterGate()
        let task = Task {
            if writeFirst { _ = await writer.drain() }
            await gate.wait()
            return await writer.drain()
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !(await gate.entered), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        guard await gate.entered else { Issue.record("Callback did not reach gate"); await gate.release(); _ = await task.value; return }
        await writer.retire()
        let replacement = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile, networkID: network)
        await gate.release()
        #expect(await task.value == .retired)
        #expect(try await replacement.snapshot().map(\.body) == (writeFirst ? [Data("value".utf8)] : []))
        #expect(await state.committedData().count == (writeFirst ? 0 : 1))
    }

    @Test("A failed drain keeps its item for a replacement writer")
    func retry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = NetworkID(), profile = NetworkProfileID(), local = NodeID(), peer = NodeID(), route = UUID(), channel = UUID()
        let context = ContextRecord(displayName: "Test", knownNetworkIDs: [network], attachedProfileIDs: [profile])
        let url = root.appendingPathComponent("records.json")
        let state = LogicalDataChannelState(networkID: network, localNodeID: local, peerNodeID: peer)
        await state.setGranted(true); try await state.attach(route: route)
        _ = try await state.receive(.open(channel: channel, request: UUID()), network: network, peer: peer, route: route)
        _ = try await state.receive(.data(channel: channel, message: UUID(), body: Data("retry".utf8)), network: network, peer: peer, route: route)
        let store = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile, networkID: network)
        await store.retire()
        let writer = LogicalChannelStoreWriter(state: state, store: store)
        #expect(await writer.drain() == .failed(saved: 0, reason: .store(.retired)))
        #expect(await writer.latestFailure() == .store(.retired))
        #expect(await state.committedData().count == 1)
        await writer.retire()
        let replacementStore = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile, networkID: network)
        let replacement = LogicalChannelStoreWriter(state: state, store: replacementStore)
        #expect(await replacement.drain() == .saved(1))
        #expect(await state.committedData().isEmpty)
        #expect(try await replacementStore.snapshot().map(\.body) == [Data("retry".utf8)])
        await replacement.retire()
    }

    @Test("Capacity failure reports partial progress and remains observable")
    func partialFailure() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = NetworkID(), profile = NetworkProfileID(), peer = NodeID(), route = UUID(), channel = UUID()
        let context = ContextRecord(displayName: "Test", knownNetworkIDs: [network], attachedProfileIDs: [profile])
        let state = LogicalDataChannelState(networkID: network, localNodeID: NodeID(), peerNodeID: peer)
        await state.setGranted(true); try await state.attach(route: route)
        _ = try await state.receive(.open(channel: channel, request: UUID()), network: network, peer: peer, route: route)
        for body in ["first", "second"] {
            _ = try await state.receive(.data(channel: channel, message: UUID(), body: Data(body.utf8)), network: network, peer: peer, route: route)
        }
        let url = root.appendingPathComponent("records.json")
        let store = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile, networkID: network, maximumRecords: 1)
        let writer = LogicalChannelStoreWriter(state: state, store: store)
        #expect(await writer.drain() == .failed(saved: 1, reason: .store(.capacity)))
        #expect(await writer.latestFailure() == .store(.capacity))
        #expect(try await store.snapshot().map(\.body) == [Data("first".utf8)])
        #expect(await state.committedData().map(\.body) == [Data("second".utf8)])
        #expect(await writer.drain() == .failed(saved: 0, reason: .store(.capacity)))
        await writer.retire()
        let reopened = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile, networkID: network, maximumRecords: 2)
        let recovery = LogicalChannelStoreWriter(state: state, store: reopened)
        #expect(await recovery.drain() == .saved(1))
        #expect(await recovery.latestFailure() == nil)
        #expect(try await reopened.snapshot().count == 2)
        await recovery.retire()
    }

    @Test("A retained item already in the store is removed without duplication")
    func retryAfterStoredBeforeQueueCleanup() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = NetworkID(), profile = NetworkProfileID(), peer = NodeID(), route = UUID(), channel = UUID(), message = UUID()
        let context = ContextRecord(displayName: "Retry", knownNetworkIDs: [network], attachedProfileIDs: [profile])
        let state = LogicalDataChannelState(networkID: network, localNodeID: NodeID(), peerNodeID: peer)
        await state.setGranted(true); try await state.attach(route: route)
        _ = try await state.receive(.open(channel: channel, request: UUID()), network: network, peer: peer, route: route)
        let body = Data("already saved".utf8)
        _ = try await state.receive(.data(channel: channel, message: message, body: body), network: network, peer: peer, route: route)
        let url = root.appendingPathComponent("records.json")
        let store = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile, networkID: network)
        let record = ContextChannelRecord(networkID: network, sourceNodeID: peer, channelID: channel,
            messageID: message, body: body, receivedAt: Date(timeIntervalSince1970: 1_700_000_000))
        #expect(try await store.record(record, authenticatedPeer: peer) == .inserted)
        let writer = LogicalChannelStoreWriter(state: state, store: store)
        #expect(await writer.drain() == .saved(1))
        #expect(await state.committedData().isEmpty)
        #expect(try await store.snapshot() == [record])
        await writer.retire()
        let reopened = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile, networkID: network)
        #expect(try await reopened.snapshot() == [record])
        await reopened.retire()
    }

    @Test("Conflicting saved identity leaves queued items and the stored record intact")
    func conflictingStoredItem() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = NetworkID(), profile = NetworkProfileID(), peer = NodeID(), route = UUID(), channel = UUID(), message = UUID()
        let context = ContextRecord(displayName: "Conflict", knownNetworkIDs: [network], attachedProfileIDs: [profile])
        let state = LogicalDataChannelState(networkID: network, localNodeID: NodeID(), peerNodeID: peer)
        await state.setGranted(true); try await state.attach(route: route)
        _ = try await state.receive(.open(channel: channel, request: UUID()), network: network, peer: peer, route: route)
        _ = try await state.receive(.data(channel: channel, message: message, body: Data("different".utf8)), network: network, peer: peer, route: route)
        _ = try await state.receive(.data(channel: channel, message: UUID(), body: Data("later".utf8)), network: network, peer: peer, route: route)
        let url = root.appendingPathComponent("records.json")
        let store = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile, networkID: network)
        let existing = ContextChannelRecord(networkID: network, sourceNodeID: peer, channelID: channel,
            messageID: message, body: Data("original".utf8), receivedAt: Date(timeIntervalSince1970: 1_700_000_000))
        #expect(try await store.record(existing, authenticatedPeer: peer) == .inserted)
        let writer = LogicalChannelStoreWriter(state: state, store: store)
        #expect(await writer.drain() == .failed(saved: 0, reason: .store(.conflict)))
        #expect(await writer.latestFailure() == .store(.conflict))
        #expect(await state.committedData().map(\.body) == [Data("different".utf8), Data("later".utf8)])
        #expect(try await store.snapshot() == [existing])
        await writer.retire()
        let reopened = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile, networkID: network)
        #expect(try await reopened.snapshot() == [existing])
        await reopened.retire()
    }

    @Test("Filesystem failure remains visible as uncertain until reopening")
    func uncertainWrite() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let blocked = root.appendingPathComponent("blocked")
        try Data("file".utf8).write(to: blocked)
        let network = NetworkID(), profile = NetworkProfileID(), peer = NodeID(), route = UUID(), channel = UUID()
        let context = ContextRecord(displayName: "Test", knownNetworkIDs: [network], attachedProfileIDs: [profile])
        let state = LogicalDataChannelState(networkID: network, localNodeID: NodeID(), peerNodeID: peer)
        await state.setGranted(true); try await state.attach(route: route)
        _ = try await state.receive(.open(channel: channel, request: UUID()), network: network, peer: peer, route: route)
        _ = try await state.receive(.data(channel: channel, message: UUID(), body: Data("kept".utf8)), network: network, peer: peer, route: route)
        let store = try ContextChannelStore.open(fileURL: blocked.appendingPathComponent("records.json"), context: context, profileID: profile, networkID: network)
        let writer = LogicalChannelStoreWriter(state: state, store: store)
        #expect(await writer.drain() == .failed(saved: 0, reason: .unclassified))
        #expect(await writer.latestFailure() == .unclassified)
        #expect(await writer.drain() == .failed(saved: 0, reason: .store(.persistenceUncertain)))
        #expect(await writer.latestFailure() == .store(.persistenceUncertain))
        #expect(await state.committedData().count == 1)
        await writer.retire()
    }
}
