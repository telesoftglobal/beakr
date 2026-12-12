import Foundation
import BeakrNetCore

public enum DataPersistenceError: Error, Equatable, Sendable {
    case unsupportedFormatVersion(Int)
    case capacityExceeded
    case retired
    case admissionClosed
    case invalidOutcomeSnapshot
    case messageCancelled
    case invalidExpirySnapshot
    case expiryConflict
    case observationCapacityExceeded
    case unknownObservation
}

/// Serializes send admission with the synchronous durable enqueue.
public final class DataEnqueueAdmission: @unchecked Sendable {
    private let lock = NSLock()
    private var open = true
    private let closedError: DataPersistenceError

    public init(closedError: DataPersistenceError = .admissionClosed) { self.closedError = closedError }

    public func close() {
        lock.withLock { open = false }
    }

    public func reopen() { lock.withLock { open = true } }
    public var isOpen: Bool { lock.withLock { open } }

    fileprivate func perform<Value>(_ operation: () throws -> Value) throws -> Value {
        try lock.withLock {
            guard open else { throw closedError }
            return try operation()
        }
    }
}

public struct StoredDataResult: Codable, Equatable, Sendable {
    public let messageID: MessageID
    public let idempotencyKey: DataIdempotencyKey?
    public let response: DataMessage?
    public let completedAt: Date
    public let applicationMetadata: Data?

    public init(messageID: MessageID, idempotencyKey: DataIdempotencyKey?, response: DataMessage?, completedAt: Date, applicationMetadata: Data? = nil) {
        self.messageID = messageID
        self.idempotencyKey = idempotencyKey
        self.response = response
        self.completedAt = completedAt
        self.applicationMetadata = applicationMetadata
    }
}

/// Actor-local result for an exact stored-result comparison.
public enum IncomingRecordResult: Equatable, Sendable {
    case inserted
    case alreadyPresent
}

/// In-memory evidence for one Data actor lifetime; not a durable commit receipt.
public struct IncomingResultsRevision: Equatable, Sendable {
    public let epoch: UUID
    public let change: UUID
}

public struct IncomingResultsSnapshot: Sendable {
    public let revision: IncomingResultsRevision
    public let results: [StoredDataResult]
    /// Sticky for this actor lifetime after an incoming persistence error.
    public let persistenceUncertain: Bool
}

/// Actor-consistent evidence for one retained result and its store revision.
public struct IncomingResultInspection: Sendable {
    public let revision: IncomingResultsRevision
    public let result: StoredDataResult?
    public let persistenceUncertain: Bool
}

/// Notifications are hints to fetch a fresh snapshot, not a mutation log.
public struct IncomingResultsObservation: Sendable {
    public let id: UUID
    public let snapshot: IncomingResultsSnapshot
    public let changes: AsyncStream<IncomingResultsRevision>
}

public struct StoredDeliveryOutcome: Codable, Equatable, Sendable {
    public let networkID: NetworkID
    public let messageID: MessageID
    public let sessionID: SessionID?
    public let correlationID: DataCorrelationID
    public let destinationNodeID: NodeID
    public let deliveredAt: Date
}

/// A pending cross-store cleanup obligation. Its envelope is retained until a
/// future coordinator can establish that the matching session work was removed.
public struct StoredExpiryObligation: Codable, Equatable, Sendable {
    public let contextID: ContextID
    public let messageStoreID: StoreID
    public let envelope: BeakrNetEnvelope
}

public enum ExpiryObligationResult: Equatable, Sendable {
    case recorded
    case alreadyRecorded
    case missing
    case notExpired
}

public enum DataExactRemovalResult: Equatable, Sendable {
    case removed
    case missing
    case conflict
}

public enum DataSnapshotInspectionError: Error, Equatable, Sendable {
    case snapshotTooLarge(maximumBytes: Int)
    case networkMismatch
    case duplicateIdentifier
    case conflictingOutcome
}

