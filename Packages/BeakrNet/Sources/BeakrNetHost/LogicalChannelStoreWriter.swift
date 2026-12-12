import Foundation
import BeakrNetCore
import BeakrNetData

/// Opt-in bridge for one authenticated peer's process-local channel queue.
/// The owner must hold exclusive Context ownership until retire() returns and
/// must stop channel admission before treating the queue as fully drained.
public actor LogicalChannelStoreWriter {
    public enum DrainFailure: Equatable, Sendable {
        case store(ContextChannelStoreError)
        /// The store did not provide a typed error. Reopen before assuming
        /// whether an attempted filesystem write took effect.
        case unclassified
    }

    public enum DrainResult: Equatable, Sendable {
        case saved(Int), busy, retired, failed(saved: Int, reason: DrainFailure)
    }

    public nonisolated let state: LogicalDataChannelState
    private let store: ContextChannelStore
    private let afterSnapshot: (@Sendable () async -> Void)?
    private var retired = false
    private var draining = false
    private var drainRequested = false
    private var failure: DrainFailure?

    public init(state: LogicalDataChannelState, store: ContextChannelStore) {
        self.state = state
        self.store = store
        self.afterSnapshot = nil
    }

    init(state: LogicalDataChannelState, store: ContextChannelStore,
         afterSnapshot: @escaping @Sendable () async -> Void) {
        self.state = state; self.store = store; self.afterSnapshot = afterSnapshot
    }

    /// Notifications are hints; callers may also explicitly retry this drain.
    /// A busy result means a rescan was requested, not that data was saved.
    /// A failure leaves the unsaved item in the process-local queue.
    /// Failure remains observable until a later successful drain.
    public func latestFailure() -> DrainFailure? { failure }

    /// Read through the existing Context owner; never open a second writer.
    /// Only records for this writer's authenticated peer are exposed.
    public func savedRecords() async throws -> [ContextChannelRecord] {
        guard !retired else { throw ContextChannelStoreError.retired }
        let records = try await store.snapshot()
        guard !retired else { throw ContextChannelStoreError.retired }
        return records.filter { $0.networkID == state.networkID && $0.sourceNodeID == state.peerNodeID }
    }

    public func drain() async -> DrainResult {
        guard !retired else { return .retired }
        guard !draining else { drainRequested = true; return .busy }
        draining = true
        defer { draining = false }
        var saved = 0
        repeat {
            drainRequested = false
            guard !retired else { return .retired }
            let items = await state.committedData()
            if let afterSnapshot { await afterSnapshot() }
            guard !retired else { return .retired }
            for item in items {
                guard !retired else { return .retired }
                let record = ContextChannelRecord(networkID: state.networkID, sourceNodeID: state.peerNodeID,
                    channelID: item.channelID, messageID: item.messageID, body: item.body, receivedAt: Date())
                do {
                    _ = try await store.record(record, authenticatedPeer: state.peerNodeID)
                } catch {
                    if retired { return .retired }
                    let reason = (error as? ContextChannelStoreError).map(DrainFailure.store) ?? .unclassified
                    failure = reason
                    return .failed(saved: saved, reason: reason)
                }
                _ = await state.removeCommittedData(channel: item.channelID, message: item.messageID)
                saved += 1
            }
        } while drainRequested
        failure = nil
        return .saved(saved)
    }

    /// Once this returns, the store has retired and no old callback can write
    /// through it. A previously successful write may finish queue cleanup later.
    public func retire() async {
        retired = true
        await store.retire()
    }
}
