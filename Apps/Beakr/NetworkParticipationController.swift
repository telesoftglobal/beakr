import BeakrNetCore

/// An entry owns its cleanup after a failed start or stop; stop must be retryable.
nonisolated protocol NetworkParticipationRuntime: AnyObject, Sendable {
    func start() async throws
    func stop() async throws
}

nonisolated enum NetworkParticipationState: Equatable, Sendable {
    case stopped
    case starting
    case running
    case stopping
    case startFailed
    case stopFailed
}

nonisolated enum NetworkParticipationError: Error, Equatable {
    case unknownNetwork
    case duplicateNetwork
    case duplicateRuntime
    case capacityExceeded
    case invalidTransition
}

/// Standalone lifecycle coordinator. Display selection never starts or stops a runtime.
actor NetworkParticipationController {
    private struct Entry {
        let runtime: any NetworkParticipationRuntime
        var state: NetworkParticipationState
    }

    private let maximumEntries: Int
    private var entries: [NetworkID: Entry] = [:]
    private(set) var displayedNetworkID: NetworkID?

    init(maximumEntries: Int = 32) {
        precondition(maximumEntries > 0)
        self.maximumEntries = maximumEntries
    }

    func register(networkID: NetworkID, runtime: any NetworkParticipationRuntime) throws {
        guard entries[networkID] == nil else { throw NetworkParticipationError.duplicateNetwork }
        guard entries.count < maximumEntries else { throw NetworkParticipationError.capacityExceeded }
        guard !entries.values.contains(where: { $0.runtime === runtime }) else {
            throw NetworkParticipationError.duplicateRuntime
        }
        entries[networkID] = Entry(runtime: runtime, state: .stopped)
    }

    func selectForDisplay(_ networkID: NetworkID?) throws {
        if let networkID, entries[networkID] == nil { throw NetworkParticipationError.unknownNetwork }
        displayedNetworkID = networkID
    }

    func state(for networkID: NetworkID) -> NetworkParticipationState? {
        entries[networkID]?.state
    }

    func start(_ networkID: NetworkID) async throws {
        guard let entry = entries[networkID] else { throw NetworkParticipationError.unknownNetwork }
        // Failed startup may have left resources behind; require successful stop before retry.
        guard entry.state == .stopped else { throw NetworkParticipationError.invalidTransition }
        entries[networkID]?.state = .starting
        do {
            try await entry.runtime.start()
            entries[networkID]?.state = .running
        } catch {
            entries[networkID]?.state = .startFailed
            throw error
        }
    }

    func stop(_ networkID: NetworkID) async throws {
        guard let entry = entries[networkID] else { throw NetworkParticipationError.unknownNetwork }
        guard entry.state == .running || entry.state == .startFailed || entry.state == .stopFailed else {
            throw NetworkParticipationError.invalidTransition
        }
        entries[networkID]?.state = .stopping
        do {
            try await entry.runtime.stop()
            entries[networkID]?.state = .stopped
        } catch {
            entries[networkID]?.state = .stopFailed
            throw error
        }
    }
}