/// Counts from a read-only inspection; incoming results do not carry a network ID.
public struct DataSnapshotInspection: Equatable, Sendable {
    public let formatVersion: Int
    public let outgoingCount: Int
    public let incomingCount: Int
    public let deliveryOutcomeCount: Int
    public let expiryObligationCount: Int
}

/// Restart-safe node-side state. The snapshot is replaced atomically after every mutation.
/// Application handlers remain responsible for making their own mutations idempotent.
public actor PersistentDataState {
    private struct Snapshot: Codable {
        static let legacyFormatVersion = 1
        static let outcomeFormatVersion = 2
        static let expiryFormatVersion = 3
        let formatVersion: Int
        let outgoing: [BeakrNetEnvelope]
        let incoming: [StoredDataResult]
        let deliveryOutcomes: [StoredDeliveryOutcome]?
        let expiryObligations: [StoredExpiryObligation]?

        func validateFormat() throws {
            guard (1...Self.expiryFormatVersion).contains(formatVersion) else {
                throw DataPersistenceError.unsupportedFormatVersion(formatVersion)
            }
            guard (formatVersion == Self.legacyFormatVersion && deliveryOutcomes == nil)
                    || (formatVersion != Self.legacyFormatVersion && deliveryOutcomes != nil) else {
                throw DataPersistenceError.invalidOutcomeSnapshot
            }
            guard (formatVersion == Self.expiryFormatVersion && expiryObligations != nil)
                    || (formatVersion != Self.expiryFormatVersion && expiryObligations == nil) else {
                throw DataPersistenceError.invalidExpirySnapshot
            }
            let ids = (expiryObligations ?? []).map { $0.envelope.messageID }
            guard Set(ids).count == ids.count,
                  Set(ids).isDisjoint(with: outgoing.map(\.messageID)),
                  Set(ids).isDisjoint(with: (deliveryOutcomes ?? []).map(\.messageID)) else {
                throw DataPersistenceError.invalidExpirySnapshot
            }
        }
    }

    public let fileURL: URL
    public let maximumOutgoing: Int
    public let maximumIncoming: Int
    public let maximumDeliveryOutcomes: Int
    public let maximumExpiryObligations: Int
    private var outgoing: [MessageID: BeakrNetEnvelope] = [:]
    private var outgoingOrder: [MessageID] = []
    private var incoming: [MessageID: StoredDataResult] = [:]
    private var incomingOrder: [MessageID] = []
    private var idempotencyResults: [DataIdempotencyKey: StoredDataResult] = [:]
    private var isRetired = false
    private let incomingEpoch = UUID()
    private var incomingChange = UUID()
    private var incomingPersistenceUncertain = false
    private struct IncomingObserver {
        let continuation: AsyncStream<IncomingResultsRevision>.Continuation
        var overflowed = false
    }
    private var incomingObservers: [UUID: IncomingObserver] = [:]
    private let maximumIncomingObservers = 16
    private var deliveryOutcomes: [StoredDeliveryOutcome] = []
    private var expiryObligations: [StoredExpiryObligation] = []
    private var usesExpiryFormat = false

    private init(fileURL: URL, maximumOutgoing: Int, maximumIncoming: Int, maximumDeliveryOutcomes: Int, maximumExpiryObligations: Int) {
        self.fileURL = fileURL
        self.maximumOutgoing = maximumOutgoing
        self.maximumIncoming = maximumIncoming
        self.maximumDeliveryOutcomes = maximumDeliveryOutcomes
        self.maximumExpiryObligations = maximumExpiryObligations
    }

    public static func open(
        fileURL: URL,
        maximumOutgoing: Int = 4_096,
        maximumIncoming: Int = 8_192,
        maximumDeliveryOutcomes: Int = 4_096,
        maximumExpiryObligations: Int = 4_096,
        now: Date = Date()
    ) async throws -> PersistentDataState {
        precondition(maximumOutgoing > 0 && maximumIncoming > 0 && maximumDeliveryOutcomes > 0 && maximumExpiryObligations > 0)
        let state = PersistentDataState(fileURL: fileURL, maximumOutgoing: maximumOutgoing, maximumIncoming: maximumIncoming, maximumDeliveryOutcomes: maximumDeliveryOutcomes, maximumExpiryObligations: maximumExpiryObligations)
        try await state.restore(now: now)
        return state
    }

    /// Reads stored application results without opening or rewriting runtime state.
    public static func readRecordedResults(
        fileURL: URL,
        maximumIncoming: Int = 8_192
    ) throws -> [StoredDataResult] {
        precondition(maximumIncoming > 0)
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let snapshot = try decoder.decode(Snapshot.self, from: Data(contentsOf: fileURL))
        try snapshot.validateFormat()
        return Array(snapshot.incoming.suffix(maximumIncoming))
    }

    /// Inspects an existing snapshot without opening runtime state or removing expired work.
    /// The caller supplies the expected network from a trusted local Context association.
    /// A successful inspection does not authenticate the file or its incoming results.
    public static func inspectSnapshot(
        fileURL: URL,
        expectedNetworkID: NetworkID,
        maximumOutgoing: Int = 4_096,
        maximumIncoming: Int = 8_192,
        maximumDeliveryOutcomes: Int = 4_096,
        maximumExpiryObligations: Int = 4_096,
        maximumSnapshotBytes: Int = 64 * 1_024 * 1_024
    ) throws -> DataSnapshotInspection {
        precondition(maximumOutgoing > 0 && maximumIncoming > 0 && maximumDeliveryOutcomes > 0 && maximumExpiryObligations > 0)
        precondition(maximumSnapshotBytes > 0 && maximumSnapshotBytes < Int.max)
        let file = try FileHandle(forReadingFrom: fileURL)
        defer { try? file.close() }
        var bytes = Data()
        while true {
            // Read at most one byte beyond the limit, including when the file grows during inspection.
            let count = min(64 * 1_024, maximumSnapshotBytes - bytes.count + 1)
            guard let chunk = try file.read(upToCount: count), !chunk.isEmpty else { break }
            guard chunk.count <= maximumSnapshotBytes - bytes.count else {
                throw DataSnapshotInspectionError.snapshotTooLarge(maximumBytes: maximumSnapshotBytes)
            }
            bytes.append(chunk)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let snapshot = try decoder.decode(Snapshot.self, from: bytes)
        try snapshot.validateFormat()
        let outcomes = snapshot.deliveryOutcomes ?? []
        let obligations = snapshot.expiryObligations ?? []
        guard snapshot.outgoing.count <= maximumOutgoing, snapshot.incoming.count <= maximumIncoming,
              outcomes.count <= maximumDeliveryOutcomes, obligations.count <= maximumExpiryObligations else { throw DataPersistenceError.capacityExceeded }
        guard snapshot.outgoing.allSatisfy({ $0.networkID == expectedNetworkID }),
              outcomes.allSatisfy({ $0.networkID == expectedNetworkID }),
              obligations.allSatisfy({ $0.envelope.networkID == expectedNetworkID }) else {
            throw DataSnapshotInspectionError.networkMismatch
        }
        let outgoingIDs = snapshot.outgoing.map(\.messageID)
        let incomingIDs = snapshot.incoming.map(\.messageID)
        let incomingKeys = snapshot.incoming.compactMap(\.idempotencyKey)
        let outcomeIDs = outcomes.map(\.messageID)
        guard Set(outgoingIDs).count == outgoingIDs.count, Set(incomingIDs).count == incomingIDs.count,
              Set(incomingKeys).count == incomingKeys.count, Set(outcomeIDs).count == outcomeIDs.count else {
            throw DataSnapshotInspectionError.duplicateIdentifier
        }
        guard Set(outgoingIDs).isDisjoint(with: outcomeIDs) else {
            throw DataSnapshotInspectionError.conflictingOutcome
        }
        for envelope in snapshot.outgoing + obligations.map(\.envelope) {
            guard envelope.channel == .data else { throw DataCodecError.wrongChannel }
            // Validate the original envelope without rejecting or removing work merely because it has since expired.
            try envelope.validate(now: envelope.createdAt)
        }
        return DataSnapshotInspection(formatVersion: snapshot.formatVersion, outgoingCount: snapshot.outgoing.count,
                                      incomingCount: snapshot.incoming.count, deliveryOutcomeCount: outcomes.count,
                                      expiryObligationCount: obligations.count)
    }

    public func enqueue(_ envelope: BeakrNetEnvelope, now: Date = Date(), admission: DataEnqueueAdmission? = nil,
                        messageAdmission: DataEnqueueAdmission? = nil) throws {
        if let admission {
            try admission.perform { try enqueueWithMessageAdmission(envelope, now: now, admission: messageAdmission) }
        } else {
            try enqueueWithMessageAdmission(envelope, now: now, admission: messageAdmission)
        }
    }

    private func enqueueWithMessageAdmission(_ envelope: BeakrNetEnvelope, now: Date, admission: DataEnqueueAdmission?) throws {
        if let admission { try admission.perform { try enqueueAdmitted(envelope, now: now) } }
        else { try enqueueAdmitted(envelope, now: now) }
    }

    private func enqueueAdmitted(_ envelope: BeakrNetEnvelope, now: Date) throws {
        try requireActive()
        guard envelope.channel == .data else { throw DataCodecError.wrongChannel }
        try envelope.validate(now: now)
        guard !expiryObligations.contains(where: { $0.envelope.messageID == envelope.messageID }) else {
            throw DataPersistenceError.expiryConflict
        }
        guard outgoing[envelope.messageID] == nil else { return }
        guard outgoing.count < maximumOutgoing else { throw DataPersistenceError.capacityExceeded }
        outgoing[envelope.messageID] = envelope
        outgoingOrder.append(envelope.messageID)
        do {
            try persist()
        } catch {
            // A rejected admission must not become retryable or leak into a later save.
            // This synchronous actor-isolated mutation cannot interleave with other work.
            outgoing.removeValue(forKey: envelope.messageID)
            outgoingOrder.removeLast()
            throw error
        }
    }

    public func pending(now: Date = Date()) throws -> [BeakrNetEnvelope] {
        try requireActive()
        try removeExpiredOutgoing(now: now)
        return outgoingOrder.compactMap { outgoing[$0] }
    }

    @discardableResult
    public func acknowledge(_ messageID: MessageID) throws -> Bool {
        try requireActive()
        guard let envelope = outgoing.removeValue(forKey: messageID) else { return false }
        let previousOrder = outgoingOrder
        outgoingOrder.removeAll { $0 == messageID }
        do {
            try persist()
        } catch {
            outgoing[messageID] = envelope
            outgoingOrder = previousOrder
            throw error
        }
        return true
    }

    /// Removes only a matching queued envelope, using the snapshot's date encoding
    /// for comparison. Missing does not establish that an earlier removal succeeded.
    @discardableResult
    public func removeOutgoing(matching envelope: BeakrNetEnvelope) throws -> DataExactRemovalResult {
        try requireActive()
        guard let queued = outgoing[envelope.messageID] else { return .missing }
        guard try Self.canonicalEnvelope(queued) == Self.canonicalEnvelope(envelope) else { return .conflict }
        _ = try acknowledge(envelope.messageID)
        return .removed
    }

    /// Atomically records a text-message delivery outcome and removes its pending envelope.
    /// The caller must establish authenticated route and envelope acceptance separately.
    public func commitDeliveryOutcome(_ acknowledgement: DeliveryAcknowledgement, expectedPeer: NodeID,
                                      deliveredAt: Date = Date()) throws -> StoredDeliveryOutcome? {
        try requireActive()
        if outgoing[acknowledgement.messageID] == nil {
            return deliveryOutcomes.first {
                $0.messageID == acknowledgement.messageID && $0.networkID == acknowledgement.networkID &&
                $0.sessionID == acknowledgement.sessionID && $0.destinationNodeID == expectedPeer
            }
        }
        guard let envelope = outgoing[acknowledgement.messageID],
              !deliveryOutcomes.contains(where: { $0.messageID == acknowledgement.messageID }),
              envelope.networkID == acknowledgement.networkID,
              envelope.sessionID == acknowledgement.sessionID,
              envelope.destinationNodeID == expectedPeer,
              let message = try? DataCodec().decode(envelope: envelope),
              message.kind == .message,
              message.operation.namespace == "beakr",
              message.operation.name == "text-message" else { return nil }
        if let expiresAt = envelope.deliveryPolicy.expiresAt, expiresAt <= deliveredAt {
            try removeExpiredOutgoing(now: deliveredAt)
            return nil
        }
        guard deliveryOutcomes.count < maximumDeliveryOutcomes else { throw DataPersistenceError.capacityExceeded }
        let outcome = StoredDeliveryOutcome(networkID: envelope.networkID, messageID: envelope.messageID, sessionID: envelope.sessionID,
                                            correlationID: message.correlationID, destinationNodeID: expectedPeer,
                                            deliveredAt: deliveredAt)
        let previousOrder = outgoingOrder
        outgoing.removeValue(forKey: envelope.messageID)
        outgoingOrder.removeAll { $0 == envelope.messageID }
        deliveryOutcomes.append(outcome)
        do {
            try persist()
        } catch {
            deliveryOutcomes.removeLast()
            outgoing[envelope.messageID] = envelope
            outgoingOrder = previousOrder
            throw error
        }
        return outcome
    }

    public func recordedDeliveryOutcomes() -> [StoredDeliveryOutcome] { deliveryOutcomes }

    /// Records the exact expired envelope and removes it in one snapshot replacement.
    /// Scope association and session cleanup remain the caller's responsibility.
    public func recordExpiryObligation(matching envelope: BeakrNetEnvelope, contextID: ContextID,
                                       messageStoreID: StoreID, now: Date = Date()) throws -> ExpiryObligationResult {
        try requireActive()
        if let existing = expiryObligations.first(where: { $0.envelope.messageID == envelope.messageID }) {
            guard existing.contextID == contextID, existing.messageStoreID == messageStoreID,
                  try Self.canonicalEnvelope(existing.envelope) == Self.canonicalEnvelope(envelope) else {
                throw DataPersistenceError.expiryConflict
            }
            return .alreadyRecorded
        }
        guard let queued = outgoing[envelope.messageID] else { return .missing }
        guard try Self.canonicalEnvelope(queued) == Self.canonicalEnvelope(envelope) else {
            throw DataPersistenceError.expiryConflict
        }
        guard let expiresAt = queued.deliveryPolicy.expiresAt, expiresAt <= now else { return .notExpired }
        guard expiryObligations.count < maximumExpiryObligations else { throw DataPersistenceError.capacityExceeded }
        let previousOrder = outgoingOrder
        let previousFormat = usesExpiryFormat
        outgoing.removeValue(forKey: envelope.messageID)
        outgoingOrder.removeAll { $0 == envelope.messageID }
        expiryObligations.append(StoredExpiryObligation(contextID: contextID, messageStoreID: messageStoreID, envelope: queued))
        usesExpiryFormat = true
        do { try persist() } catch {
            expiryObligations.removeLast()
            outgoing[envelope.messageID] = queued
            outgoingOrder = previousOrder
            usesExpiryFormat = previousFormat
            throw error
        }
        return .recorded
    }

    public func recordedExpiryObligations() -> [StoredExpiryObligation] { expiryObligations }

    private static func canonicalEnvelope(_ envelope: BeakrNetEnvelope) throws -> BeakrNetEnvelope {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try decoder.decode(BeakrNetEnvelope.self, from: encoder.encode(envelope))
    }

    public func result(for messageID: MessageID) -> StoredDataResult? { incoming[messageID] }
    public func result(for key: DataIdempotencyKey) -> StoredDataResult? { idempotencyResults[key] }
    public func recordedResults() -> [StoredDataResult] {
        incomingOrder.compactMap { incoming[$0] }
    }

    /// Returns an actor-consistent in-memory snapshot. Other actors or processes
    /// opening the same path are outside this revision's scope.
    public func incomingResultsSnapshot() throws -> IncomingResultsSnapshot {
        try requireActive()
        return IncomingResultsSnapshot(revision: IncomingResultsRevision(epoch: incomingEpoch, change: incomingChange),
                                       results: recordedResults(), persistenceUncertain: incomingPersistenceUncertain)
    }

    /// Inspects one result without collecting the complete incoming mailbox.
    public func inspectIncomingResult(_ messageID: MessageID) throws -> IncomingResultInspection {
        try requireActive()
        return IncomingResultInspection(revision: IncomingResultsRevision(epoch: incomingEpoch, change: incomingChange),
                                        result: incoming[messageID], persistenceUncertain: incomingPersistenceUncertain)
    }

    /// Registration and the initial snapshot occur in one actor turn. Overflow
    /// remains sticky for this subscription; close and register again to reset it.
    public func observeIncomingResults() throws -> IncomingResultsObservation {
        try requireActive()
        guard incomingObservers.count < maximumIncomingObservers else { throw DataPersistenceError.observationCapacityExceeded }
        let id = UUID()
        let (stream, continuation) = AsyncStream<IncomingResultsRevision>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuation.onTermination = { [weak self] _ in
            Task { await self?.closeIncomingResultsObservation(id) }
        }
        incomingObservers[id] = IncomingObserver(continuation: continuation)
        return IncomingResultsObservation(id: id, snapshot: try incomingResultsSnapshot(), changes: stream)
    }

    public func incomingObservationOverflowed(_ id: UUID) throws -> Bool {
        try requireActive()
        guard let observer = incomingObservers[id] else { throw DataPersistenceError.unknownObservation }
        return observer.overflowed
    }

    public func closeIncomingResultsObservation(_ id: UUID) {
        incomingObservers.removeValue(forKey: id)?.continuation.finish()
    }

    private func notifyIncomingObservers() {
        let revision = IncomingResultsRevision(epoch: incomingEpoch, change: incomingChange)
        for id in Array(incomingObservers.keys) {
            guard var observer = incomingObservers[id] else { continue }
            switch observer.continuation.yield(revision) {
            case .dropped: observer.overflowed = true
            case .terminated: incomingObservers.removeValue(forKey: id); continue
            case .enqueued: break
            @unknown default: observer.overflowed = true
            }
            incomingObservers[id] = observer
        }
    }

    public func clearRecordedResults() throws {
        try requireActive()
        incoming.removeAll()
        incomingOrder.removeAll()
        idempotencyResults.removeAll()
        incomingChange = UUID()
        do { try persist(); notifyIncomingObservers() }
        catch { incomingPersistenceUncertain = true; notifyIncomingObservers(); throw error }
    }

    @discardableResult
    public func removeRecordedResult(_ messageID: MessageID) throws -> Bool {
        try requireActive()
        guard let removed = incoming.removeValue(forKey: messageID) else { return false }
        incomingOrder.removeAll { $0 == messageID }
        if let key = removed.idempotencyKey {
            idempotencyResults.removeValue(forKey: key)
        }
        incomingChange = UUID()
        do { try persist(); notifyIncomingObservers() }
        catch { incomingPersistenceUncertain = true; notifyIncomingObservers(); throw error }
        return true
    }

    public func record(_ result: StoredDataResult) throws {
        _ = try recordWithOutcome(result)
    }

    /// Reports whether this exact result was added to the current actor state.
    /// Eviction or reopening with altered date precision can affect later comparisons.
    @discardableResult
    public func recordWithOutcome(_ result: StoredDataResult) throws -> IncomingRecordResult {
        try requireActive()
        if let existing = incoming[result.messageID] {
            guard existing == result else { throw DataPersistenceError.capacityExceeded }
            return .alreadyPresent
        }
        let previousIncoming = incoming
        let previousOrder = incomingOrder
        let previousIdempotencyResults = idempotencyResults
        if incomingOrder.count >= maximumIncoming, let oldest = incomingOrder.first {
            incomingOrder.removeFirst()
            if let removed = incoming.removeValue(forKey: oldest), let key = removed.idempotencyKey {
                idempotencyResults.removeValue(forKey: key)
            }
        }
        incoming[result.messageID] = result
        incomingOrder.append(result.messageID)
        if let key = result.idempotencyKey { idempotencyResults[key] = result }
        incomingChange = UUID()
        do {
            try persist()
            notifyIncomingObservers()
        } catch {
            incoming = previousIncoming
            incomingOrder = previousOrder
            idempotencyResults = previousIdempotencyResults
            incomingPersistenceUncertain = true
            notifyIncomingObservers()
            throw error
        }
        return .inserted
    }

    /// Ends write access after earlier actor-isolated mutations have completed.
    public func retire() {
        isRetired = true
        let observers = incomingObservers.values
        incomingObservers.removeAll()
        for observer in observers { observer.continuation.finish() }
    }

    private func requireActive() throws {
        guard !isRetired else { throw DataPersistenceError.retired }
    }

    private func restore(now: Date) throws {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let snapshot = try decoder.decode(Snapshot.self, from: Data(contentsOf: fileURL))
        try snapshot.validateFormat()
        let savedOutcomes = snapshot.deliveryOutcomes ?? []
        let savedObligations = snapshot.expiryObligations ?? []
        guard savedOutcomes.count <= maximumDeliveryOutcomes, savedObligations.count <= maximumExpiryObligations else { throw DataPersistenceError.capacityExceeded }
        deliveryOutcomes = savedOutcomes
        expiryObligations = savedObligations
        usesExpiryFormat = snapshot.formatVersion == Snapshot.expiryFormatVersion
        for envelope in snapshot.outgoing.prefix(maximumOutgoing) {
            guard envelope.deliveryPolicy.expiresAt.map({ $0 > now }) ?? true else { continue }
            outgoing[envelope.messageID] = envelope
            outgoingOrder.append(envelope.messageID)
        }
        for result in snapshot.incoming.suffix(maximumIncoming) {
            incoming[result.messageID] = result
            incomingOrder.append(result.messageID)
            if let key = result.idempotencyKey { idempotencyResults[key] = result }
        }
        try persist()
    }

    private func removeExpiredOutgoing(now: Date) throws {
        let expired = outgoingOrder.filter { id in
            outgoing[id]?.deliveryPolicy.expiresAt.map { $0 <= now } ?? false
        }
        guard !expired.isEmpty else { return }
        let previousOutgoing = outgoing
        let previousOrder = outgoingOrder
        for id in expired { outgoing.removeValue(forKey: id) }
        outgoingOrder.removeAll { expired.contains($0) }
        do {
            try persist()
        } catch {
            outgoing = previousOutgoing
            outgoingOrder = previousOrder
            throw error
        }
    }

    private func persist() throws {
        let snapshot = Snapshot(
            formatVersion: usesExpiryFormat ? Snapshot.expiryFormatVersion : (deliveryOutcomes.isEmpty ? Snapshot.legacyFormatVersion : Snapshot.outcomeFormatVersion),
            outgoing: outgoingOrder.compactMap { outgoing[$0] },
            incoming: incomingOrder.compactMap { incoming[$0] },
            deliveryOutcomes: usesExpiryFormat || !deliveryOutcomes.isEmpty ? deliveryOutcomes : nil,
            expiryObligations: usesExpiryFormat ? expiryObligations : nil
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let data = try encoder.encode(snapshot)
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: fileURL, options: .atomic)
    }
}
