import Foundation
import Testing
import BeakrNetCore
import BeakrNetData

private actor ChannelStoreGate {
    private(set) var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async { entered = true; await withCheckedContinuation { continuation = $0 } }
    func release() { continuation?.resume(); continuation = nil }
}

@Suite("Context channel record store")
struct ContextChannelStoreTests {
    @Test("Records remain scoped and capacity does not evict")
    func scopeAndReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = NetworkID(), profile = NetworkProfileID(), peer = NodeID()
        let context = ContextRecord(displayName: "Test", knownNetworkIDs: [network], attachedProfileIDs: [profile])
        let url = root.appendingPathComponent("records.json")
        let store = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile, networkID: network, maximumRecords: 1)
        let item = ContextChannelRecord(networkID: network, sourceNodeID: peer, channelID: UUID(), messageID: UUID(), body: Data("one".utf8), receivedAt: Date(timeIntervalSince1970: 10))
        #expect(try await store.record(item, authenticatedPeer: peer) == .inserted)
        #expect(try await store.record(item, authenticatedPeer: peer) == .alreadyPresent)
        let changed = ContextChannelRecord(networkID: network, sourceNodeID: peer, channelID: item.channelID, messageID: item.messageID, body: Data("changed".utf8), receivedAt: item.receivedAt)
        await #expect(throws: ContextChannelStoreError.conflict) { try await store.record(changed, authenticatedPeer: peer) }
        await #expect(throws: ContextChannelStoreError.peerMismatch) { try await store.record(item, authenticatedPeer: NodeID()) }
        let wrongNetwork = ContextChannelRecord(networkID: NetworkID(), sourceNodeID: peer, channelID: UUID(), messageID: UUID(), body: Data(), receivedAt: item.receivedAt)
        await #expect(throws: ContextChannelStoreError.networkMismatch) { try await store.record(wrongNetwork, authenticatedPeer: peer) }
        let extra = ContextChannelRecord(networkID: network, sourceNodeID: peer, channelID: UUID(), messageID: UUID(), body: Data(), receivedAt: item.receivedAt)
        await #expect(throws: ContextChannelStoreError.capacity) { try await store.record(extra, authenticatedPeer: peer) }
        await store.retire()
        await #expect(throws: ContextChannelStoreError.retired) { try await store.record(item, authenticatedPeer: peer) }
        let restored = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile, networkID: network, maximumRecords: 1)
        #expect(try await restored.snapshot() == [item])
        let otherContext = ContextRecord(displayName: "Other", knownNetworkIDs: [network], attachedProfileIDs: [profile], messageStoreID: context.messageStoreID)
        #expect(throws: ContextChannelStoreError.contextMismatch) { try ContextChannelStore.open(fileURL: url, context: otherContext, profileID: profile, networkID: network) }
        let otherStore = ContextRecord(id: context.id, displayName: "Test", knownNetworkIDs: [network], attachedProfileIDs: [profile])
        #expect(throws: ContextChannelStoreError.storeMismatch) { try ContextChannelStore.open(fileURL: url, context: otherStore, profileID: profile, networkID: network) }
        #expect(throws: ContextChannelStoreError.profileNotAttached) { try ContextChannelStore.open(fileURL: url, context: context, profileID: NetworkProfileID(), networkID: network) }
        #expect(throws: ContextChannelStoreError.networkMismatch) { try ContextChannelStore.open(fileURL: url, context: context, profileID: profile, networkID: NetworkID()) }
    }

    @Test("Write failure requires reopening before retry")
    func failureAndRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("store"), backup = root.appendingPathComponent("backup")
        let url = directory.appendingPathComponent("records.json")
        let network = NetworkID(), profile = NetworkProfileID(), peer = NodeID()
        let context = ContextRecord(displayName: "Test", knownNetworkIDs: [network], attachedProfileIDs: [profile])
        let store = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile, networkID: network)
        let first = ContextChannelRecord(networkID: network, sourceNodeID: peer, channelID: UUID(), messageID: UUID(), body: Data("first".utf8), receivedAt: Date())
        let second = ContextChannelRecord(networkID: network, sourceNodeID: peer, channelID: UUID(), messageID: UUID(), body: Data("second".utf8), receivedAt: Date())
        _ = try await store.record(first, authenticatedPeer: peer)
        try FileManager.default.moveItem(at: directory, to: backup)
        try Data("blocked".utf8).write(to: directory)
        await #expect(throws: (any Error).self) { try await store.record(second, authenticatedPeer: peer) }
        await #expect(throws: ContextChannelStoreError.persistenceUncertain) { try await store.snapshot() }
        await #expect(throws: ContextChannelStoreError.persistenceUncertain) { try await store.record(second, authenticatedPeer: peer) }
        await store.retire()
        try FileManager.default.removeItem(at: directory)
        try FileManager.default.moveItem(at: backup, to: directory)
        let reopened = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile, networkID: network)
        #expect(try await reopened.record(second, authenticatedPeer: peer) == .inserted)
        #expect(try await reopened.snapshot().count == 2)
    }

    @Test("Context detach and replacement profile preserve records")
    func reattachment() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = try PersistentContextRegistry.open(fileURL: root.appendingPathComponent("contexts.json"), contextsRootURL: root.appendingPathComponent("contexts"))
        let network = NetworkID(), peer = NodeID()
        let firstProfile = try NetworkProfile(networkID: network, localNodeID: NodeID(), displayName: "First")
        let context = try await registry.resolve(for: firstProfile)
        let url = await registry.channelRecordsURL(for: context)
        let store = try ContextChannelStore.open(fileURL: url, context: context, profileID: firstProfile.id, networkID: network)
        let item = ContextChannelRecord(networkID: network, sourceNodeID: peer, channelID: UUID(), messageID: UUID(), body: Data("retained".utf8), receivedAt: Date(timeIntervalSince1970: 0))
        _ = try await store.record(item, authenticatedPeer: peer)
        await store.retire()
        try await registry.detach(firstProfile.id)
        let detached = try #require(await registry.context(id: context.id))
        #expect(throws: ContextChannelStoreError.profileNotAttached) { try ContextChannelStore.open(fileURL: url, context: detached, profileID: firstProfile.id, networkID: network) }
        let replacement = try NetworkProfile(networkID: network, localNodeID: NodeID(), displayName: "Replacement")
        let reattached = try await registry.resolve(for: replacement)
        #expect(reattached.id == context.id && reattached.messageStoreID == context.messageStoreID)
        #expect(await registry.channelRecordsURL(for: reattached) == url)
        let restored = try ContextChannelStore.open(fileURL: url, context: reattached, profileID: replacement.id, networkID: network)
        #expect(try await restored.snapshot() == [item])
    }

    @Test("Retirement orders with a paused write", arguments: [false, true])
    func retirementOrdering(writeFirst: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = NetworkID(), profile = NetworkProfileID(), peer = NodeID()
        let context = ContextRecord(displayName: "Test", knownNetworkIDs: [network], attachedProfileIDs: [profile])
        let url = root.appendingPathComponent("records.json")
        let store = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile, networkID: network)
        let item = ContextChannelRecord(networkID: network, sourceNodeID: peer, channelID: UUID(), messageID: UUID(), body: Data("item".utf8), receivedAt: Date(timeIntervalSince1970: 0))
        let gate = ChannelStoreGate()
        let task = Task {
            if writeFirst { _ = try await store.record(item, authenticatedPeer: peer) }
            await gate.wait()
            if !writeFirst { _ = try await store.record(item, authenticatedPeer: peer) }
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !(await gate.entered), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        guard await gate.entered else { Issue.record("Write did not reach gate"); await gate.release(); _ = try? await task.value; return }
        await store.retire()
        let replacement = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile, networkID: network)
        await gate.release()
        if writeFirst { try await task.value }
        else { await #expect(throws: ContextChannelStoreError.retired) { try await task.value } }
        #expect(try await replacement.snapshot() == (writeFirst ? [item] : []))
    }
}
